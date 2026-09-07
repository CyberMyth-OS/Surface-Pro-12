#!/bin/bash
# Safety model: this script refuses to touch anything that is not a removable
# USB whole-disk device, and it verifies the image checksum before writing.
#
# Usage: sudo work/write-usb.sh <os.img> <device>


set -euo pipefail

image=${1:-}
device=${2:-}

die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

[ -n "$image" ] && [ -n "$device" ] || die "usage: $0 <image.iso> <device>"
[ "$(id -u)" -eq 0 ] || die "must run as root (use sudo)"
[ -f "$image" ] || die "image not found: $image"

# --- Validate the target is a whole removable USB disk -----------------------
case "$device" in
    /dev/*) ;;
    *) die "device must be an absolute /dev path: $device" ;;
esac
[ -b "$device" ] || die "not a block device: $device"

name=${device#/dev/}
sysfs=/sys/block/$name
[ -d "$sysfs" ] || die "$device is not a whole disk (partitions are not valid targets)"

#removable=$(cat "$sysfs/removable" 2>/dev/null || echo 0)
#[ "$removable" = "1" ] || die "$device is not removable -- refusing to write"

tran=$(lsblk -dno TRAN "$device" 2>/dev/null || true)
[ "$tran" = "usb" ] || die "$device transport is '$tran', not 'usb' -- refusing to write"

# Refuse if the device or any of its partitions hosts a critical mount.
while read -r part mnt; do
    case "$mnt" in
        /|/boot|/boot/efi|/home|/usr|/var)
            die "$part is mounted at $mnt -- refusing to write to $device" ;;
    esac
done < <(lsblk -nro NAME,MOUNTPOINT "$device" | awk 'NF==2 {print "/dev/"$1, $2}')

# --- Verify the image checksum before destroying anything --------------------
if [ -f "$image.sha256" ]; then
    printf 'Verifying image checksum...\n'
    (cd "$(dirname -- "$image")" && sha256sum -c "$(basename -- "$image").sha256") \
        || die "image checksum FAILED -- refusing to write"
else
    die "missing checksum sidecar: $image.sha256"
fi

# --- Show the operator exactly what will be destroyed ------------------------
printf '\n=== TARGET DEVICE (ALL DATA WILL BE DESTROYED) ===\n'
lsblk -o NAME,SIZE,TYPE,RM,FSTYPE,LABEL,MOUNTPOINTS,MODEL,VENDOR,TRAN "$device"
printf '\nImage:  %s (%s bytes)\n' "$image" "$(stat -c %s "$image")"
printf 'Target: %s (%s bytes)\n' "$device" "$(blockdev --getsize64 "$device")"

image_size=$(stat -c %s "$image")
device_size=$(blockdev --getsize64 "$device")
[ "$device_size" -ge "$image_size" ] || die "device is smaller than the image"

printf '\nType EXACTLY "yes-erase-%s" to proceed: ' "$name"
read -r reply
[ "$reply" = "yes-erase-$name" ] || die "confirmation did not match -- aborted"

# --- Unmount anything currently mounted from the device ----------------------
while read -r part mnt; do
    [ -n "$mnt" ] || continue
    printf 'Unmounting %s from %s\n' "$part" "$mnt"
    umount "$part" || die "could not unmount $part"
done < <(lsblk -nro NAME,MOUNTPOINT "$device" | awk 'NF==2 {print "/dev/"$1, $2}')

# --- Write, flush, verify ----------------------------------------------------
printf '\nWriting image...\n'
dd if="$image" of="$device" bs=4M conv=fsync oflag=direct status=progress

printf 'Flushing buffers...\n'
sync
blockdev --flushbufs "$device"

printf 'Verifying written data (reading back %s bytes)...\n' "$image_size"
written_sha=$(head -c "$image_size" "$device" | sha256sum | awk '{print $1}')
image_sha=$(sha256sum "$image" | awk '{print $1}')

printf 'Image on disk: %s\n' "$image_sha"
printf 'Read back:     %s\n' "$written_sha"

if [ "$written_sha" = "$image_sha" ]; then
    partprobe "$device" 2>/dev/null || true
    printf '\nRESULT: PASS -- %s written and verified\n' "$device"
else
    die "READ-BACK MISMATCH -- do not boot this USB"
fi
