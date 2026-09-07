#!/bin/bash
# Rewrite ONLY /EFI/BOOT/BOOTAA64.EFI on an already-flashed CyberMyth USB.
#
# Lets a GRUB change be tested in one reboot instead of a full image rebuild.
# Nothing else on the stick is touched: not the kernel, not the initramfs, not
# the root filesystem.
#
# Usage:  sudo work/test-grub-loader.sh /dev/sdX  gfx|console|hybrid
#
#   gfx      graphical menu: gfxterm + background + colours   (suspected cause
#            of the black screen after GRUB)
#   console  menu on the firmware console: colours, no background
#            -- same video path as the proven CyberMyth 1.0 loader
#   hybrid   graphical menu, but "terminal_output console" immediately before
#            loading the kernel, to hand the panel back before the kernel starts
set -euo pipefail

DISK=${1:?usage: test-grub-loader.sh /dev/sdX gfx|console|hybrid}
MODE=${2:?usage: test-grub-loader.sh /dev/sdX gfx|console|hybrid}
HERE=$(cd -- "$(dirname -- "$0")" && pwd)
GRUBMODS=$HERE/grub-arm64/extracted/usr/lib/grub/arm64-efi
BRAND=$HERE/branding
GRUBFONT=/usr/share/grub/unicode.pf2

case "$DISK" in /dev/*) ;; *) echo "refusing: $DISK is not a /dev node" >&2; exit 1;; esac
[ -b "${DISK}1" ] && [ -b "${DISK}2" ] || { echo "expected ${DISK}1 (ESP) and ${DISK}2 (root)" >&2; exit 1; }
[ -d "$GRUBMODS" ] || { echo "missing $GRUBMODS" >&2; exit 1; }

LBL=$(blkid -s LABEL -o value "${DISK}1" 2>/dev/null || true)
[ "$LBL" = CMESP ] || { echo "refusing: ${DISK}1 label is '$LBL', expected CMESP" >&2; exit 1; }

ROOT_UUID=$(blkid -s UUID -o value "${DISK}2")
[ -n "$ROOT_UUID" ] || { echo "could not read root UUID from ${DISK}2" >&2; exit 1; }
echo "  disk:      $DISK"
echo "  root UUID: $ROOT_UUID"
echo "  mode:      $MODE"

MP=$(mktemp -d); trap 'umount "$MP" 2>/dev/null || true; rmdir "$MP"' EXIT
mount "${DISK}1" "$MP"
[ -f "$MP/EFI/BOOT/BOOTAA64.EFI" ] || { echo "no existing loader at /EFI/BOOT/BOOTAA64.EFI" >&2; exit 1; }
cp -a "$MP/EFI/BOOT/BOOTAA64.EFI" "$MP/EFI/BOOT/BOOTAA64.EFI.bak"
echo "  previous loader backed up to /EFI/BOOT/BOOTAA64.EFI.bak"

CFG=$(mktemp); EMBED=()
MODULES='part_gpt fat search search_fs_file search_fs_uuid linux chain efifwsetup normal echo test configfile'

{
printf 'insmod part_gpt\ninsmod fat\ninsmod search\ninsmod search_fs_file\ninsmod chain\ninsmod efifwsetup\n'
if [ "$MODE" != console ]; then
    printf 'insmod all_video\ninsmod gfxterm\ninsmod png\n'
    printf 'set gfxmode=auto\nterminal_output gfxterm\n'
    printf 'loadfont $prefix/fonts/unicode.pf2\nbackground_image $prefix/cybermyth-bg.png\n'
fi
printf 'set color_normal=cyan/black\nset color_highlight=black/cyan\n\nset default=0\nset timeout=10\n\n'
printf 'menuentry "CyberMyth OS (Live) [%s]" --class cybermyth {\n' "$MODE"
[ "$MODE" = hybrid ] && printf '    terminal_output console\n'
cat <<CFG
    search --no-floppy --file --set=root /sp12/SP12BOOT
    linux /sp12/vmlinuz root=UUID=$ROOT_UUID ro clk_ignore_unused pd_ignore_unused cma=128M efi=noruntime quiet splash console=tty0 stubble.dtb_override=true
    initrd /sp12/initrd.img
    devicetree /sp12/dtb
}

if search --no-floppy --file --set=cm_win /EFI/Microsoft/Boot/bootmgfw.efi; then
    menuentry "Windows Boot Manager" --class windows {
        insmod chain
        search --no-floppy --file --set=root /EFI/Microsoft/Boot/bootmgfw.efi
        chainloader /EFI/Microsoft/Boot/bootmgfw.efi
    }
fi

if [ "\$grub_platform" = "efi" ]; then
    fwsetup --is-supported
    if [ "\$?" = 0 ]; then
        menuentry "UEFI Firmware Settings" --class uefi { fwsetup }
    fi
fi
CFG
} > "$CFG"

if [ "$MODE" != console ]; then
    MODULES="all_video gfxterm png $MODULES"
    EMBED+=("boot/grub/fonts/unicode.pf2=$GRUBFONT" "boot/grub/cybermyth-bg.png=$BRAND/grub-bg.png")
fi

grub-mkstandalone --format=arm64-efi --directory="$GRUBMODS" \
    --modules="$MODULES" --output="$MP/EFI/BOOT/BOOTAA64.EFI" \
    "boot/grub/grub.cfg=$CFG" "${EMBED[@]}"
rm -f "$CFG"
grub-file --is-arm64-efi "$MP/EFI/BOOT/BOOTAA64.EFI" || { echo "generated loader is not valid arm64 EFI" >&2; exit 1; }
sync
printf '  wrote %s bytes\n' "$(stat -c %s "$MP/EFI/BOOT/BOOTAA64.EFI")"
echo "  done -- reboot the tablet from this stick"
