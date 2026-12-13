#!/bin/bash
# build-multi-iso.sh - gLiTcH iPXE Multi: ONE iPXE binary with every
# netboot.xyz standalone menu embedded, plus a browse menu (boot.ipxe).
#
# usage: ./build-multi-iso.sh [outdir]          (default outdir: ./out)
#   env IPXE_SRC=/tmp/ipxe   iPXE git checkout (cloned if missing)
#   env SERIAL=1             also mirror the console to serial (ttyS0/COM1)
#   env NOGFX=1              text console only, ipxe.png not embedded
#   env RES=1024x768         framebuffer + background resolution
#   env GLITCH=0             public build: drop the glitchlinux.wtf/ipxe entries
#                            (boot.ipxe #GLITCH-BEGIN..#GLITCH-END blocks)
#   env NAME=Multi-ipxe      output basename (<NAME>.iso/.krn/.efi)
#   env EFI_IMG=path|none    UEFI boot image template (default ./efi.img, rEFInd);
#                            none = plain FAT with iPXE as BOOTX64.EFI
#   env EFI_REPACK=1         force repacking the template (test)
#
# output: <NAME>.iso (hybrid BIOS+UEFI, isolinux + size-optimized efi.img)
#         <NAME>.krn (BIOS, bzImage - linux16 / syslinux KERNEL)
#         <NAME>.efi (x86_64 UEFI)
#         SHA256SUMS
set -euo pipefail

HERE=$(dirname "$(readlink -f "$0")")
REPO=$(dirname "$HERE")
STANDALONE=$REPO/standalone
OUT=$(readlink -m "${1:-$HERE/out}")
IPXE_SRC=${IPXE_SRC:-/tmp/ipxe}
RES=${RES:-1024x768}
NAME=${NAME:-Multi-ipxe}
GLITCH=${GLITCH:-1}

trap 'echo "FAILED: build-multi-iso.sh line $LINENO (exit $?)" >&2' ERR
DEPS_HINT="sudo apt-get update && sudo apt-get install -y git make gcc xorriso mtools dosfstools imagemagick isolinux syslinux-common liblzma-dev"
missing=""
for t in git make gcc xorriso mkfs.fat mmd mcopy mdel mdeltree mtype minfo convert sha256sum; do
    command -v "$t" >/dev/null || missing="$missing $t"
done
echo '#include <lzma.h>' | gcc -E - >/dev/null 2>&1 || missing="$missing lzma.h(liblzma-dev)"
[ -z "$missing" ] || { echo "missing build dependencies:$missing" >&2; echo "install: $DEPS_HINT" >&2; exit 1; }
ISOLINUX_BIN=/usr/lib/ISOLINUX/isolinux.bin
LDLINUX=/usr/lib/syslinux/modules/bios/ldlinux.c32
[ -f "$ISOLINUX_BIN" ] && [ -f "$LDLINUX" ] || { echo "install isolinux + syslinux-common" >&2; exit 1; }

WORK=$(mktemp -d /tmp/multi-ipxe.XXXXXX)
trap 'rm -rf "$WORK"' EXIT
EMB=$WORK/embed
mkdir -p "$EMB" "$OUT"

########## 1. menu script - FIRST embedded image (auto-executed) ##########
cp "$HERE/boot.ipxe" "$EMB/boot.ipxe"
sed -i "s/--x [0-9]* --y [0-9]*/--x ${RES%x*} --y ${RES#*x}/" "$EMB/boot.ipxe"
[ "${NOGFX:-0}" = 1 ] && sed -i '1a set mb_nogfx 1' "$EMB/boot.ipxe"
[ "$GLITCH" = 0 ] && sed -i '/^#GLITCH-BEGIN/,/^#GLITCH-END/d' "$EMB/boot.ipxe"
LIST=$EMB/boot.ipxe

########## 2. background picture ##########
if [ "${NOGFX:-0}" != 1 ]; then
    convert "$HERE/ipxe.png" -resize "${RES}^" -gravity center -extent "$RES" \
        -strip -depth 8 -define png:color-type=2 -interlace none "$EMB/ipxe.png"
    LIST=$LIST,$EMB/ipxe.png
fi

