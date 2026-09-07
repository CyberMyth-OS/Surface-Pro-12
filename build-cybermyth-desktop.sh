#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright (C) 2026 Toshith Yadav
# Build the CyberMyth OS desktop image for the Surface Pro 12 (ARM64).
#
# Carries over every fix proven on the minimal image:
#   * firmware in the initramfs   -- all SP12 drivers are =y and probe at ~1.5s,
#                                    before root is mounted, so request_firmware()
#                                    fails with -2 unless the blobs ride along
#   * LOCALVERSION= on modules_install -- otherwise the release string gains
#                                    "-dirty" and stops matching the kernel
#   * full teardown before checksum -- or dirty ext4 pages flush after hashing
#   * BOOTAA64.EFI fallback loader -- this tablet cannot write EFI NVRAM entries
#
# AUDIO: pinned topology (sha 89b731f3...) + the three pinned UCM files, since
# Debian's alsa-ucm-conf has no Surface Pro 12 support at all. The amp gain is
# pinned low at boot; routing is left to UCM. The driver itself caps PA Volume
# at 6 (0 dB), so the amp cannot be driven past its designed maximum.
#
# Usage: sudo work/build-cybermyth-desktop.sh

set -euo pipefail

BASE=/home/ice/cybermyth/SP12
LINUX=$BASE/linux-7.2.3
WORK=$BASE/work
# Surface firmware lives under work/ so this directory is self-contained.
# Populate it with: work/firmware/fetch-surface-firmware.sh
# (proprietary blobs, deliberately not committed -- see work/README.md)
HARRISON=$WORK/firmware/qcom
BRAND=$WORK/branding
OUT=$WORK/cybermyth-sp12-desktop.img
IMG_SIZE=20G
SUITE=trixie
MIRROR=http://deb.debian.org/debian

OS_NAME="CyberMyth OS"
OS_ID=cybermyth
OS_VERSION="1.0"
USERNAME=cybermyth
USERPASS=cybermyth
HOSTNAME=cybermyth-sp12

die() { printf '\nERROR: %s\n' "$*" >&2; exit 1; }
step() { printf '\n=== %s ===\n' "$*"; }

[ "$(id -u)" -eq 0 ] || die "must run as root (sudo)"

KREL=$(cat "$LINUX/include/config/kernel.release") || die "kernel not built"
printf 'Kernel release: %s\n' "$KREL"
DTB=$LINUX/arch/arm64/boot/dts/qcom/x1p42100-microsoft-sp12in.dtb
TPLG=$WORK/build-topology/qcom/x1e80100/X1P42100-Microsoft-Surface-Pro-12in-tplg.bin
UCM=$BRAND/Surface12in-HiFi.conf
GRUBMODS=$WORK/grub-arm64/extracted/usr/lib/grub/arm64-efi
CALA=$WORK/calamares
GRUBFONT=/usr/share/grub/unicode.pf2

for f in "$LINUX/arch/arm64/boot/Image" "$DTB" "$TPLG" "$UCM" \
         "$BRAND/cm-logo-512.png" "$BRAND/cm-logo-256.png" "$BRAND/cybermyth-bg.png" \
         "$BRAND/cybermyth-theme.zip" \
         "$BRAND/cm-logo-text-256.png" \
         "$CALA/etc/calamares/settings.conf" \
         "$CALA/etc/calamares/branding/cybermyth/branding.desc" \
         "$CALA/etc/calamares/branding/cybermyth/show.qml" \
         "$BRAND/cm-logo-256-flat.png" "$BRAND/cm-logo-text-256-flat.png" \
         "$CALA/helpers/cybermyth-bootloader" "$CALA/helpers/cybermyth-cleanup" \
         "$CALA/cybermyth-calamares.desktop" \
         "$BRAND/grub-bg.png" "$GRUBFONT" \
         "$WORK/firmware/ath12k/WCN7850/hw2.0/amss.bin"; do
    [ -f "$f" ] || die "missing required input: $f"
done
[ -d "$GRUBMODS" ] || die "missing arm64 grub modules: $GRUBMODS"

MNT=$WORK/.mnt-desktop
LOOP=
cleanup() {
    set +e
    mountpoint -q "$MNT/boot/efi" && umount "$MNT/boot/efi"
    for d in dev/pts dev proc sys; do
        mountpoint -q "$MNT/$d" && umount -l "$MNT/$d"
    done
    mountpoint -q "$MNT" && umount "$MNT"
    [ -n "$LOOP" ] && losetup -d "$LOOP" 2>/dev/null
    rmdir "$MNT" 2>/dev/null
    rm -f "${SWEPT_MANIFEST:-}" "${SWEPT_MANIFEST:-}.found" "${SWEPT_MANIFEST:-}.done" 2>/dev/null
    set -e
}
trap cleanup EXIT HUP INT TERM

# --- Resumable staging -------------------------------------------------------
# Each expensive stage records completion in a state file beside the image, so a
# late failure (branding audit, ESP, shrink) does not repeat debootstrap, apt or
# modules_install. Pass --fresh to start over.
STATE="$OUT.state"
if [ "${1:-}" = "--fresh" ]; then
    rm -f "$OUT" "$OUT.state" "$OUT.sha256" "$OUT.zst" "$OUT.zst.sha256"
fi
[ -e "$OUT" ] || rm -f "$STATE"

done_stage() { [ -f "$STATE" ] && grep -qx "$1" "$STATE"; }
mark_stage() { printf '%s\n' "$1" >> "$STATE"; sync; }
skip()       { printf '  [skip] %s already done\n' "$1"; }

if [ -e "$OUT" ]; then
    printf '\nResuming existing build: %s\n' "$OUT"
    [ -f "$STATE" ] && printf 'Completed stages: %s\n' "$(tr '\n' ' ' < "$STATE")"
fi
mkdir -p "$MNT"

# --- Image and partitions ----------------------------------------------------
if ! done_stage IMAGE; then
step "Creating $IMG_SIZE image"
truncate -s "$IMG_SIZE" "$OUT"
sgdisk --zap-all "$OUT" >/dev/null 2>&1 || true
sgdisk -n 1:1MiB:+512MiB -t 1:ef00 -c 1:ESP \
       -n 2:0:0          -t 2:8300 -c 2:cybermyth-root "$OUT" >/dev/null
fi

LOOP=$(losetup --find --show --partscan "$OUT")
ESP_DEV=${LOOP}p1
ROOT_DEV=${LOOP}p2

# Partition nodes are created asynchronously by udev after --partscan, so a
# plain existence test can pass and then the node can still be absent when mkfs
# runs. Wait for them explicitly instead of racing.
udevadm settle --timeout=30 >/dev/null 2>&1 || true
for _ in $(seq 1 30); do
    [ -b "$ESP_DEV" ] && [ -b "$ROOT_DEV" ] && break
    partprobe "$LOOP" >/dev/null 2>&1 || true
    udevadm settle --timeout=5 >/dev/null 2>&1 || true
    sleep 1
done
[ -b "$ESP_DEV" ] && [ -b "$ROOT_DEV" ] || \
    die "partition nodes never appeared for $LOOP (check: losetup -l; ls ${LOOP}*)"
printf 'partitions ready: %s %s\n' "$ESP_DEV" "$ROOT_DEV"

if ! done_stage IMAGE; then
    step "Formatting"
    mkfs.vfat -F32 -n CMESP "$ESP_DEV" >/dev/null
    mkfs.ext4 -q -L cybermyth "$ROOT_DEV"
    mark_stage IMAGE
else
    skip IMAGE
fi
ROOT_UUID=$(blkid -s UUID -o value "$ROOT_DEV")
ESP_UUID=$(blkid -s UUID -o value "$ESP_DEV")
printf 'root UUID: %s\n' "$ROOT_UUID"
mount "$ROOT_DEV" "$MNT"

# --- Base system -------------------------------------------------------------
# debootstrap only bootstraps a minimal base. It is NOT a package manager: given
# a large --include it configures hundreds of packages in one pass with naive
# ordering, which is what made libonnxruntime's postinst fail repeatedly. apt
# resolves ordering properly, so everything else is installed inside the chroot.
if done_stage DEBOOTSTRAP; then skip DEBOOTSTRAP; else
step "debootstrap $SUITE arm64 (minimal base)"
debootstrap --arch=arm64 \
    --components=main,contrib,non-free-firmware,non-free \
    --include=systemd,systemd-sysv,udev,kmod,dbus,ca-certificates,apt-utils,less,nano \
    "$SUITE" "$MNT" "$MIRROR"

cat > "$MNT/etc/apt/sources.list" <<EOF
deb $MIRROR $SUITE main contrib non-free-firmware non-free
deb $MIRROR ${SUITE}-updates main contrib non-free-firmware non-free
deb http://security.debian.org/debian-security ${SUITE}-security main contrib non-free-firmware non-free
EOF
mark_stage DEBOOTSTRAP
fi

# --- CyberMyth APT repository -------------------------------------------------
# Configured here, next to the Debian sources and BEFORE the apt stage, so it is
# a first-class source for the whole build rather than something bolted on at the
# end. Deliberately OUTSIDE the DEBOOTSTRAP stage guard: a resumed build skips
# that stage, and the source must still be present.
#
# Priority 700 beats Debian's default 500, so CyberMyth wins on equal or newer
# versions. Deliberately NOT 1001, which would force downgrades of Debian
# packages and let one stale package here hold back security updates.
#
# The single "main" component must match conf/distributions on the server.
# Build without the repo with:  CM_REPO=0 sudo work/build-cybermyth-desktop.sh
CM_REPO=${CM_REPO:-1}
CM_REPO_HOST=repo.cybermyth.dev
CM_REPO_URL=https://$CM_REPO_HOST
CMKEY=$WORK/keyring/cybermyth-archive-keyring.gpg

step "Configuring the CyberMyth APT repository"
if [ "$CM_REPO" = "1" ]; then
    [ -f "$CMKEY" ] || die "CM_REPO=1 but the keyring is missing: $CMKEY"

    # Preflight. Now that this source is active DURING the build, an unreachable
    # repo no longer just inconveniences end users -- it fails "apt-get update"
    # inside the chroot and kills the build, opaquely and possibly an hour in.
    # Check it here, where the error can say what is actually wrong.
    printf '  checking %s ... ' "$CM_REPO_URL"
    if curl -fsS --max-time 30 -o /dev/null "$CM_REPO_URL/dists/stable/InRelease"; then
        printf 'serving\n'
    else
        printf 'UNREACHABLE\n'
        die "cannot fetch $CM_REPO_URL/dists/stable/InRelease.
