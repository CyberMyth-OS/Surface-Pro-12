#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright (C) 2026 Toshith Yadav
#
# Auto-rotate / ambient-light / compass support for the Surface Pro 12.
#
# RUN THIS ON THE TABLET, not on the build host: both components are native
# arm64 binaries that talk to the on-device ADSP.
#
# Sensors on this device do NOT go through an ordinary IIO kernel driver. They
# live on the Snapdragon Sensor Core inside the ADSP, and are reached like this:
#
#   /usr/share/qcom/.../sensors/registry   sensor config (already in the image)
#            |
#       hexagonrpcd  <--- talks to the ADSP over /dev/fastrpc-adsp
#            |
#     iio-sensor-proxy (built WITH -Dssc-support=enabled)
#            |
#       GNOME auto-rotate
#
# The image already ships the registry. Everything below is the machinery that
# reads it, none of which is currently installed.
#
# NOTE ON THE DEVICE NODE: upstream's unit uses /dev/fastrpc-adsp-secure. This
# device does not have that node and does not need it. Our hamoa.dtsi marks the
# ADSP fastrpc node "qcom,non-secure-domain", and drivers/misc/fastrpc.c names
# the node from exactly that property:
#     secure_dsp = !of_property_read_bool(rdev->of_node, "qcom,non-secure-domain");
#     name = "fastrpc-%s%s", domain, is_secured ? "-secure" : "";
# ADSP therefore gets ONE node, /dev/fastrpc-adsp. (CDSP gets both, because the
# driver registers both unconditionally for CDSP/GDSP.) No kernel change.

set -euo pipefail

# --- pinned inputs -----------------------------------------------------------
HEXAGONRPC_URL=https://github.com/harrisonvanderbyl/hexagonrpc
HEXAGONRPC_COMMIT=78b67e2f00df

ISP_URL=https://github.com/harrisonvanderbyl/iio-sensor-proxy
ISP_COMMIT=fcd5b5cf431b

FASTRPC_NODE=/dev/fastrpc-adsp

# Mount matrix from the upstream Surface Pro 12 udev rule. If auto-rotate works
# but the orientation is wrong or inverted, this is the line to change.
ACCEL_MATRIX="-1, 0, 0; 0, -1, 0; 0, 0, 1"

say()  { printf '\n\033[1m==> %s\033[0m\n' "$*"; }
info() { printf '    %s\n' "$*"; }
die()  { printf '\033[31mERROR: %s\033[0m\n' "$*" >&2; exit 1; }

ENABLE=0
[ "${1:-}" = "--enable" ] && ENABLE=1

[ "$(uname -m)" = "aarch64" ] || die "run this on the tablet -- these are native arm64 builds (got $(uname -m))"
[ "$(id -u)" -ne 0 ] || die "run as your normal user; it calls sudo where needed"

# --- 0. preconditions --------------------------------------------------------
say "Checking preconditions"
[ -e "$FASTRPC_NODE" ] || die "$FASTRPC_NODE is missing.
The fastrpc module has not loaded, or the ADSP did not come up. Check:
    lsmod | grep fastrpc
    sudo dmesg | grep -i fastrpc"
info "fastrpc node: $FASTRPC_NODE"

REG=/usr/share/qcom
[ -d "$REG" ] || die "$REG missing -- the sensor registry is not installed.
It comes from the image build (build-cybermyth-desktop.sh copies usr/share/qcom)."
info "sensor registry: present"

# --- 1. build dependencies ---------------------------------------------------
say "Installing build dependencies"
sudo apt-get install -y --no-install-recommends \
    git meson ninja-build build-essential pkg-config \
    libudev-dev libgudev-1.0-dev systemd-dev \
    libpolkit-gobject-1-dev libgtk-3-dev

# --- 2. helper: clone at a pinned commit -------------------------------------
# Verifies what was actually checked out. A moved branch or a rewritten tag
# would otherwise be built silently.
clone_pinned() {
    _url=$1; _commit=$2; _dir=$3
    rm -rf "$_dir"
    git clone --quiet "$_url" "$_dir"
    git -C "$_dir" checkout --quiet "$_commit"
    _got=$(git -C "$_dir" rev-parse HEAD)
    case "$_got" in
        "$_commit"*) info "$(basename "$_dir") @ $_got" ;;
        *) die "$_dir: expected commit $_commit, got $_got" ;;
    esac
}

WORKDIR=$(mktemp -d)
trap 'rm -rf "$WORKDIR"' EXIT

# --- 3. hexagonrpcd ----------------------------------------------------------
say "Building hexagonrpcd"
clone_pinned "$HEXAGONRPC_URL" "$HEXAGONRPC_COMMIT" "$WORKDIR/hexagonrpc"
( cd "$WORKDIR/hexagonrpc" && meson setup build >/dev/null && ninja -C build >/dev/null )
sudo ninja -C "$WORKDIR/hexagonrpc/build" install >/dev/null
# meson installs libhexagonrpc.so under $prefix/lib/<triplet>. Debian searches
# /usr/local/lib/<triplet>, but only via the ld.so cache -- without refreshing
# it the daemon dies with:
#   error while loading shared libraries: libhexagonrpc.so.0.4
sudo ldconfig
[ -x /usr/local/bin/hexagonrpcd ] || die "hexagonrpcd did not install to /usr/local/bin"
# Verify it actually LINKS. An installed binary that cannot resolve its own
# shared library passes an -x test and then fails at runtime.
# grep -c, not grep -q: under "set -o pipefail" grep -q closes the pipe on the
# first match, ldd dies of SIGPIPE and the pipeline reports 141 -- here that
# would silently SKIP the check exactly when libraries are missing.
if [ "$(ldd /usr/local/bin/hexagonrpcd 2>/dev/null | grep -c "not found" || true)" -gt 0 ]; then
    ldd /usr/local/bin/hexagonrpcd | grep "not found" | sed 's/^/      /'
    die "hexagonrpcd has unresolved libraries even after ldconfig.