########## 3. standalone menus, patched for the multi build ##########
# - set mb_started (lets boot.ipxe tell "menu aborted" from "not in memory")
# - drop the per-script theme (boot.ipxe sets Carbon with transparent bg)
# - ntp only once per boot
# - exit menu: "<< Back to main menu" is default, Esc also goes back
n=0
for f in "$STANDALONE"/*.ipxe; do
    b=$(basename "$f")
    sed -e '1a set mb_started 1' \
        -e '/^colour --basic /d' -e '/^cpair /d' \
        -e 's/^ntp 0\.pool\.ntp\.org ||$/isset ${mb_ntp} || ntp 0.pool.ntp.org \&\& set mb_ntp 1 ||/' \
        -e 's/^item nbx_quit .*$/item nbx_quit ${space} << Back to main menu/' \
        -e 's/^choose --default nbx_restart nbx_choice || goto nbx_start$/choose --default nbx_quit nbx_choice || goto nbx_quit/' \
        -e 's/^exit 1$/exit 0/' "$f" > "$EMB/$b"
    if [ "$(grep -c '^exit 0$' "$EMB/$b")" != 1 ] || \
       [ "$(grep -c '^choose --default nbx_quit nbx_choice || goto nbx_quit$' "$EMB/$b")" != 1 ]; then
        echo "ERROR: $b - unexpected exit-menu layout, patch failed" >&2; exit 1
    fi
    LIST=$LIST,$EMB/$b
    n=$((n + 1))
done

# every OS item in boot.ipxe must have an embedded script (and vice versa)
missing=0
for id in $(grep -oE 'item [A-Za-z0-9_-]+ \$\{space\}' "$HERE/boot.ipxe" | awk '{print $2}' | grep -v '^mb_') windows; do
    [ -f "$EMB/$id.ipxe" ] || { echo "ERROR: boot.ipxe lists '$id' but $STANDALONE/$id.ipxe is missing" >&2; missing=1; }
done
[ $missing = 0 ] || exit 1
for f in "$EMB"/*.ipxe; do
    id=$(basename "$f" .ipxe)
    [ "$id" = boot ] && continue
    grep -qE "(item $id \\\$\{space\}|set mb_os $id\$)" "$HERE/boot.ipxe" || echo "note: $id.ipxe embedded but not in any menu"
done

########## 4. iPXE config + build ##########
[ -d "$IPXE_SRC/src" ] || git clone --depth 1 https://github.com/ipxe/ipxe.git "$IPXE_SRC"

# Hide embedded images from kernel initrds (bzImage cpio + EFI initrd.magic).
# Without this every embedded menu + ipxe.png is packed into the initramfs of
# kernels booted without imgfree (e.g. the gLiTcH Linux live entries -> panic).
# Hidden images are still found by name (imgexec / console --picture).
EMBC=$IPXE_SRC/src/image/embedded.c
grep -q "IMAGE_STATIC_NAME | IMAGE_HIDDEN" "$EMBC" || \
    sed -i "s/\.flags = ( IMAGE_STATIC | IMAGE_STATIC_NAME ),/.flags = ( IMAGE_STATIC | IMAGE_STATIC_NAME | IMAGE_HIDDEN ),/" "$EMBC"
grep -q "IMAGE_STATIC_NAME | IMAGE_HIDDEN" "$EMBC" || { echo "ERROR: could not patch $EMBC" >&2; exit 1; }
cp "$STANDALONE/ipxe-config/general.h" "$IPXE_SRC/src/config/local/general.h"
printf '\n#define IMAGE_PNG\t\t/* console --picture ipxe.png */\n' >> "$IPXE_SRC/src/config/local/general.h"
: > "$IPXE_SRC/src/config/local/console.h"
[ "${NOGFX:-0}" != 1 ] && echo '#define CONSOLE_FRAMEBUFFER' >> "$IPXE_SRC/src/config/local/console.h"
[ "${SERIAL:-0}" = 1 ] && echo '#define CONSOLE_SERIAL' >> "$IPXE_SRC/src/config/local/console.h"

echo "[$NAME] GLITCH=$GLITCH - embedding $n menus + boot.ipxe$([ "${NOGFX:-0}" != 1 ] && echo " + ipxe.png ($RES)")"
make -C "$IPXE_SRC/src" -j"$(nproc)" bin/ipxe.lkrn bin-x86_64-efi/ipxe.efi EMBED="$LIST"

cp "$IPXE_SRC/src/bin/ipxe.lkrn" "$OUT/$NAME.krn"
cp "$IPXE_SRC/src/bin-x86_64-efi/ipxe.efi" "$OUT/$NAME.efi"

########## 5. hybrid ISO (same layout as iso/<Distro>-ipxe.iso) ##########
ISO=$WORK/iso
mkdir -p "$ISO/boot" "$ISO/isolinux"
cp "$HERE/boot.ipxe" "$ISO/autoexec.ipxe"
cp "$OUT/$NAME.krn" "$ISO/boot/ipxe.krn"
cp "$ISOLINUX_BIN" "$LDLINUX" "$ISO/isolinux/"
printf 'DEFAULT ipxe\nTIMEOUT 10\nPROMPT 0\n\nLABEL ipxe\n  KERNEL /boot/ipxe.krn\n' > "$ISO/isolinux/isolinux.cfg"