Every apt operation in this build would fail against that source.
Fix the repository, or build without it:
    CM_REPO=0 sudo $0 $*"
    fi

    install -D -m 0644 "$CMKEY" \
        "$MNT/usr/share/keyrings/cybermyth-archive-keyring.gpg"

    # These ran after apt had populated the chroot when this block lived at the
    # end of the build. Running before the apt stage, the directories are not
    # guaranteed to exist yet, so create them rather than assume.
    mkdir -p "$MNT/etc/apt/sources.list.d" "$MNT/etc/apt/preferences.d"

    cat > "$MNT/etc/apt/sources.list.d/cybermyth.sources" <<EOF
Types: deb
URIs: $CM_REPO_URL/
Suites: stable
Components: main
Signed-By: /usr/share/keyrings/cybermyth-archive-keyring.gpg
EOF
    cat > "$MNT/etc/apt/preferences.d/cybermyth" <<EOF
Package: *
Pin: origin $CM_REPO_HOST
Pin-Priority: 700
EOF
    printf '  repo configured (key %s)\n' \
        "$(gpg --show-keys --keyid-format=long "$CMKEY" 2>/dev/null | awk '/^pub/{print $2}')"
else
    printf '  repo source NOT installed (CM_REPO=%s) -- building without it\n' "$CM_REPO"
    rm -f "$MNT/etc/apt/sources.list.d/cybermyth.sources" \
          "$MNT/etc/apt/preferences.d/cybermyth" 2>/dev/null || true
fi

# idempotent: required on every run, including resumes
mountpoint -q "$MNT/dev"     || mount --bind /dev     "$MNT/dev"
mountpoint -q "$MNT/dev/pts" || mount --bind /dev/pts "$MNT/dev/pts"
mountpoint -q "$MNT/proc"    || mount -t proc  proc  "$MNT/proc"
mountpoint -q "$MNT/sys"     || mount -t sysfs sysfs "$MNT/sys"

if done_stage APT; then skip APT; else
step "Installing packages with apt (staged)"
chroot "$MNT" /bin/bash -eu <<'APT'
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq

# Stage 1: system + networking (carried over from the proven minimal image,
# minus openssh-server).
# alsa-ucm-conf and alsa-topology-conf are Recommends of alsa-utils, so
# --no-install-recommends silently dropped them. Without alsa-ucm-conf there is
# no /usr/share/alsa/ucm2/ucm.conf, UCM cannot initialise at all, WirePlumber
# never adopts the card and PipeWire reports "Dummy Output". Install explicitly.
# Only what no metapackage pulls. cybermyth-core, cybermyth-desktop,
# cybermyth-top10 and cybermyth-sp12 own everything else and are installed in
# the CMPKGS stage below -- listing a package in both places is not harmful,
# just a second source of truth that drifts.
#
# firmware-atheros, alsa-ucm-conf and alsa-topology-conf moved to
# cybermyth-sp12. They are still essential and still easy to lose: they are
# Recommends of alsa-utils, so --no-install-recommends drops them, and without
# alsa-ucm-conf there is no /usr/share/alsa/ucm2/ucm.conf, UCM never
# initialises, WirePlumber never adopts the card and PipeWire reports
# "Dummy Output". If audio regresses, check cybermyth-sp12 still depends on them.
apt-get install -y --no-install-recommends \
    initramfs-tools sudo alsa-utils bluez rfkill \
    pciutils usbutils \
    network-manager iputils-ping \
    iw wireless-regdb wpasupplicant hostapd dhcpcd-base

# Stage 2: desktop. These are also Depends of cybermyth-desktop, so they look
# redundant -- they are not. They MUST be installed here, from trixie, BEFORE
# the mesa step below runs "apt-get install -t trixie-backports": -t raises the
# whole backports release for that transaction, so any dependency resolved
# during it is taken from backports too. Installing GNOME first pins the ATK
# stack to trixie, and libatk-adaptor's "libatk-bridge2.0-0t64 (= 2.56.2...)"
# then keeps the mesa step from pulling the backported 2.61.90-1~bpo13+1.
#
# Deferring these to the metapackage in CMPKGS breaks the build with
#     gnome-core : Depends: gnome-shell (>= 48) but it is not installable
# because the backported libatk-bridge is already in and apt will not downgrade.
#
# gnome-core, NOT task-gnome-desktop -- the task metapackage drags in
# LibreOffice, games and gnome-software (which is what pulled libonnxruntime and
# broke the bootstrap). gnome-core is the real GNOME session.
apt-get install -y \
    gnome-core gdm3 firefox-esr plymouth plymouth-themes plymouth-label

# Stage 3: requested tooling
# Stage 3: only the packages no metapackage owns. The installer trio is here
# rather than in a metapackage because it is live-image-only -- Calamares
# removes itself from the installed system.
apt-get install -y --no-install-recommends \
    build-essential unzip tar zstd parted \
    calamares calamares-settings-debian efibootmgr

# --- Mesa from backports -----------------------------------------------------
# Trixie's Mesa predates working Adreno X1-45 support on this SoC; mesa > 25.3.0
# from trixie-backports fixes the GPU. Installed here, then the backports source
# is REMOVED so the shipped system does not silently pull other backports.
echo "deb http://deb.debian.org/debian trixie-backports main non-free-firmware" \
    > /etc/apt/sources.list.d/trixie-backports.list
apt-get update -qq
apt-get install -y -t trixie-backports \
    mesa-vulkan-drivers libgl1-mesa-dri libglx-mesa0 libegl-mesa0 \
    mesa-utils libgbm1 mesa-libgallium
echo "--- mesa version installed ---"
dpkg-query -W -f='${Package} ${Version}\n' libgl1-mesa-dri mesa-libgallium 2>/dev/null
rm -f /etc/apt/sources.list.d/trixie-backports.list
apt-get update -qq

