#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright (C) 2026 Toshith Yadav
#
# Build the CyberMyth SP12 kernel from the pinned inputs in this directory.
# Cross-compiles arm64 on an x86_64 host. See ../../kernel.md.
#
#   build-kernel.sh [--source DIR] [--jobs N] [--deb]
#
#     --source DIR   kernel tree (default ../../linux)
#     --jobs N       parallel jobs (default 10; not nproc, see below)
#     --deb          also build .deb packages with bindeb-pkg
#
# Re-running is safe: it only prepares the tree if it is not already prepared.

set -euo pipefail

HERE=$(cd -- "$(dirname -- "$0")" && pwd)
SRC=$(cd -- "$HERE/../.." && pwd)/linux-7.2.3
JOBS=10
MAKE_DEB=0

PATCH=$HERE/sp12-v7.2-rc7.patch
ADSP_PATCH=$HERE/0001-remoteproc-qcom-q6v5-Make-handover-IRQ-one-shot.patch
CONFIG=$HERE/config-cybermyth-sp12

die()  { printf '\nERROR: %s\n' "$*" >&2; exit 1; }
step() { printf '\n=== %s ===\n' "$*"; }

while [ "$#" -gt 0 ]; do
    case "$1" in
        --source) SRC=$2; shift 2 ;;
        --jobs)   JOBS=$2; shift 2 ;;
        --deb)    MAKE_DEB=1; shift ;;
        -h|--help) sed -n '5,15p' "$0"; exit 0 ;;
        *) die "unknown argument: $1" ;;
    esac
done

export ARCH=arm64 CROSS_COMPILE=aarch64-linux-gnu-

# --- inputs ------------------------------------------------------------------
[ -f "$PATCH" ]  || die "missing $PATCH"
[ -f "$CONFIG" ] || die "missing $CONFIG"
command -v aarch64-linux-gnu-gcc >/dev/null \
    || die "cross toolchain missing: sudo apt install gcc-aarch64-linux-gnu"

# --- source tree -------------------------------------------------------------
# Works with a plain extracted tarball (linux-7.2.3) or a git checkout.
[ -f "$SRC/Makefile" ] || die "no kernel source at $SRC"
KVER=$(awk -F' = ' '/^VERSION/{v=$2} /^PATCHLEVEL/{p=$2} /^SUBLEVEL/{s=$2} END{print v"."p"."s}' "$SRC/Makefile")
printf '  source: %s (Linux %s)\n' "$SRC" "$KVER"
case "$KVER" in
    7.2.3) ;;
    *) printf '  WARNING: expected Linux 7.2.3, found %s -- the patch may not apply\n' "$KVER" ;;
esac

# --- patches -----------------------------------------------------------------
if [ -f "$SRC/drivers/rtc/rtc-surface.c" ]; then
    printf '  patches already applied\n'
else
    step "Applying SP12 patches"
    # patch(1) rather than `git apply`: the source may be an extracted tarball.
    ( cd "$SRC" && patch -p1 --dry-run --force < "$PATCH" >/dev/null ) \
        || die "patch does not apply cleanly to $SRC"
    ( cd "$SRC" && patch -p1 --force < "$PATCH" >/dev/null )
fi
[ -f "$SRC/arch/arm64/boot/dts/qcom/x1p42100-microsoft-sp12in.dts" ] \
    || die "SP12 device tree missing after patching"

# The ADSP handover fix is a BACKPORT of mainline commit bb7c5d6f5b41,
# "remoteproc: qcom: q6v5: Make handover IRQ one-shot" (Abel Vesa, merged
# 2026-07-15). It is absent from the whole 7.2.x stable series because it
# landed after 7.2 was cut. Drop this patch once the base kernel contains it.
# Guarded independently so a tree carrying only the hardware patch still gets it.
if grep -q handover_irq_enabled "$SRC/drivers/remoteproc/qcom_q6v5.h" 2>/dev/null; then
    printf '  ADSP handover patch already applied\n'
else
    step "Applying the ADSP handover patch"
    ( cd "$SRC" && patch -p1 --dry-run --force < "$ADSP_PATCH" >/dev/null ) \
        || die "ADSP handover patch does not apply cleanly to $SRC"
    ( cd "$SRC" && patch -p1 --force < "$ADSP_PATCH" >/dev/null )
fi
grep -q handover_irq_enabled "$SRC/drivers/remoteproc/qcom_q6v5.c" \
    || die "ADSP handover patch missing after patching"

# --- config ------------------------------------------------------------------
step "Applying the CyberMyth config"
cp "$CONFIG" "$SRC/.config"
make -C "$SRC" olddefconfig >/dev/null

# --- build -------------------------------------------------------------------
# LOCALVERSION= must be SET but empty. Without it setlocalversion appends
# "-dirty" (the patches are uncommitted working-tree changes) and the release
# stops matching the module directory, initramfs and bootloader config.
step "Building with $JOBS jobs"
printf '  release: %s\n' "$(make -C "$SRC" -s LOCALVERSION= kernelrelease)"
make -C "$SRC" -j"$JOBS" LOCALVERSION= Image Image.gz dtbs modules

if [ "$MAKE_DEB" = "1" ]; then
    step "Building .deb packages"
    make -C "$SRC" -j"$JOBS" LOCALVERSION= bindeb-pkg
fi

# --- report ------------------------------------------------------------------
KREL=$(cat "$SRC/include/config/kernel.release")
DTB=$SRC/arch/arm64/boot/dts/qcom/x1p42100-microsoft-sp12in.dtb
step "Done"
printf '  release : %s\n' "$KREL"
printf '  Image   : %s\n' "$(du -h "$SRC/arch/arm64/boot/Image" | cut -f1)"
printf '  DTB     : %s\n' "$(du -h "$DTB" | cut -f1)"
printf '  modules : %s\n' "$(find "$SRC" -name '*.ko' | wc -l)"

case "$KREL" in
    *-dirty) printf '\n  WARNING: release ends in -dirty; LOCALVERSION= was not applied\n' ;;
esac

printf '\nNext: sudo %s/build-cybermyth-desktop.sh --fresh\n' "$(cd -- "$HERE/.." && pwd)"