# efi.img: rEFInd template (multi-iso/efi.img, better gfx/VM compatibility than
# booting iPXE directly). The iPXE EFI goes in as /EFI/BOOT/iPXE-MultiBoot.efi
# (refind.conf menuentry "iPXE-MultiBoot"). If the template is too full for the
# new binary it is repacked into a bigger FAT12 image with the same contents.
# EFI_IMG=none -> plain size-optimized efi.img with iPXE as BOOTX64.EFI.
EFI_TPL=${EFI_IMG:-$HERE/efi.img}
EFI_DST=::/EFI/BOOT/iPXE-MultiBoot.efi
if [ "$EFI_TPL" != none ] && [ -f "$EFI_TPL" ]; then
    cp "$EFI_TPL" "$ISO/efi.img"
    for t in $(mdir -b -i "$ISO/efi.img" ::/ 2>/dev/null | grep -i '/\.Trash-' || true); do
        mdeltree -i "$ISO/efi.img" "$t"                    # desktop trash folders
    done
    mdel -i "$ISO/efi.img" "$EFI_DST" 2>/dev/null || true
    if [ "${EFI_REPACK:-0}" = 1 ] || ! mcopy -i "$ISO/efi.img" "$OUT/$NAME.efi" "$EFI_DST" 2>/dev/null; then
        echo "efi.img template full - repacking into a bigger image"
        T=$WORK/efitpl
        rm -rf "$T"; mkdir -p "$T"
        mcopy -s -n -i "$ISO/efi.img" '::*' "$T/"
        mkdir -p "$T/EFI/BOOT"
        cp "$OUT/$NAME.efi" "$T/EFI/BOOT/iPXE-MultiBoot.efi"
        label=$(minfo -i "$EFI_TPL" :: 2>/dev/null | sed -n 's/^ *label=\(.*\)$/\1/p' | xargs)
        kb=$(( $(du -sk "$T" | cut -f1) + 256 ))
        rm -f "$ISO/efi.img"
        mkfs.fat -C -n "${label:-IPXE}" "$ISO/efi.img" "$kb" >/dev/null
        mcopy -s -i "$ISO/efi.img" "$T"/* ::/
    fi
    mdir -i "$ISO/efi.img" "$EFI_DST" >/dev/null || { echo "ERROR: $EFI_DST missing in efi.img" >&2; exit 1; }
    mtype -i "$ISO/efi.img" ::/EFI/BOOT/refind.conf | tr '\r' '\n' | grep -q 'iPXE-MultiBoot.efi' \
        || echo "WARNING: refind.conf has no entry for iPXE-MultiBoot.efi"
    echo "efi.img: rEFInd template + iPXE-MultiBoot.efi ($(du -h "$ISO/efi.img" | cut -f1))"
else
    # size-optimized efi.img: BOOTX64.EFI + ~160 KiB FAT overhead/headroom
    kb=$(( ( $(stat -c%s "$OUT/$NAME.efi") + 1023 ) / 1024 + 160 ))
    mkfs.fat -C -n EFI "$ISO/efi.img" "$kb" >/dev/null
    mmd -i "$ISO/efi.img" ::/EFI ::/EFI/BOOT
    mcopy -i "$ISO/efi.img" "$OUT/$NAME.efi" ::/EFI/BOOT/BOOTX64.EFI
fi

xorriso -as mkisofs -quiet -V MULTI_IPXE -J -R \
    -isohybrid-mbr /usr/lib/ISOLINUX/isohdpfx.bin \
    -c isolinux/boot.cat -b isolinux/isolinux.bin \
    -no-emul-boot -boot-load-size 4 -boot-info-table \
    -eltorito-alt-boot -e efi.img -no-emul-boot -isohybrid-gpt-basdat \
    -o "$OUT/$NAME.iso" "$ISO"

(cd "$OUT" && sha256sum "$NAME.iso" "$NAME.krn" "$NAME.efi" > SHA256SUMS)
[ "$(id -u)" = 0 ] && chown --reference="$REPO" "$OUT/$NAME".{iso,krn,efi} "$OUT/SHA256SUMS" 2>/dev/null || true

echo
ls -lh "$OUT/$NAME".{iso,krn,efi}
echo "done: $OUT/$NAME.iso"