apt-get clean
rm -rf /var/lib/apt/lists/*
APT
mark_stage APT
fi

# --- CyberMyth packages ------------------------------------------------------
# cybermyth-core and cybermyth-sp12 ARE the product. A CyberMyth desktop image
# without them is not a CyberMyth desktop image, so this is unconditional: no
# CM_REPO guard and no graceful degradation. Building with CM_REPO=0 removes the
# only source these can come from and this stage fails, correctly and loudly.
#
# A separate stage rather than a fourth block inside the APT heredoc because that
# heredoc ends by dropping /var/lib/apt/lists, so the index has to be refreshed
# before apt can resolve anything else.
if done_stage CMPKGS; then skip CMPKGS; else
step "Installing CyberMyth packages"
chroot "$MNT" /bin/bash -eu <<'CMPKGS'
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq

# cybermyth-sp12 already depends on cybermyth-core, so naming both is redundant
# for resolution. Name them anyway: it states the intent, and apt then reports
# either one missing by name instead of as an unresolved dependency of the other.
#
# Recommends are left ON. These are the metapackages that define the product --
# --no-install-recommends here would quietly drop parts of what they exist to
# pull in. NOT --no-install-recommends, deliberately.
apt-get install -y cybermyth-core cybermyth-sp12

echo "--- cybermyth packages installed ---"
dpkg-query -W -f='${Package} ${Version}\n' \
    cybermyth-core cybermyth-sp12 cybermyth-sensors anonymity-cli 2>/dev/null || true

apt-get clean
rm -rf /var/lib/apt/lists/*
CMPKGS
mark_stage CMPKGS
fi

# --- Kernel ------------------------------------------------------------------
if done_stage KERNEL; then skip KERNEL; else
step "Installing kernel and modules"
make -C "$LINUX" ARCH=arm64 CROSS_COMPILE=aarch64-linux-gnu- LOCALVERSION= \
    INSTALL_MOD_PATH="$MNT" INSTALL_MOD_STRIP=1 modules_install >/dev/null
install -D -m 0644 "$LINUX/arch/arm64/boot/Image" "$MNT/boot/vmlinuz-$KREL"
install -D -m 0644 "$LINUX/System.map" "$MNT/boot/System.map-$KREL"
install -D -m 0644 "$LINUX/.config"    "$MNT/boot/config-$KREL"
install -D -m 0644 "$DTB"              "$MNT/boot/dtb-$KREL"
mark_stage KERNEL
fi

# --- Firmware ----------------------------------------------------------------
step "Installing SP12 firmware"
[ -d "$HARRISON/lib/firmware/qcom" ] || die "Surface firmware missing.
Run: $WORK/firmware/fetch-surface-firmware.sh"
cp -a "$HARRISON/lib/firmware/qcom/." "$MNT/lib/firmware/qcom/"
mkdir -p "$MNT/usr/share/qcom"
cp -a "$HARRISON/usr/share/qcom/." "$MNT/usr/share/qcom/"

install -D -m 0644 "$TPLG" \
    "$MNT/lib/firmware/qcom/x1e80100/X1P42100-Microsoft-Surface-Pro-12in-tplg.bin"

# Wi-Fi: vendored UPSTREAM linux-firmware, not Debian's firmware-atheros.
# Debian ships WLAN.HMT.1.0.c5-00481 (2023-12-06), whose firmware answers every
# 5 GHz scan request with "received scan start failure event" -- 2.4 GHz works,
# 5 GHz is invisible. Upstream WLAN.HMT.1.1.c7-00108 fixes it (verified on
# hardware). Board data is byte-identical between the two, so this is purely a
# firmware fix. The files are package-owned, so divert them or an upgrade of
# firmware-atheros silently restores the broken version.
FWSRC=$WORK/firmware/ath12k/WCN7850/hw2.0
[ -f "$FWSRC/SHA256SUMS" ] || die "missing vendored ath12k firmware: $FWSRC"
( cd "$FWSRC" && sha256sum -c SHA256SUMS >/dev/null ) \
    || die "vendored ath12k firmware failed its checksum"

mkdir -p "$MNT/lib/firmware/ath12k/WCN7850/hw2.0"
for f in amss.bin board-2.bin m3.bin board.bin; do
    chroot "$MNT" dpkg-divert --local --rename --add \
        "/lib/firmware/ath12k/WCN7850/hw2.0/$f" >/dev/null 2>&1 || true
    install -D -m 0644 "$FWSRC/$f" "$MNT/lib/firmware/ath12k/WCN7850/hw2.0/$f"
done
printf '  ath12k firmware: %s\n' \
    "$(strings "$FWSRC/amss.bin" | grep -oE 'WLAN\.HMT\.[0-9a-zA-Z.\-]+' | sort -u | head -1)"

for f in /lib/firmware/qca/hmtbtfw20.tlv /lib/firmware/qca/hmtnv20.bin; do
    [ -f "$f" ] && install -D -m 0644 "$f" "$MNT/lib/firmware/qca/$(basename "$f")"
done

# Pinned ALSA UCM support. Debian's alsa-ucm-conf 1.2.14 has NO Surface Pro 12
# card at all (verified against upstream tag v1.2.14), so installing only the
# HiFi verb leaves UCM with nothing to match and PipeWire reports "Dummy Output".
# All three files are required:
#   x1e80100.conf                   - dispatcher, matches DMI and includes the card
#   MICROSOFT-Surface-Pro-12in.conf - card definition (WSA884x two-speaker init)
#   Surface12in-HiFi.conf           - the HiFi verb / routing
# mode 0644 because 0600 broke the tested user session.
UCM_DIR=$MNT/usr/share/alsa/ucm2/Qualcomm/x1e80100
# x1e80100.conf is OWNED by the alsa-ucm-conf package and Debian's copy has no
# Surface branch (its DMI_info is only board_vendor-product_family, and the
# machine list stops at Lenovo/CRD). An upgrade would silently restore it and
# audio would revert to "Dummy Output", so divert it first.
chroot "$MNT" dpkg-divert --local --rename --add \
    /usr/share/alsa/ucm2/Qualcomm/x1e80100/x1e80100.conf >/dev/null 2>&1 || true
for f in Surface12in-HiFi.conf MICROSOFT-Surface-Pro-12in.conf x1e80100.conf; do
    [ -f "$BRAND/$f" ] || die "missing UCM file: $BRAND/$f"
    install -D -m 0644 "$BRAND/$f" "$UCM_DIR/$f"
done
grep -q 'Surface-Pro-12in' "$UCM_DIR/x1e80100.conf" \
    || die "UCM dispatcher lacks the Surface Pro 12 branch"

# --- Firmware into the initramfs (the fix that made wifi/audio work) ---------
step "Adding firmware to the initramfs"
cat > "$MNT/etc/initramfs-tools/hooks/sp12-firmware" <<'HOOK'
#!/bin/sh
PREREQ=""
prereqs() { echo "$PREREQ"; }
case "${1:-}" in prereqs) prereqs; exit 0 ;; esac
. /usr/share/initramfs-tools/hook-functions

copy_tree() {
    [ -d "/lib/firmware/$1" ] || return 0
    mkdir -p "$DESTDIR/lib/firmware/$1"
    cp -a "/lib/firmware/$1/." "$DESTDIR/lib/firmware/$1/"
}
copy_file() {
    [ -e "/lib/firmware/$1" ] || return 0
    mkdir -p "$DESTDIR/lib/firmware/$(dirname "$1")"
    # -L dereferences: regulatory.db is an /etc/alternatives symlink, and a
    # dangling link in the initramfs is the same as no firmware at all.
    cp -aL "/lib/firmware/$1" "$DESTDIR/lib/firmware/$1"
}

copy_tree qcom/x1p42100/Microsoft/Surface12
copy_tree qcom/x1e80100
copy_tree ath12k/WCN7850/hw2.0
copy_file qca/hmtbtfw20.tlv
copy_file qca/hmtnv20.bin

# CONFIG_CFG80211=y, so the regulatory database is requested before root is
# mounted. Without it the kernel falls back to the world domain and 5 GHz
# becomes passive-scan only -- APs on 5 GHz simply never appear.
copy_file regulatory.db
copy_file regulatory.db.p7s
exit 0
HOOK
chmod 0755 "$MNT/etc/initramfs-tools/hooks/sp12-firmware"

# --- Audio notes --------------------------------------------------------------
# No boot-time mixer script. An earlier "speaker guard" zeroed every control and
# that alone caused silence: WSA_RX Digital Volume and PA Volume both declare
# mute=1 (0 is a hard mute), the DSP stream volume went to 0, and the state was
# persisted by alsa-utils so it survived reboots. The real protections need no
# script: the driver caps PA Volume at 6 (0 dB) and the pinned AudioReach
# topology carries the excursion/thermal limiter. Driver defaults + UCM are safe.

# --- Branding ----------------------------------------------------------------
step "Applying CyberMyth branding"
install -D -m 0644 "$BRAND/cm-logo-256.png" "$MNT/usr/share/pixmaps/cybermyth.png"
install -D -m 0644 "$BRAND/cm-logo-512.png" "$MNT/usr/share/pixmaps/cybermyth-512.png"
# Read by cybermyth-bootloader when it builds the installed system's loader.
install -D -m 0644 "$BRAND/grub-bg.png" "$MNT/usr/share/backgrounds/cybermyth-grub.png"
install -D -m 0644 "$BRAND/cybermyth-bg.png" "$MNT/usr/share/backgrounds/cybermyth.png"

write_os_release() {
    cat <<EOF
PRETTY_NAME="$OS_NAME $OS_VERSION"
NAME="$OS_NAME"
VERSION_ID="$OS_VERSION"
VERSION="$OS_VERSION"
VERSION_CODENAME=trixie
ID=$OS_ID
ID_LIKE=debian
ANSI_COLOR="1;36"
LOGO=cybermyth
HOME_URL="https://cybermyth.dev"
DOCUMENTATION_URL="https://cybermyth.dev/docs/ARM64/sp12.md"
SUPPORT_URL="https://cybermyth.dev/docs/devices.md"
BUG_REPORT_URL="https://github.com/CyberMyth-OS/Surface-Pro-12/issues"
VENDOR_NAME="CyberMyth OS"
VENDOR_URL="https://cybermyth.dev"
EOF
}
# /etc/os-release is a symlink to /usr/lib/os-release owned by base-files, so
# divert the real file to stop an upgrade restoring Debian branding.
chroot "$MNT" dpkg-divert --local --rename --add /usr/lib/os-release >/dev/null 2>&1 || true
write_os_release > "$MNT/usr/lib/os-release"
rm -f "$MNT/etc/os-release"
ln -sf ../usr/lib/os-release "$MNT/etc/os-release"

chroot "$MNT" dpkg-divert --local --rename --add /etc/issue >/dev/null 2>&1 || true
chroot "$MNT" dpkg-divert --local --rename --add /etc/issue.net >/dev/null 2>&1 || true
printf '%s %s \\n \\l\n\n' "$OS_NAME" "$OS_VERSION" > "$MNT/etc/issue"
printf '%s %s\n' "$OS_NAME" "$OS_VERSION" > "$MNT/etc/issue.net"
cat > "$MNT/etc/lsb-release" <<EOF
DISTRIB_ID=CyberMyth
DISTRIB_RELEASE=$OS_VERSION
DISTRIB_CODENAME=trixie
DISTRIB_DESCRIPTION="$OS_NAME $OS_VERSION"
EOF
printf '%s\n\n %s %s - Surface Pro 12\n\n' "$(cat /home/ice/cybermyth/SP12/work/branding/motd)" "$OS_NAME" "$OS_VERSION" > "$MNT/etc/motd"
echo "$HOSTNAME" > "$MNT/etc/hostname"
cat > "$MNT/etc/hosts" <<EOF
127.0.0.1	localhost
127.0.1.1	$HOSTNAME
EOF

# Plymouth boot splash
step "Installing Plymouth theme"
THEME=$MNT/usr/share/plymouth/themes/cybermyth
mkdir -p "$THEME"
install -m 0644 "$BRAND/cm-logo-512.png" "$THEME/logo.png"
cat > "$THEME/cybermyth.plymouth" <<'EOF'
[Plymouth Theme]
Name=CyberMyth
Description=CyberMyth OS boot splash
ModuleName=script

[script]
ImageDir=/usr/share/plymouth/themes/cybermyth
ScriptFile=/usr/share/plymouth/themes/cybermyth/cybermyth.script
EOF
# Deliberately minimal. A runtime error in a Plymouth script renders NOTHING --
# a blank screen -- so this avoids anything whose existence is not certain
# (no Math.*, no Plymouth.GetTime). A counter driven by the refresh callback is
# the documented way to animate.
cat > "$THEME/cybermyth.script" <<'EOF'
Window.SetBackgroundTopColor(0.039, 0.051, 0.063);
Window.SetBackgroundBottomColor(0.020, 0.027, 0.035);

logo.image  = Image("logo.png");
logo.sprite = Sprite(logo.image);
logo.sprite.SetX(Window.GetWidth()  / 2 - logo.image.GetWidth()  / 2);
logo.sprite.SetY(Window.GetHeight() / 2 - logo.image.GetHeight() / 2);
logo.sprite.SetZ(0);

progress = 0;
fun refresh_callback() {
    progress++;
    # simple triangular fade, no math library needed
    phase = progress % 100;
    if (phase > 50) phase = 100 - phase;
    logo.sprite.SetOpacity(0.6 + phase / 125);
}
Plymouth.SetRefreshFunction(refresh_callback);

fun quit_callback() {
    logo.sprite.SetOpacity(1);
}
Plymouth.SetQuitFunction(quit_callback);
EOF

# GNOME defaults: wallpaper + GDM logo
mkdir -p "$MNT/usr/share/glib-2.0/schemas"
cat > "$MNT/usr/share/glib-2.0/schemas/99_cybermyth.gschema.override" <<'EOF'
[org.gnome.desktop.background]
picture-uri='file:///usr/share/backgrounds/cybermyth.png'
picture-uri-dark='file:///usr/share/backgrounds/cybermyth.png'
primary-color='#0a0d10'

[org.gnome.desktop.screensaver]
picture-uri='file:///usr/share/backgrounds/cybermyth.png'
primary-color='#0a0d10'

[org.gnome.desktop.interface]
color-scheme='prefer-dark'

[org.gnome.shell]
enabled-extensions=['cybermyth-theme@cybermyth.dev']
favorite-apps=['cybermyth-calamares.desktop', 'anonymity-cli.desktop', 'firefox-esr.desktop', 'com.gexperts.Tilix.desktop', 'org.gnome.Nautilus.desktop', 'org.gnome.Settings.desktop']

[org.gnome.desktop.wm.preferences]
button-layout='appmenu:minimize,maximize,close'
EOF
# --- Login screen colour ------------------------------------------------------
# GDM's backdrop is not a wallpaper and not a dconf key: it is the CSS rule
#     #lockDialogGroup { background-color: #222226; }
# compiled into /usr/share/gnome-shell/gnome-shell-theme.gresource. That #222226
# is Debian's grey on the login and lock screens, and nothing in dconf or
# /etc/gdm3 can override it.
#
# The gresource holds only 8 resources and is stored UNCOMPRESSED. Extracting all
# 8 and recompiling with <file> (no compressed="true") reproduces Debian's blob
# byte-for-byte -- verified with cmp -- so this rewrites exactly one colour and
# leaves everything else identical.
CM_LOGIN_BG='#0a0d10'          # same dark as primary-color in the gschema override
step "Recolouring the login screen"
GST_REL=/usr/share/gnome-shell/gnome-shell-theme.gresource
GST=$MNT$GST_REL
if [ ! -f "$GST" ]; then
    printf '  gnome-shell theme gresource absent -- skipped\n'
else
    command -v gresource >/dev/null 2>&1 && command -v glib-compile-resources >/dev/null 2>&1 \
        || die "gresource / glib-compile-resources are missing on the build host.
    sudo apt install -y libglib2.0-bin libglib2.0-dev-bin"

    GRT=$(mktemp -d)
    mkdir -p "$GRT/theme"
    gresource list "$GST" > "$GRT/list.txt"
    while IFS= read -r res; do
        [ -n "$res" ] || continue
        gresource extract "$GST" "$res" > "$GRT/theme/$(basename "$res")"
    done < "$GRT/list.txt"

    # Recolour only the lock/login backdrop. The rule spans two lines: the
    # selector, then the declaration -- so match the selector and edit the line
    # after it, rather than every background-color in a 175 KB stylesheet.
    patched=0
    for css in "$GRT"/theme/gnome-shell-dark.css \
               "$GRT"/theme/gnome-shell-light.css \
               "$GRT"/theme/gnome-shell-high-contrast.css; do
        [ -f "$css" ] || continue
        sed -i "/^#lockDialogGroup {\$/{n;s/background-color: *#[0-9a-fA-F]\{3,8\}/background-color: $CM_LOGIN_BG/}" "$css"
        # Verify rather than assume the substitution landed -- a silently failed
        # sed here would ship Debian's grey while reporting success.
        if grep -A1 '^#lockDialogGroup {$' "$css" | grep -qF "$CM_LOGIN_BG"; then
            patched=$((patched+1))
        else
            rm -rf "$GRT"
            die "failed to recolour #lockDialogGroup in $(basename "$css") -- upstream CSS layout changed"
        fi
    done
    [ "$patched" -gt 0 ] || { rm -rf "$GRT"; die "no gnome-shell stylesheets found in the gresource"; }

    # Uncompressed, to match how Debian ships it.
    {
        printf '<?xml version="1.0" encoding="UTF-8"?>\n<gresources>\n'
        printf '  <gresource prefix="/org/gnome/shell/theme">\n'
        while IFS= read -r res; do
            [ -n "$res" ] || continue
            printf '    <file>%s</file>\n' "$(basename "$res")"
        done < "$GRT/list.txt"
        printf '  </gresource>\n</gresources>\n'
    } > "$GRT/theme/cybermyth-theme.gresource.xml"

    glib-compile-resources --sourcedir="$GRT/theme" \
        --target="$GRT/new.gresource" "$GRT/theme/cybermyth-theme.gresource.xml" \
        || { rm -rf "$GRT"; die "glib-compile-resources failed for the shell theme"; }

    # Divert Debian's copy: gnome-shell is upgradable and would otherwise put the
    # grey straight back on the next apt upgrade.
    chroot "$MNT" dpkg-divert --local --rename \
        --divert "$GST_REL.debian" --add "$GST_REL" >/dev/null 2>&1 || true
    install -m 0644 "$GRT/new.gresource" "$GST"
    printf '  login screen backdrop -> %s (%s stylesheet(s), %s bytes)\n' \
        "$CM_LOGIN_BG" "$patched" "$(stat -c %s "$GST")"
    rm -rf "$GRT"
fi

# --- Replace every Debian logo with the CyberMyth wolf -----------------------
# Debian's gdm3 does NOT read /etc/dconf/db/gdm.d. Its profile is
#   /usr/share/dconf/profile/gdm -> file-db:/var/lib/gdm3/greeter-dconf-defaults
# compiled from /usr/share/gdm/dconf/, where 90-debian-settings symlinks to
# /etc/gdm3/greeter.dconf-defaults. That file sets
#   logo='/usr/share/images/vendor-logos/logo-text-version-64.png'
# which is the "Debian 13" mark at the bottom of the login screen.
step "Replacing Debian logos with CyberMyth"

svg_wrap() {
    _src=$1; _dst=$2
    _w=$(magick identify -format '%w' "$_src")
    _h=$(magick identify -format '%h' "$_src")
    {
        printf '<svg xmlns="http://www.w3.org/2000/svg" xmlns:xlink="http://www.w3.org/1999/xlink" width="%s" height="%s" viewBox="0 0 %s %s">\n' "$_w" "$_h" "$_w" "$_h"
        printf '<image width="%s" height="%s" xlink:href="data:image/png;base64,%s"/>\n' "$_w" "$_h" "$(base64 -w0 "$_src")"
        printf '</svg>\n'
    } > "$_dst"
}

DBL=$MNT/usr/share/desktop-base/debian-logos
if [ -d "$DBL" ]; then
    # CyberMyth ships no version-stamped logo. Debian's "-text-version" files
    # must still be overwritten or its versioned branding survives the sweep, so
    # they are sourced from our plain "-text" artwork.
    brand_src() {
        case "$1" in
            -text-version) printf '%s/cm-logo-text-%s.png' "$BRAND" "$2" ;;
            *)             printf '%s/cm-logo%s-%s.png' "$BRAND" "$1" "$2" ;;
        esac
    }
    for sz in 64 128 256; do
        for variant in "" "-text" "-text-version"; do
            src=$(brand_src "$variant" "$sz")
            dst=$DBL/logo${variant}-${sz}.png
            [ -f "$src" ] && install -m 0644 "$src" "$dst"
        done
    done
    for variant in "" "-text" "-text-version"; do
        [ -e "$DBL/logo${variant}.svg" ] && \
            svg_wrap "$(brand_src "$variant" 256)" "$DBL/logo${variant}.svg"
    done
    printf '  replaced %s logo files\n' "$(ls -1 "$DBL" | wc -l)"
fi

# Debian emblems in every icon theme and size
for d in "$MNT/usr/share/icons/desktop-base" "$MNT/usr/share/icons/hicolor" \
         "$MNT/usr/share/icons/vendor"; do
    [ -d "$d" ] || continue
    while IFS= read -r f; do
        px=$(basename "$(dirname "$(dirname "$f")")"); px=${px%%x*}
        case "$px" in ''|*[!0-9]*) px=256 ;; esac
        magick "$BRAND/wolf-transparent.png" -resize x"$px" -background none \
            -gravity center -extent "${px}x${px}" "$f" 2>/dev/null || true
    done < <(find "$d" -name 'emblem-debian*.png' 2>/dev/null)
    while IFS= read -r f; do
        svg_wrap "$BRAND/cm-logo-256.png" "$f" 2>/dev/null || true
    done < <(find "$d" -name 'emblem-debian*.svg' 2>/dev/null)
done

# os-release LOGO=cybermyth resolves through the icon theme
install -D -m 0644 "$BRAND/cm-logo-256.png" \
    "$MNT/usr/share/icons/hicolor/256x256/apps/cybermyth.png"
install -D -m 0644 "$BRAND/cm-logo-128.png" \
    "$MNT/usr/share/icons/hicolor/128x128/apps/cybermyth.png"

# Our own copy of the login mark, independent of desktop-base
install -D -m 0644 "$BRAND/cm-logo-text-64.png" \
    "$MNT/usr/share/images/cybermyth/logo-text-64.png"

# --- Sweep: no Debian artwork may survive anywhere ---------------------------
# Filename/path sweep rather than a fixed list, so nothing is missed because a
# package moved a file. Every hit is reported so leftovers are auditable.
step "Sweeping for remaining Debian artwork"
# Record every file we rewrite. The filenames still contain "debian" (they are
# package-owned paths), so the audit must compare against this manifest rather
# than counting filenames -- otherwise it flags the files it just fixed.
SWEPT_MANIFEST=$(mktemp)
swept=0
while IFS= read -r f; do
    case "$f" in
        *.png)
            px=$(magick identify -format '%h' "$f" 2>/dev/null || echo 256)
            case "$px" in ''|*[!0-9]*) px=256 ;; esac
            [ "$px" -gt 1024 ] && px=1024
            magick "$BRAND/wolf-transparent.png" -resize x"$px" -background none \
                -gravity center -extent "${px}x${px}" "$f" 2>/dev/null || true
            printf '%s\n' "$f" >> "$SWEPT_MANIFEST" ;;
        *.svg) svg_wrap "$BRAND/cm-logo-256.png" "$f" 2>/dev/null || true
            printf '%s\n' "$f" >> "$SWEPT_MANIFEST" ;;
        *.jpg|*.jpeg)
            magick "$BRAND/cybermyth-bg.png" -resize "$(magick identify -format '%wx%h' "$f" 2>/dev/null || echo 1920x1080)^" \
                -gravity center -extent "$(magick identify -format '%wx%h' "$f" 2>/dev/null || echo 1920x1080)" \
                "$f" 2>/dev/null || true
            printf '%s\n' "$f" >> "$SWEPT_MANIFEST" ;;
    esac
    swept=$((swept+1))
done < <(find "$MNT/usr/share" "$MNT/usr/local/share" -type f \
             \( -iname '*debian*.png' -o -iname '*debian*.svg' \
                -o -iname '*debian*.jpg' -o -iname '*debian*.jpeg' \) 2>/dev/null)
printf '  replaced %s Debian image file(s)\n' "$swept"

# desktop-base theme wallpapers and login backgrounds -> CyberMyth background
while IFS= read -r f; do
    magick "$BRAND/cybermyth-bg.png" -resize 3072x2048 "$f" 2>/dev/null || true
done < <(find "$MNT/usr/share/desktop-base" "$MNT/usr/share/images/desktop-base" \
             -type f \( -iname '*.png' -o -iname '*.jpg' -o -iname '*.jpeg' \) 2>/dev/null \
             | grep -viE 'debian-logos|emblem')

# --- Background picker: exactly one wallpaper, and it is ours -----------------
# GNOME Settings -> Appearance -> Background lists every *.xml in
# /usr/share/gnome-background-properties/. On a stock build that directory holds
# 34 of them and none are ours:
#     10  desktop-base       (debian-joy, debian-emerald, debian-ceratopsian, ...)
#     24  gnome-backgrounds  (adwaita, blobs, drool, ...)
#
# Neither package can be purged to get rid of them:
#     gnome-control-center  Depends: desktop-base
#     gnome-core            Depends: gnome-backgrounds
# Removing either would take Settings or the GNOME session with it. So the lists
# are diverted out of the glob instead, and the wallpaper payloads deleted.
step "Restricting the background picker to CyberMyth"
GBP=/usr/share/gnome-background-properties
GBP_OFF=/var/lib/cybermyth/disabled-wallpapers
mkdir -p "$MNT$GBP" "$MNT$GBP_OFF"

# dpkg-divert, not rm: the CyberMyth repo is enabled in the image, so the first
# "apt upgrade" that refreshes desktop-base or gnome-backgrounds would put all
# 34 straight back. Diverting sends any future unpack to $GBP_OFF, outside the
# directory the picker reads, so the list cannot silently repopulate.
diverted=0
for x in "$MNT$GBP"/*.xml; do
    [ -e "$x" ] || continue
    b=$(basename "$x")
    [ "$b" = cybermyth.xml ] && continue
    chroot "$MNT" dpkg-divert --local --rename \
        --divert "$GBP_OFF/$b" --add "$GBP/$b" >/dev/null 2>&1 || true
    rm -f "$MNT$GBP_OFF/$b"
    diverted=$((diverted+1))
done
printf '  diverted %s third-party wallpaper list(s)\n' "$diverted"

# Our entry -- ONLY as a fallback. The cybermyth gnome-backgrounds package owns
# /usr/share/gnome-background-properties/cybermyth.xml and installs it during
# the CMPKGS stage, so by this point the file normally already exists and is
# dpkg-owned. Writing over it would modify a package-owned file behind dpkg's
# back and silently override whatever the package intends to list.
#
# This block therefore runs only when the package is absent, which is what keeps
# the picker populated on a build made without the CyberMyth repository.
# Schema matches desktop-base's own debian-joy.xml.
if [ -f "$MNT$GBP/cybermyth.xml" ]; then
    printf '  cybermyth.xml provided by the gnome-backgrounds package -- left alone\n'
else
    printf '  cybermyth.xml not present -- writing the built-in fallback\n'
cat > "$MNT$GBP/cybermyth.xml" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE wallpapers SYSTEM "gnome-wp-list.dtd">
<wallpapers>
  <wallpaper deleted="false">
    <name>CyberMyth</name>
    <filename>/usr/share/backgrounds/cybermyth.png</filename>
    <filename-dark>/usr/share/backgrounds/cybermyth.png</filename-dark>
    <options>zoom</options>
    <shade_type>solid</shade_type>
    <pcolor>#000000</pcolor>
    <scolor>#000000</scolor>
  </wallpaper>
</wallpapers>
EOF
chmod 0644 "$MNT$GBP/cybermyth.xml"
fi

# Delete the wallpaper payloads themselves, so no Debian or GNOME wallpaper is
# left on disk. gnome-backgrounds is 37 MB of jpg/png/svg and -- note -- 32 .jxl
# files, an extension the artwork sweep above never matched.
rm -rf "$MNT/usr/share/backgrounds/gnome"

# desktop-base ships its theme wallpapers, lockscreens and login backgrounds as
# SVG (<theme>-theme/wallpaper/contents/images/1920x1080.svg and friends). The
# sweep above only matched *.png/*.jpg/*.jpeg there, and the filename sweep only
# matched names containing "debian", so all 157 survived every previous build --
# including the one the active theme actually points at.
wp_removed=0
while IFS= read -r f; do
    rm -f "$f"
    wp_removed=$((wp_removed+1))
done < <(find "$MNT/usr/share/desktop-base" -type f -iname '*.svg' 2>/dev/null \
             | grep -viE 'debian-logos|emblem')
printf '  removed %s desktop-base wallpaper file(s)\n' "$wp_removed"

# Those wallpapers are reached through update-alternatives symlinks, NOT plain
# files:
#   /usr/share/images/desktop-base/desktop-background
#     -> /etc/alternatives/desktop-background
#     -> /usr/share/desktop-base/active-theme/wallpaper/contents/images/1920x1080.svg
# Having just deleted the targets, register ours at a higher priority than
# desktop-base's 70 so the chain resolves to a real file instead of dangling.
# Never write to the symlink paths directly -- that would replace an
# alternatives-managed link with a regular file and desync the database.
chroot "$MNT" update-alternatives --install \
    /usr/share/images/desktop-base/desktop-background desktop-background \
    /usr/share/backgrounds/cybermyth.png 100 >/dev/null 2>&1 || true
chroot "$MNT" update-alternatives --install \
    /usr/share/images/desktop-base/login-background.svg desktop-login-background \
    /usr/share/backgrounds/cybermyth.png 100 >/dev/null 2>&1 || true

# KDE-style wallpaper aliases (Joy, emerald, DebianTheme, ...) point into the
# theme dirs just emptied; drop the dangling Debian-named links.
# Guarded: under "set -o pipefail" a bare "find missing-dir | while" would exit
# non-zero and kill the build if the directory is absent.
if [ -d "$MNT/usr/share/wallpapers" ]; then
    while IFS= read -r l; do
        [ -n "$l" ] || continue
        [ -e "$l" ] || rm -f "$l"
    done < <(find "$MNT/usr/share/wallpapers" -maxdepth 1 -type l 2>/dev/null || true)
fi

# Restore CyberMyth's own wallpapers, last, after every sweep and divert above.
#
# Two things have happened to them by this point. The divert loop skips only the
# literal name "cybermyth.xml", so any OTHER file our gnome-backgrounds ships --
# cybermyth-mystic.xml, holding the mystic wallpapers -- was diverted out of the
# picker directory and deleted. And the artwork sweeps rewrote or removed files
# by pattern.
#
# The diversions must go FIRST: dpkg honours a diversion when it unpacks, so a
# reinstall on its own would write the file straight back to $GBP_OFF and report
# success while the picker stayed empty. Only diversions for our own files are
# removed; the Debian and GNOME wallpaper lists stay diverted.
step "Restoring CyberMyth wallpapers"
chroot "$MNT" /bin/bash -eu <<'GBREINSTALL'
export DEBIAN_FRONTEND=noninteractive

undiverted=0
while IFS= read -r orig; do
    case "$orig" in
        /usr/share/gnome-background-properties/cybermyth*)
            dpkg-divert --remove "$orig" >/dev/null 2>&1 || true
            undiverted=$((undiverted+1)) ;;
    esac
done < <(dpkg-divert --list | sed -n 's/.* diversion of \(.*\) to .*/\1/p')
printf '  removed %s diversion(s) on CyberMyth wallpaper lists\n' "$undiverted"

