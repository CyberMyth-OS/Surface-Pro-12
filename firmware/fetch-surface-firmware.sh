#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright (C) 2026 Toshith Yadav
# Fetch the Qualcomm/Microsoft Surface Pro 12 firmware needed by the image.
#
# These blobs are NOT vendored into this repository on purpose. They are
# proprietary Qualcomm/Microsoft binaries extracted from the device, shipped
# without a licence granting redistribution. Each builder obtains them
# themselves, from a pinned upstream commit, exactly as the upstream Surface
# Pro 12 project requires (its firmware/sources.yaml marks them
# redistribute_from_this_project: false).
#
# Usage: work/firmware/fetch-surface-firmware.sh
# Result: work/firmware/qcom/  (consumed by build-cybermyth-desktop.sh)

set -euo pipefail

HERE=$(cd -- "$(dirname -- "$0")" && pwd)
DEST=$HERE/qcom
SRC_URL=https://github.com/harrisonvanderbyl/surface-pro-12-inch-linux.git
SRC_COMMIT=ea0f07e66beea95898d96fbeb6daa472f4735af3

die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

if [ -d "$DEST/lib/firmware/qcom" ] && [ -d "$DEST/usr/share/qcom" ]; then
    printf 'Firmware already present at %s\n' "$DEST"
    exit 0
fi

command -v git >/dev/null || die "git is required"

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

printf 'Cloning pinned firmware source...\n'
git clone -q "$SRC_URL" "$TMP/src"
git -C "$TMP/src" checkout -q "$SRC_COMMIT"

actual=$(git -C "$TMP/src" rev-parse HEAD)
[ "$actual" = "$SRC_COMMIT" ] || die "expected commit $SRC_COMMIT, got $actual"

[ -d "$TMP/src/lib/firmware/qcom" ] || die "firmware tree missing from the checkout"

mkdir -p "$DEST/lib/firmware" "$DEST/usr/share"
cp -a "$TMP/src/lib/firmware/qcom" "$DEST/lib/firmware/"
cp -a "$TMP/src/usr/share/qcom"    "$DEST/usr/share/"

printf 'Fetched from commit %s\n' "$SRC_COMMIT"
find "$DEST" -type f | wc -l | sed 's/^/  files: /'
du -sh "$DEST" | awk '{print "  size:  "$1}'
printf '\nThese are third-party proprietary blobs. Do not redistribute them.\n'