Check where meson put them:  find /usr/local/lib -name 'libhexagonrpc*'
and that the directory is searched:  ldconfig -p | grep hexagonrpc"
fi
info "installed: /usr/local/bin/hexagonrpcd (libraries resolve)"

# --- 4. iio-sensor-proxy with SSC support ------------------------------------
# prefix=/usr/local deliberately. Debian's iio-sensor-proxy owns the same paths
# under /usr, and it is built WITHOUT SSC support -- so if this went to /usr, an
# apt upgrade would silently replace it and every sensor would go dead with no
# error anywhere. /usr/local keeps the two side by side.
say "Building iio-sensor-proxy (SSC-enabled)"
clone_pinned "$ISP_URL" "$ISP_COMMIT" "$WORKDIR/iio-sensor-proxy"
( cd "$WORKDIR/iio-sensor-proxy" && meson setup _build -Dssc-support=enabled -Dprefix=/usr/local >/dev/null )
sudo ninja -C "$WORKDIR/iio-sensor-proxy/_build" install >/dev/null
sudo ldconfig
[ -x /usr/local/libexec/iio-sensor-proxy ] \
    || die "iio-sensor-proxy did not install to /usr/local/libexec"
info "installed: /usr/local/libexec/iio-sensor-proxy"

if dpkg -l iio-sensor-proxy >/dev/null 2>&1; then
    sudo apt-mark hold iio-sensor-proxy >/dev/null
    info "held Debian's iio-sensor-proxy (it has no SSC support)"
fi

if [ "$ENABLE" -eq 0 ]; then
cat <<EOF

$(printf '\033[1m')Built and installed. Nothing enabled yet -- test by hand first.$(printf '\033[0m')

  1. Start the RPC daemon in one terminal:

       sudo /usr/local/bin/hexagonrpcd -f $FASTRPC_NODE

     If it rejects the node or exits, try the upstream flag too:

       sudo /usr/local/bin/hexagonrpcd --help
       sudo /usr/local/bin/hexagonrpcd -f $FASTRPC_NODE -s

  2. In a second terminal, confirm sensors appeared:

       ls /sys/bus/iio/devices/
       sudo /usr/local/libexec/iio-sensor-proxy --verbose

  3. In a third, watch orientation change as you tilt the tablet:

       monitor-sensor

Once that works, wire it up permanently:

       $0 --enable

EOF
    exit 0
fi

# --- 5. udev rule ------------------------------------------------------------
# Upstream matches KERNEL=="fastrpc-adsp-secure" for the mount matrix. That node
# does not exist here, so the match is widened to fastrpc-adsp* -- without it the
# accelerometer is found but its axes are unrotated, which reads as "auto-rotate
# is broken" in a subtler way than not working at all.
say "Installing udev rule"
sudo tee /etc/udev/rules.d/61-sensor-surface-pro-12.rules >/dev/null <<EOF
ACTION=="add|change", SUBSYSTEM=="misc", KERNEL=="fastrpc-adsp*", \\
  ENV{ACCEL_MOUNT_MATRIX}="$ACCEL_MATRIX"
# The SSC fork's own 80-iio-sensor-proxy.rules tags only ssc-light and
# ssc-compass; the ssc-accel driver exists but never probes without this tag.
SUBSYSTEM=="misc", KERNEL=="fastrpc-adsp*", ENV{IIO_SENSOR_PROXY_TYPE}+="ssc-accel"
EOF

# --- 6. services -------------------------------------------------------------
say "Installing systemd units"
sudo tee /etc/systemd/system/hexagonrpc.service >/dev/null <<EOF
[Unit]
Description=HexagonRPC Service (ADSP sensor bridge)
After=network.target

[Service]
ExecStart=/usr/local/bin/hexagonrpcd -f $FASTRPC_NODE
Restart=on-failure

[Install]
WantedBy=multi-user.target
EOF

# Same unit name as Debian's, in /etc -- which takes precedence over the
# /usr/lib one, so this shadows the non-SSC build rather than racing it.
sudo tee /etc/systemd/system/iio-sensor-proxy.service >/dev/null <<'EOF'
[Unit]
Description=IIO Sensor Proxy Service (SSC-enabled)
After=network.target hexagonrpc.service
Requires=hexagonrpc.service

[Service]
ExecStart=/usr/local/libexec/iio-sensor-proxy
Restart=on-failure

[Install]
WantedBy=multi-user.target
EOF

sudo systemctl daemon-reload
sudo systemctl enable --now hexagonrpc.service iio-sensor-proxy.service
sudo udevadm control --reload-rules
sudo udevadm trigger --subsystem-match=misc

say "Done"
info "verify:  monitor-sensor"
info "         ls /sys/bus/iio/devices/"
info "         systemctl status hexagonrpc iio-sensor-proxy"