# --reinstall needs the index, which the apt and CMPKGS stages both cleaned.
apt-get update -qq
apt-get install -y --reinstall gnome-backgrounds
dpkg-query -W -f='  gnome-backgrounds ${Version}\n' gnome-backgrounds
apt-get clean
rm -rf /var/lib/apt/lists/*
GBREINSTALL

printf '  picker now lists %s wallpaper(s)\n' \
    "$(ls -1 "$MNT$GBP"/*.xml 2>/dev/null | wc -l)"
ls -1 "$MNT$GBP"/*.xml 2>/dev/null | sed 's|.*/|    |' || true

# Default user avatar: the wolf, never the Debian mark.
install -D -m 0644 "$BRAND/cm-logo-256.png" "$MNT/usr/share/pixmaps/faces/cybermyth.png"
install -D -m 0644 "$BRAND/cm-logo-256.png" "$MNT/var/lib/AccountsService/icons/$USERNAME"
mkdir -p "$MNT/var/lib/AccountsService/users"
cat > "$MNT/var/lib/AccountsService/users/$USERNAME" <<EOF
[User]
Session=
Icon=/var/lib/AccountsService/icons/$USERNAME
SystemAccount=false
EOF

# --- Suspend: disable PMIC wakeup sources -------------------------------------
# The Qualcomm battery manager exposes wakeup sources for AC / battery / USB /
# wireless. On this tablet they fire repeatedly and wake the machine out of
# suspend, so suspend never actually saves anything. Disabling them at boot is
# what makes suspend hold.
#
# tmpfiles.d rather than a udev rule or a unit: these are plain sysfs attributes
# that need writing exactly once per boot, which is precisely what "w" is for.
#
# The type is "w-" not "w": the trailing minus makes systemd-tmpfiles ignore a
# missing path instead of logging a failure every boot. qcom-battmgr-wls in
# particular does not exist on hardware without wireless charging.
step "Disabling PMIC wakeup sources"
install -d -m 0755 "$MNT/etc/tmpfiles.d"
cat > "$MNT/etc/tmpfiles.d/disable-pmic-wakeup.conf" <<'EOF'
# CyberMyth OS: force-disable wakeup on the Qualcomm battery manager nodes.
# These fire repeatedly on the Surface Pro 12 and wake the machine from suspend.
w- /sys/class/power_supply/qcom-battmgr-ac/power/wakeup - - - - disabled
w- /sys/class/power_supply/qcom-battmgr-bat/power/wakeup - - - - disabled
w- /sys/class/power_supply/qcom-battmgr-usb/power/wakeup - - - - disabled
w- /sys/class/power_supply/qcom-battmgr-wls/power/wakeup - - - - disabled
EOF
chmod 0644 "$MNT/etc/tmpfiles.d/disable-pmic-wakeup.conf"
printf '  wakeup disabled for qcom-battmgr ac/bat/usb/wls\n'

# --- First boot: grow root to fill the device --------------------------------
# The image ships shrunk to its actual contents, so it must expand itself the
# first time it runs on real storage. Runs once, then disables itself.
step "Installing first-boot root expansion"
cat > "$MNT/usr/local/sbin/cybermyth-expand-root" <<'EXPAND'
#!/bin/sh
# Grow the root partition and filesystem to fill the device, once.
set -eu
ROOT_SRC=$(findmnt -no SOURCE /)
case "$ROOT_SRC" in /dev/*) ;; *) exit 0 ;; esac

DISK=/dev/$(lsblk -no PKNAME "$ROOT_SRC")
PARTNUM=$(cat "/sys/class/block/${ROOT_SRC#/dev/}/partition" 2>/dev/null || echo "")
[ -n "$PARTNUM" ] || exit 0

# growpart relocates the backup GPT and extends the partition; it is a no-op
# if there is nothing to grow.
growpart "$DISK" "$PARTNUM" || true
partprobe "$DISK" 2>/dev/null || true
resize2fs "$ROOT_SRC" || true
exit 0
EXPAND
chmod 0755 "$MNT/usr/local/sbin/cybermyth-expand-root"

cat > "$MNT/etc/systemd/system/cybermyth-expand-root.service" <<'UNIT'
[Unit]
Description=Expand CyberMyth root filesystem to fill the device
DefaultDependencies=no
After=systemd-remount-fs.service
Before=sysinit.target
ConditionPathExists=!/var/lib/cybermyth/expanded

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/cybermyth-expand-root
ExecStartPost=/bin/sh -c 'mkdir -p /var/lib/cybermyth && touch /var/lib/cybermyth/expanded'
RemainAfterExit=yes

[Install]
WantedBy=sysinit.target
UNIT

# --- Tilix theming + VTE integration -----------------------------------------
# Applied as a system dconf default so it holds for any account the installer
# creates later, not just the live user.
step "Configuring Tilix and VTE"
mkdir -p "$MNT/etc/dconf/db/local.d" "$MNT/etc/dconf/profile"
cat > "$MNT/etc/dconf/profile/user" <<'EOF'
user-db:user
system-db:local
EOF
# Tilix ships this profile UUID as its default profile.
cat > "$MNT/etc/dconf/db/local.d/01-cybermyth-tilix" <<'EOF'
[com/gexperts/Tilix/profiles/2b7c4080-0ddd-46c5-8f23-563fd3ba789d]
visible-name='CyberMyth'
use-theme-colors=false
foreground-color='#54FFFF'
background-color='#000000'
use-transparent-background=true
background-transparency-percent=30
cursor-colors-set=true
cursor-foreground-color='#000000'
cursor-background-color='#54FFFF'
palette-name='CyberMyth'

[com/gexperts/Tilix/settings]
theme-variant='dark'
EOF

# Tilix needs VTE's shell integration for its "advanced paste"/title features,
# and Debian ships the script versioned. /etc/profile.d/vte.sh is the name the
# snippet below sources, so link it to whichever version is installed.
cat > "$MNT/usr/local/sbin/cybermyth-vte-link" <<'VTE'
#!/bin/sh
# Point /etc/profile.d/vte.sh at the installed versioned VTE script.
set -eu
for v in /etc/profile.d/vte-*.sh; do
    [ -e "$v" ] || continue
    ln -sf "$v" /etc/profile.d/vte.sh
    exit 0
done
exit 0
VTE
chmod 0755 "$MNT/usr/local/sbin/cybermyth-vte-link"

# The snippet the user asked for, added for existing and future accounts.
BASHRC_SNIPPET='
# Tilix / VTE shell integration
if [ $TILIX_ID ] || [ $VTE_VERSION ]; then
        source /etc/profile.d/vte.sh
fi'
for rc in "$MNT/etc/skel/.bashrc" "$MNT/home/$USERNAME/.bashrc" "$MNT/root/.bashrc"; do
    [ -f "$rc" ] || continue
    grep -q 'TILIX_ID' "$rc" || printf '%s\n' "$BASHRC_SNIPPET" >> "$rc"
done

# --- Default audio level -----------------------------------------------------
# WirePlumber stores route volume in LINEAR scale while the UI shows a cubic
# curve, so 30% on screen is 0.3^3 = 0.027. Applies only when no saved state
# exists, i.e. first boot -- it never fights the user's own volume choice.
step "Setting default audio level to 30%"
mkdir -p "$MNT/etc/wireplumber/wireplumber.conf.d"
cat > "$MNT/etc/wireplumber/wireplumber.conf.d/50-cybermyth-volume.conf" <<'EOF'
wireplumber.settings = {
  # 0.027 linear == 30% as displayed in the volume UI (0.3 ^ 3)
  device.routes.default-sink-volume = 0.027
  device.routes.default-source-volume = 0.5
}
EOF

# --- Installer ---------------------------------------------------------------
# Calamares is the only installer shipped. work/installer/cybermyth-install --
# the terminal installer used up to CyberMyth 1.0 -- is kept in the repository
# for reference but is deliberately NOT installed into the image: it was the
# fallback only until Calamares was proven on hardware, which it now is.

# --- Calamares ---------------------------------------------------------------
# The only installer. It removes itself from the installed system: the
# packages module purges calamares, and cybermyth-cleanup deletes the launchers
# and the two shellprocess helpers.
#
# Only these overrides are shipped. Everything they do not name --  mount.conf,
# users.conf, fstab.conf, welcome.conf, finished.conf, machineid.conf -- is
# deliberately left to calamares-settings-debian, so the SP12 installer behaves
# the same as the amd64 one wherever it does not need to differ.
step "Installing Calamares configuration"
install -d -m 0755 "$MNT/etc/calamares/modules" \
                   "$MNT/etc/calamares/branding/cybermyth"
# This step only ever copies files in, so on a resumed build anything dropped
# from the branding since the last run would survive and still take effect --
# a stale stylesheet.qss repaints the whole window, a stale slide1.png is dead
# weight. Clear the directory first so what ships is exactly what is installed
# below.
rm -f "$MNT/etc/calamares/branding/cybermyth/"*.qss \
      "$MNT/etc/calamares/branding/cybermyth/"*.png \
      "$MNT/etc/calamares/branding/cybermyth/"*.qml \
      "$MNT/etc/calamares/branding/cybermyth/branding.desc"
install -m 0644 "$CALA/etc/calamares/settings.conf" "$MNT/etc/calamares/settings.conf"
for f in "$CALA"/etc/calamares/modules/*.conf; do
    install -m 0644 "$f" "$MNT/etc/calamares/modules/$(basename "$f")"
done
install -m 0644 "$CALA"/etc/calamares/branding/cybermyth/branding.desc \
                "$CALA"/etc/calamares/branding/cybermyth/show.qml \
                "$MNT/etc/calamares/branding/cybermyth/"
# Branding artwork comes from the image's own assets, not a second copy.
# The -flat variants are the transparent originals composited onto #0a0d10:
# Calamares draws them over its own content area, and light artwork on
# transparency washes out there. show.qml reuses the same text logo for the
# install screen, so no separate slideshow image is shipped.
install -m 0644 "$BRAND/cm-logo-256-flat.png" "$BRAND/cm-logo-text-256-flat.png" \
                "$MNT/etc/calamares/branding/cybermyth/"

# The two shellprocess helpers referenced by modules/shellprocess-*.conf. They
# run inside the target chroot, so they are installed into the image and the
# cleanup helper removes them along with everything else installer-related.
install -D -m 0755 "$CALA/helpers/cybermyth-bootloader" \
    "$MNT/usr/sbin/cybermyth-bootloader"
install -D -m 0755 "$CALA/helpers/cybermyth-cleanup" \
    "$MNT/usr/sbin/cybermyth-cleanup"

# The launcher runs "pkexec calamares", and pkexec authenticates through
# polkit -- NOT sudo -- so the NOPASSWD sudoers drop-in does not apply and the
# live session prompts for the cybermyth password.
#
# Calamares ships its own action in
# /usr/share/polkit-1/actions/com.github.calamares.calamares.policy, so pkexec
# uses the id "com.github.calamares.calamares.pkexec.run" -- NOT the generic
# org.freedesktop.policykit.exec. Its default is allow_active=auth_admin, which
# is the prompt. Matching only the generic action does nothing at all.
# The generic id is matched too, in case a future calamares drops its .policy.
#
# This authorises one program for one account on a live image whose sudo is
# already passwordless. cybermyth-cleanup removes it, so no installed system
# inherits a passwordless pkexec path.
install -d -m 0755 "$MNT/etc/polkit-1/rules.d"
cat > "$MNT/etc/polkit-1/rules.d/49-cybermyth-calamares.rules" <<POLKIT
polkit.addRule(function(action, subject) {
    if (subject.user != "$USERNAME") { return; }
    if (action.id == "com.github.calamares.calamares.pkexec.run") {
        return polkit.Result.YES;
    }
    if (action.id == "org.freedesktop.policykit.exec" &&
        action.lookup("program") == "/usr/bin/calamares") {
        return polkit.Result.YES;
    }
});
POLKIT
chmod 0644 "$MNT/etc/polkit-1/rules.d/49-cybermyth-calamares.rules"

install -D -m 0644 "$CALA/cybermyth-calamares.desktop" \
    "$MNT/usr/share/applications/cybermyth-calamares.desktop"
install -D -m 0755 "$CALA/cybermyth-calamares.desktop" \
    "$MNT/home/$USERNAME/Desktop/cybermyth-calamares.desktop"
install -D -m 0755 "$CALA/cybermyth-calamares.desktop" \
    "$MNT/etc/skel/Desktop/cybermyth-calamares.desktop"

# Hide the three launchers that calamares and calamares-settings-debian ship,
# so the only installer in the dash is ours:
#   /usr/share/applications/calamares-install-debian.desktop  "Install Debian"
#   /usr/share/applications/calamares.desktop                 "Install System"
#   /etc/xdg/autostart/calamares-desktop-icon.desktop         drops a Debian
#                                                             icon on the desktop
#
# Done with XDG overrides rather than by deleting package files. Per the Desktop
# Entry Specification, an entry with the same desktop-file ID in an earlier
# XDG_DATA_DIRS component replaces the later one, and Hidden=true means "treat
# as if it did not exist". /usr/local/share precedes /usr/share, so these win
# and survive a reinstall of either package.
install -d -m 0755 "$MNT/usr/local/share/applications"
for d in calamares-install-debian calamares; do
    cat > "$MNT/usr/local/share/applications/$d.desktop" <<HIDDEN
[Desktop Entry]
Type=Application
Name=$d
NoDisplay=true
Hidden=true
HIDDEN
    chmod 0644 "$MNT/usr/local/share/applications/$d.desktop"
done

# The autostart entry has no higher-priority directory to be overridden from,
# so it is neutralised in place. Both keys are honoured: Hidden=true by the
# spec, X-GNOME-Autostart-enabled=false by GNOME specifically.
if [ -f "$MNT/etc/xdg/autostart/calamares-desktop-icon.desktop" ]; then
    cat > "$MNT/etc/xdg/autostart/calamares-desktop-icon.desktop" <<AUTOSTART
[Desktop Entry]
Type=Application
Name=Add Calamares Desktop Icon
Exec=/bin/true
NoDisplay=true
Hidden=true
X-GNOME-Autostart-enabled=false
AUTOSTART
fi

# --- GNOME Shell extension ---------------------------------------------------
step "Installing CyberMyth Shell extension"
EXTUUID=cybermyth-theme@cybermyth.dev
EXTDIR=$MNT/usr/share/gnome-shell/extensions/$EXTUUID
# unzip -o overwrites but never deletes, so on a resumed build a file dropped
# between extension versions would survive and the installed extension would be
# a mix of both. Clear the directory so what ships is exactly what is in the zip.
rm -rf "$EXTDIR"
mkdir -p "$EXTDIR"
unzip -q -o "$BRAND/cybermyth-theme.zip" -d "$EXTDIR"
[ -f "$EXTDIR/metadata.json" ] || die "extension did not unpack correctly"
find "$EXTDIR" -type d -exec chmod 0755 {} +
find "$EXTDIR" -type f -exec chmod 0644 {} +
printf '  installed %s\n' "$EXTUUID"

# --- System configuration ----------------------------------------------------
cat > "$MNT/etc/fstab" <<EOF
UUID=$ROOT_UUID	/		ext4	defaults,noatime	0 1
UUID=$ESP_UUID	/boot/efi	vfat	ro,umask=0077,noauto	0 0
EOF

step "Configuring inside chroot"
chroot "$MNT" /bin/bash -eu <<CHROOT
export DEBIAN_FRONTEND=noninteractive

# Desktop user -- GDM cannot log in as root.
if id "$USERNAME" >/dev/null 2>&1; then
    usermod -aG sudo,audio,video,netdev,plugdev,dialout "$USERNAME"
else
    useradd -m -s /bin/bash -G sudo,audio,video,netdev,plugdev,dialout "$USERNAME"
fi
echo "$USERNAME:$USERPASS" | chpasswd
# the installer launcher is placed before the account exists, so fix ownership
chown -R "$USERNAME:$USERNAME" "/home/$USERNAME" 2>/dev/null || true
chmod +x "/home/$USERNAME/Desktop/cybermyth-calamares.desktop" 2>/dev/null || true
passwd -l root

# --- Live session: autologin and passwordless sudo ---------------------------
# This is a LIVE INSTALLER image: it boots straight to a desktop whose only job
# is to run the installer, so a login prompt and a sudo prompt are friction with
# no security value -- the password is published in this build script anyway.
#
# BOTH of these are removed from the INSTALLED system: the calamares
# cybermyth-cleanup helper deletes the sudoers drop-in along with the live
# account. Leaving the drop-in behind would give every installed system
# passwordless root.
mkdir -p /etc/gdm3
cat > /etc/gdm3/daemon.conf <<GDMCONF
[daemon]
AutomaticLoginEnable = true
AutomaticLogin = $USERNAME

[security]

[xdmcp]

[chooser]

[debug]
GDMCONF

install -d -m 0750 /etc/sudoers.d
printf '%s ALL=(ALL) NOPASSWD:ALL\n' "$USERNAME" > /etc/sudoers.d/cybermyth-live
chmod 0440 /etc/sudoers.d/cybermyth-live
visudo -cf /etc/sudoers.d/cybermyth-live

systemctl enable cybermyth-expand-root.service   >/dev/null 2>&1 || true
systemctl enable NetworkManager.service          >/dev/null 2>&1 || true

systemctl enable gdm3.service                    >/dev/null 2>&1 || true
systemctl set-default graphical.target           >/dev/null 2>&1 || true

# Extension schemas must be compiled or the extension fails to load.
EXTDIR=/usr/share/gnome-shell/extensions/cybermyth-theme@cybermyth.dev
if [ -d "\$EXTDIR/schemas" ]; then
    glib-compile-schemas "\$EXTDIR/schemas" && echo "compiled extension schemas"
fi
glib-compile-schemas /usr/share/glib-2.0/schemas >/dev/null 2>&1 || true
/usr/local/sbin/cybermyth-vte-link || true
echo "vte.sh -> $(readlink -f /etc/profile.d/vte.sh 2>/dev/null || echo '(none)')"
dconf update >/dev/null 2>&1 || true

# Point the GDM greeter at our logo, then rebuild the file-db it actually reads.
if [ -f /etc/gdm3/greeter.dconf-defaults ]; then
    if grep -q '^[#[:space:]]*logo=' /etc/gdm3/greeter.dconf-defaults; then
        sed -i "s|^[#[:space:]]*logo=.*|logo='/usr/share/images/cybermyth/logo-text-64.png'|" \
            /etc/gdm3/greeter.dconf-defaults
    else
        printf "\n[org/gnome/login-screen]\nlogo='/usr/share/images/cybermyth/logo-text-64.png'\n" \
            >> /etc/gdm3/greeter.dconf-defaults
    fi
    echo "greeter logo -> $(grep -m1 '^logo=' /etc/gdm3/greeter.dconf-defaults)"
fi
# /usr/share/dconf/profile/gdm names this file-db explicitly.
mkdir -p /var/lib/gdm3
dconf compile /var/lib/gdm3/greeter-dconf-defaults /usr/share/gdm/dconf \
    && echo "compiled /var/lib/gdm3/greeter-dconf-defaults" \
    || echo "WARNING: gdm dconf compile failed"

# Do NOT swallow errors here: if the theme fails to apply, plymouth falls back
# and the splash silently never appears (which is what happened before).
plymouth-set-default-theme cybermyth
echo "default.plymouth -> $(readlink -f /etc/alternatives/default.plymouth)"

depmod -a "$KREL"
if [ -f "/boot/initrd.img-$KREL" ]; then
    update-initramfs -u -k "$KREL"
else
    update-initramfs -c -k "$KREL"
fi

echo "--- firmware inside initramfs ---"
for f in qcom/x1p42100/Microsoft/Surface12/qcadsp8380.mbn \
         qcom/x1p42100/Microsoft/Surface12/qccdsp8380.mbn \
         ath12k/WCN7850/hw2.0/amss.bin \
         ath12k/WCN7850/hw2.0/board-2.bin \
         qca/hmtbtfw20.tlv; do
    if lsinitramfs "/boot/initrd.img-$KREL" | grep -q "lib/firmware/\$f\$"; then
        echo "  OK      \$f"
    else
        echo "  MISSING \$f"
    fi
done
CHROOT

[ -f "$MNT/boot/initrd.img-$KREL" ] || die "initramfs was not generated"

# --- ESP ---------------------------------------------------------------------
step "Building fallback BOOTAA64.EFI"
mkdir -p "$MNT/boot/efi"
mount "$ESP_DEV" "$MNT/boot/efi"
mkdir -p "$MNT/boot/efi/EFI/BOOT" "$MNT/boot/efi/sp12"

# The boot commands below are byte-identical to the ones this image has always
# used; the menu wraps them, it does not regenerate them.
#
# The menu is drawn with gfxterm so it can carry the CyberMyth background and
# palette, but "terminal_output console" runs INSIDE the menu entry, right
# before "linux", to hand the panel back to the firmware before the kernel
# starts. Without that the screen goes black after GRUB: the kernel inherits
# whatever GOP mode gfxterm left set, and does not recover from it on this
# panel. gfxpayload is not an option -- it is x86-only and appears nowhere in
# the arm64 linux.mod. Proven on hardware. GRUB's own variables
# are escaped (\$prefix, \$grub_platform, \$?) so the shell leaves them for
# GRUB -- only $ROOT_UUID and $OS_VERSION are expanded here.
#
# Neither the Windows nor the firmware entry is automatic: those come from
# grub-mkconfig's /etc/grub.d/30_os-prober and 30_uefi-firmware, and this is a
# hand-written standalone config. Both are written out explicitly and both are
# self-detecting, so neither appears on a machine that lacks them.
LOADER_CFG=$(mktemp)
cat > "$LOADER_CFG" <<CFG
insmod all_video
insmod gfxterm
insmod png
insmod part_gpt
insmod fat
insmod search
insmod search_fs_file
insmod chain
insmod efifwsetup

set gfxmode=auto
terminal_output gfxterm
loadfont \$prefix/fonts/unicode.pf2
background_image \$prefix/cybermyth-bg.png
set color_normal=cyan/black
set color_highlight=black/cyan

set default=0
set timeout=10

menuentry "CyberMyth OS $OS_VERSION (Live)" --class cybermyth {
    terminal_output console
    search --no-floppy --file --set=root /sp12/SP12BOOT
    linux /sp12/vmlinuz root=UUID=$ROOT_UUID ro clk_ignore_unused pd_ignore_unused cma=128M efi=noruntime quiet splash console=tty0 stubble.dtb_override=true
    initrd /sp12/initrd.img
    devicetree /sp12/dtb
}

if search --no-floppy --file --set=cm_win /EFI/Microsoft/Boot/bootmgfw.efi; then
    menuentry "Windows Boot Manager" --class windows {
        terminal_output console
        insmod chain
        search --no-floppy --file --set=root /EFI/Microsoft/Boot/bootmgfw.efi
        chainloader /EFI/Microsoft/Boot/bootmgfw.efi
    }
fi

if [ "\$grub_platform" = "efi" ]; then
    fwsetup --is-supported
    if [ "\$?" = 0 ]; then
        menuentry "UEFI Firmware Settings" --class uefi {
            fwsetup
        }
    fi
fi
CFG
grub-mkstandalone --format=arm64-efi \
    --directory="$GRUBMODS" \
    --modules='all_video gfxterm png part_gpt fat search search_fs_file search_fs_uuid linux chain efifwsetup normal echo test configfile' \
    --output="$MNT/boot/efi/EFI/BOOT/BOOTAA64.EFI" \
    "boot/grub/grub.cfg=$LOADER_CFG" \
    "boot/grub/fonts/unicode.pf2=$GRUBFONT" \
    "boot/grub/cybermyth-bg.png=$BRAND/grub-bg.png"
rm -f "$LOADER_CFG"
grub-file --is-arm64-efi "$MNT/boot/efi/EFI/BOOT/BOOTAA64.EFI" \
    || die "generated loader is not a valid ARM64 EFI program"

install -m 0644 "$LINUX/arch/arm64/boot/Image" "$MNT/boot/efi/sp12/vmlinuz"
install -m 0644 "$MNT/boot/initrd.img-$KREL"   "$MNT/boot/efi/sp12/initrd.img"
install -m 0644 "$DTB"                          "$MNT/boot/efi/sp12/dtb"
: > "$MNT/boot/efi/sp12/SP12BOOT"
sync

# --- Verification ------------------------------------------------------------
step "Verifying image"
fail=0
check() {
    if [ -e "$2" ]; then printf '  OK      %s\n' "$1"
    else printf '  MISSING %s\n' "$1"; fail=$((fail+1)); fi
}
check "BOOTAA64.EFI"     "$MNT/boot/efi/EFI/BOOT/BOOTAA64.EFI"
check "grub background"  "$MNT/usr/share/backgrounds/cybermyth-grub.png"
check "ESP vmlinuz"      "$MNT/boot/efi/sp12/vmlinuz"
check "ESP initrd.img"   "$MNT/boot/efi/sp12/initrd.img"
check "ESP dtb"          "$MNT/boot/efi/sp12/dtb"
check "modules"          "$MNT/lib/modules/$KREL"
check "ADSP firmware"    "$MNT/lib/firmware/qcom/x1p42100/Microsoft/Surface12/qcadsp8380.mbn"
check "audio topology"   "$MNT/lib/firmware/qcom/x1e80100/X1P42100-Microsoft-Surface-Pro-12in-tplg.bin"
check "UCM verb"         "$MNT/usr/share/alsa/ucm2/Qualcomm/x1e80100/Surface12in-HiFi.conf"
check "UCM card def"     "$MNT/usr/share/alsa/ucm2/Qualcomm/x1e80100/MICROSOFT-Surface-Pro-12in.conf"
check "UCM dispatcher"   "$MNT/usr/share/alsa/ucm2/Qualcomm/x1e80100/x1e80100.conf"
check "ath12k amss"      "$MNT/lib/firmware/ath12k/WCN7850/hw2.0/amss.bin"
# 5 GHz only works on the newer firmware branch; fail rather than ship 1.0.c5
# grep -a searches the binary directly. Do NOT pipe `strings | grep -q` here:
# grep -q exits on first match, strings dies with SIGPIPE, and under `set -o
# pipefail` the pipeline returns 141 -- so a SUCCESSFUL match reports failure.
if grep -qa 'WLAN\.HMT\.1\.1' "$MNT/lib/firmware/ath12k/WCN7850/hw2.0/amss.bin" 2>/dev/null; then
    printf '  OK      ath12k firmware is 1.1.x (5 GHz capable)\n'
else
    printf '  MISSING ath12k firmware is not 1.1.x -- 5 GHz will not work\n'
    fail=$((fail+1))
fi
check "wifi board.bin"   "$MNT/lib/firmware/ath12k/WCN7850/hw2.0/board.bin"
check "BT firmware"      "$MNT/lib/firmware/qca/hmtbtfw20.tlv"
check "plymouth theme"   "$MNT/usr/share/plymouth/themes/cybermyth/cybermyth.plymouth"
check "wallpaper"        "$MNT/usr/share/backgrounds/cybermyth.png"
check "GDM logo"         "$MNT/usr/share/pixmaps/cybermyth.png"
check "gdm3"             "$MNT/usr/sbin/gdm3"
check "alsa ucm.conf"    "$MNT/usr/share/alsa/ucm2/ucm.conf"
check "installer icon"   "$MNT/home/$USERNAME/Desktop/cybermyth-calamares.desktop"
check "calamares"        "$MNT/usr/bin/calamares"
check "calamares config" "$MNT/etc/calamares/settings.conf"
check "calamares brand"  "$MNT/etc/calamares/branding/cybermyth/branding.desc"
check "cala bootloader"  "$MNT/usr/sbin/cybermyth-bootloader"
check "cala cleanup"     "$MNT/usr/sbin/cybermyth-cleanup"
check "efibootmgr"       "$MNT/usr/bin/efibootmgr"
check "live autologin"   "$MNT/etc/gdm3/daemon.conf"
check "live nopasswd"    "$MNT/etc/sudoers.d/cybermyth-live"
check "calamares polkit" "$MNT/etc/polkit-1/rules.d/49-cybermyth-calamares.rules"
check "audio default"    "$MNT/etc/wireplumber/wireplumber.conf.d/50-cybermyth-volume.conf"
check "shell extension"  "$MNT/usr/share/gnome-shell/extensions/cybermyth-theme@cybermyth.dev/metadata.json"
check "extension schema" "$MNT/usr/share/gnome-shell/extensions/cybermyth-theme@cybermyth.dev/schemas/gschemas.compiled"
check "user avatar"      "$MNT/var/lib/AccountsService/icons/$USERNAME"
check "background"       "$MNT/usr/share/backgrounds/cybermyth.png"
check "gdm greeter db"   "$MNT/var/lib/gdm3/greeter-dconf-defaults"

# --- Branding audit: fail rather than ship a half-branded image --------------
step "Branding audit"
# Filenames keep their package-owned "debian" names after we rewrite their
# contents, so compare against the sweep manifest instead of counting names.
find "$MNT/usr/share" "$MNT/usr/local/share" -type f \
    \( -iname '*debian*.png' -o -iname '*debian*.svg' -o -iname '*debian*.jpg' \) \
    2>/dev/null | sort -u > "$SWEPT_MANIFEST.found"
sort -u "$SWEPT_MANIFEST" > "$SWEPT_MANIFEST.done" 2>/dev/null || : > "$SWEPT_MANIFEST.done"
leftover_img=$(comm -23 "$SWEPT_MANIFEST.found" "$SWEPT_MANIFEST.done" | wc -l)
printf '  Debian-named image files: %s total, %s rewritten, %s NOT rewritten\n' \
    "$(wc -l < "$SWEPT_MANIFEST.found")" "$(wc -l < "$SWEPT_MANIFEST.done")" "$leftover_img"
if [ "$leftover_img" -gt 0 ]; then
    comm -23 "$SWEPT_MANIFEST.found" "$SWEPT_MANIFEST.done" | sed 's|^|    MISSED |' | head -10
fi

printf '  identity strings:\n'
for f in /usr/lib/os-release /etc/issue /etc/lsb-release /etc/hostname; do
    [ -f "$MNT$f" ] && printf '    %-22s %s\n' "$f" "$(head -1 "$MNT$f")"
done
if [ -f "$MNT/etc/gdm3/greeter.dconf-defaults" ]; then
    printf '    %-22s %s\n' "gdm logo" \
        "$(grep -m1 '^logo=' "$MNT/etc/gdm3/greeter.dconf-defaults" || echo '(not set)')"
fi
# Any Debian mention left in the files a user actually sees
# ID_LIKE=debian is deliberate: it is how software detects a Debian base.
resid=$(cat "$MNT/usr/lib/os-release" "$MNT/etc/issue" "$MNT/etc/issue.net" \
        "$MNT/etc/lsb-release" "$MNT/etc/motd" 2>/dev/null \
        | grep -i 'debian' | grep -vc '^ID_LIKE=' || true)
printf '  user-visible Debian strings (ID_LIKE excluded): %s\n' "$resid"

if [ "$leftover_img" -ne 0 ] || [ "$resid" -ne 0 ]; then
    printf '  WARNING: branding leftovers detected (listed above)\n'
    fail=$((fail+1))
fi

printf '\n  os-release:\n'; sed 's/^/    /' "$MNT/usr/lib/os-release"
printf '  user: %s (sudo), root login disabled\n' "$USERNAME"

umount "$MNT/boot/efi"
[ "$fail" -eq 0 ] || die "$fail required item(s) missing"

# --- Teardown BEFORE hashing -------------------------------------------------
step "Unmounting and detaching before shrink"
if mountpoint -q "$MNT/boot/efi"; then umount "$MNT/boot/efi"; fi
for d in dev/pts dev proc sys; do
    if mountpoint -q "$MNT/$d"; then umount -l "$MNT/$d"; fi
done
sync

# Processes started inside the chroot (dbus-daemon, gpg-agent, dpkg triggers)
# can still hold the mount for a few seconds, giving "target is busy". Retry,
# killing holders between attempts. Do NOT fall back to a lazy unmount here:
# the filesystem is about to be resized and must be genuinely quiescent.
for attempt in $(seq 1 12); do
    umount "$MNT" 2>/dev/null && break
    if [ "$attempt" -eq 1 ]; then printf '  mount busy, releasing holders...\n'; fi
    fuser -km "$MNT" >/dev/null 2>&1 || true
    sleep 2
done
if mountpoint -q "$MNT"; then
    printf '  still holding the mount:\n'
    fuser -vm "$MNT" 2>&1 | head -20 || true
    die "could not unmount $MNT cleanly -- refusing to resize a busy filesystem"
fi
sync

# --- Shrink to a flashable size ----------------------------------------------
# The build needs headroom, but a distributable image should be the size of its
# contents. Shrink the filesystem to its minimum plus a working margin, move the
# partition end to match, then truncate the file. First boot expands it again
# via cybermyth-expand-root.service.
if done_stage SHRINK; then
    skip SHRINK
    losetup -d "$LOOP"; LOOP=; sync
else
step "Shrinking image to its contents"
e2fsck -fy "$ROOT_DEV" >/dev/null 2>&1 || true

BLK=4096
MINBLK=$(resize2fs -P "$ROOT_DEV" 2>/dev/null | awk -F': *' '{print $2}' | tail -1)
printf '%s\n' "$MINBLK" | grep -Eq '^[0-9]+$' || die "could not determine minimum filesystem size"
# +900 MB of slack so the shipped image is usable before it expands
TARGETBLK=$(( MINBLK + (900 * 1024 * 1024 / BLK) ))
printf '  minimum: %s MB   target: %s MB\n' \
    "$(( MINBLK * BLK / 1024 / 1024 ))" "$(( TARGETBLK * BLK / 1024 / 1024 ))"

# On a re-shrink the filesystem already ends at the partition end, so a target
# even slightly larger than the current size would try to GROW past the
# partition and fail. Only ever shrink; never grow.
CURBLK=$(dumpe2fs -h "$ROOT_DEV" 2>/dev/null | awk -F': *' '/Block count/{print $2}')
printf '%s\n' "$CURBLK" | grep -Eq '^[0-9]+$' || CURBLK=0
if [ "$CURBLK" -gt 0 ] && [ "$TARGETBLK" -ge "$CURBLK" ]; then
    printf '  filesystem is already %s MB, at or below target -- not resizing\n' \
        "$(( CURBLK * BLK / 1024 / 1024 ))"
    TARGETBLK=$CURBLK
else
    resize2fs "$ROOT_DEV" "${TARGETBLK}" >/dev/null 2>&1 || die "resize2fs failed"
fi
e2fsck -fy "$ROOT_DEV" >/dev/null 2>&1 || true
sync
losetup -d "$LOOP"
LOOP=

# Rewrite partition 2 to end where the filesystem now does.
PSTART=$(sgdisk -i 2 "$OUT" | awk '/First sector/ {print $3}')
[ -n "$PSTART" ] || die "could not read partition start"
FSSECTORS=$(( TARGETBLK * BLK / 512 ))
PEND=$(( PSTART + FSSECTORS - 1 ))
sgdisk -d 2 "$OUT" >/dev/null
sgdisk -n "2:${PSTART}:${PEND}" -t 2:8300 -c 2:cybermyth-root "$OUT" >/dev/null
# Truncate FIRST, then relocate the backup GPT. Doing -e before the truncate
# puts the secondary GPT at the end of the OLD size, and the truncate then cuts
# it off -- leaving a header whose last-usable-sector is past the end of the
# file. The primary GPT still boots, but the kernel's parser rejects the table,
# so losetup --partscan produces no partition nodes at all.
truncate -s $(( (PEND + 34) * 512 )) "$OUT"
sgdisk -e "$OUT" >/dev/null 2>&1 || true   # backup GPT to the real end
sgdisk -v "$OUT" 2>&1 | grep -q 'No problems found' \
    || printf '  WARNING: sgdisk still reports GPT problems\n'
printf '  image is now %s (was %s)\n' \
    "$(numfmt --to=iec "$(stat -c %s "$OUT")")" "$IMG_SIZE"
mark_stage SHRINK
fi
sync

step "Generating checksum sidecar"
( cd "$(dirname "$OUT")" && sha256sum "$(basename "$OUT")" > "$(basename "$OUT").sha256" )
chown --reference="$(dirname "$OUT")" "$OUT" "$OUT.sha256" 2>/dev/null || true
cat "$OUT.sha256"

# --- Compressed artifact for distribution ------------------------------------
step "Compressing for distribution"
# -12 rather than -19: on a multi-GB image the top levels cost a great deal of
# time for a few percent. Re-compress at -19 for a public release if wanted.
zstd -12 -T0 -f -o "$OUT.zst" "$OUT" >/dev/null 2>&1 \
    && printf '  %s -> %s\n' \
        "$(numfmt --to=iec "$(stat -c %s "$OUT")")" \
        "$(numfmt --to=iec "$(stat -c %s "$OUT.zst")")" \
    || printf '  (compression skipped)\n'
# An `[ -f x ] && cmd` here would abort the whole script under `set -e` when the
# compressed file is absent, losing the final report. Use an explicit if.
if [ -f "$OUT.zst" ]; then
    ( cd "$(dirname "$OUT")" && sha256sum "$(basename "$OUT").zst" > "$(basename "$OUT").zst.sha256" )
    chown --reference="$(dirname "$OUT")" "$OUT.zst" "$OUT.zst.sha256" 2>/dev/null || true
fi

printf '\nRESULT: PASS -- %s\n' "$OUT"
printf 'Kernel: %s\nRoot UUID: %s\nLogin: %s / %s\n' \
    "$KREL" "$ROOT_UUID" "$USERNAME" "$USERPASS"
printf '\nWrite it with:\n  sudo %s/write-usb.sh %s /dev/sda\n' "$WORK" "$OUT"
