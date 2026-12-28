#!/bin/sh
# Stage a disk image, the recovery bootloaders and the flasher into the
# TFTP/HTTP root served on the flashing LAN.
#
# Usage: ./stage.sh [-h] <recovery-dir> <flasher-dir> <image> [post-install]
#
#   <recovery-dir>  the recovery U-Boot the USB station loads:
#                     u-boot-spl.bin, u-boot.img
#   <flasher-dir>   the flasher kernel + initramfs netflash.scr boots:
#                     zImage, am335x-boneblack.dtb, initramfs.cpio.zst
#                   meta-hockey's "bitbake bbb-recovery" deploys both, as
#                   .../deploy/images/beaglebone-yocto/bbb-recovery/recovery
#                   and .../bbb-recovery/flasher
#   <image>         whole-disk image to write to the eMMC from sector 0,
#                   zstd-compressed: the .wic.zst Yocto deploys. Symlinks
#                   are followed. Its bmap must be next to it, with .bmap for
#                   .zst: the .wic.bmap Yocto deploys. The board writes only the
#                   blocks that the bmap says hold data.
#   [post-install]  script the board runs once the image is written and
#                   verified, for example to generate its SSH host key. Made
#                   for one image: see "Post-install scripts" in README.md.
#                   Without it, none runs.
#
# The board streams the image over HTTP and writes it as it arrives, so the
# only limit is the eMMC: the raw image must fit (about 3.5 GiB on a 4 GB BBB).
#
# Produces in BBB_TFTP_ROOT (from bbb-flasher.conf, or the environment):
#   bbb-<crc32>.img.zst        a copy of the image, named by the CRC32 of
#                              its raw contents
#   bbb-<crc32>-<crc32>.bmap   a copy of the image's bmap, named by the CRC32s
#                              of the image and of the bmap (HTTP)
#   flash-<crc32>.sh           stage/flash.sh.in filled in for this image (HTTP)
#   post-<crc32>-<crc32>.sh    a copy of the post-install script, named by the
#                              CRC32s of the image and of the script (HTTP)
#   netflash.scr               stage/netflash.cmd.in filled in, mkimage'd (TFTP)
#   netflash.cmd               the same script as text, for reference
#   recovery/u-boot-spl.bin    first stage for the USB station
#   recovery/u-boot.img
#   recovery/recovery.yaml
#   flasher/{zImage,am335x-boneblack.dtb,initramfs.cpio.zst}   (TFTP)
#
# The images and scripts of earlier runs are removed. A board that is already
# downloading its image finishes normally. One that has fetched the previous
# netflash.scr but not got that far fails with NETFLASH-FAIL: power-cycle it
# into recovery to flash the new image.
#
# The bmap check, the digests and mkimage run in the bbb-flasher-dhcp-tftp
# image (see stage/stage-inner.sh), so the host needs only docker. No root
# needed.
set -eu

RECOVERY_FILES="u-boot-spl.bin u-boot.img"
FLASHER_FILES="zImage am335x-boneblack.dtb initramfs.cpio.zst"

usage() { awk 'NR == 1 { next } !/^#/ { exit } { print }' "$0" | sed 's/^# \{0,1\}//'; }
die() { echo "$*" >&2; exit 1; }
warn() { echo "WARNING: $*" >&2; }

# magic <file> [offset]: the 4 bytes there, in hex.
magic() { od -An -tx1 -j "${2:-0}" -N 4 "$1" 2>/dev/null | tr -d ' \n'; }
is_zstd() { [ "$(magic "$1")" = 28b52ffd ]; }

# The file's name, only for display in the U-Boot and flash scripts: kept to
# characters that need no quoting in sed, hush or sh.
safe_name() { basename "$1" | tr -c 'A-Za-z0-9._+\n-' '_'; }

# require_dir <what> <dir> <file>...: the dir must hold all of the files.
require_dir() {
  what="$1 dir" dir="$2"
  shift 2
  [ -e "$dir" ] || die "$what '$dir' not found"
  [ -d "$dir" ] || die "'$dir' is not a directory: give the recovery dir first, then the flasher dir, then the image"
  for f in "$@"; do
    [ -f "$dir/$f" ] || die "$dir/$f not found: the $what must hold: $*
In Yocto, \"bitbake bbb-recovery\" (meta-hockey) deploys both to
tmp/deploy/images/beaglebone-yocto/bbb-recovery/{recovery,flasher}."
    [ -s "$dir/$f" ] || die "$dir/$f is empty"
  done
}

check_recovery() {
  # shellcheck disable=SC2086
  require_dir recovery "$REC" $RECOVERY_FILES
  # A legacy uImage or a FIT; anything else is probably the wrong file (MLO,
  # u-boot.bin, ...).
  case "$(magic "$REC/u-boot.img")" in
    27051956|d00dfeed) ;;
    *) warn "$REC/u-boot.img is neither a uImage nor a FIT image" ;;
  esac
}

check_flasher() {
  # shellcheck disable=SC2086
  require_dir flasher "$FLASHER" $FLASHER_FILES
  # An ARM zImage has 0x016f2818 at offset 0x24, little-endian.
  [ "$(magic "$FLASHER/zImage" 36)" = 18286f01 ] ||
    warn "$FLASHER/zImage is not an ARM zImage"
  is_zstd "$FLASHER/initramfs.cpio.zst" ||
    warn "$FLASHER/initramfs.cpio.zst is not zstd-compressed"
}

check_image() {
  [ -e "$IMG" ] || die "image '$IMG' not found"
  [ -f "$IMG" ] || die "image '$IMG' is not a regular file"
  is_zstd "$IMG" ||
    die "image '$IMG' is not zstd-compressed: give the .wic.zst Yocto deploys
(or compress a raw image first: zstd <image>)"
  [ -f "$BMAP" ] || die "bmap '$BMAP' not found: the image's bmap must be next to it.
Yocto deploys it as .wic.bmap if IMAGE_FSTYPES has wic.bmap. For a raw image,
make it before compressing: bmaptool create -o <image>.bmap <image>"
}

check_post_install() {
  [ -n "$POST" ] || return 0
  [ ! -d "$POST" ] || die "'$POST' is a directory: the fourth argument is the post-install script
(to stage into another TFTP root, set BBB_TFTP_ROOT=<dir> in the environment)"
  [ -f "$POST" ] || die "post-install script '$POST' not found"
  [ -s "$POST" ] || die "post-install script '$POST' is empty"
}

# Cheap when nothing changed; picks up Dockerfile changes.
build_toolbox() {
  export BBB_TFTP_ROOT="$TFTP" SNAGBOOT_VERSION BBB_HOST_IP BBB_HTTP_PORT
  # The classic builder ignores -q, so the output is shown only on failure.
  if ! out="$(cd "$BBB_DIR/containers" && docker compose build -q dhcp-tftp 2>&1)"; then
    echo "$out" >&2
    die "Building the bbb-flasher-dhcp-tftp image failed"
  fi
}

# Runs stage/stage-inner.sh, with every input at the path it expects.
run_inner() {
  # Each file is mounted by itself, so that one that is a symlink works
  # wherever it points.
  set --
  for f in $RECOVERY_FILES; do
    set -- "$@" -v "$(readlink -f "$REC/$f"):/recovery/$f:ro"
  done
  for f in $FLASHER_FILES; do
    set -- "$@" -v "$(readlink -f "$FLASHER/$f"):/flasher/$f:ro"
  done
  if [ -n "$POST" ]; then
    set -- "$@" -v "$(readlink -f "$POST"):/post-install:ro" \
      -e BBB_POST_NAME="$(safe_name "$POST")"
  fi
  docker run --rm --user "$(id -u):$(id -g)" \
    -e BBB_IMAGE_NAME="$(safe_name "$IMG")" -e BBB_HTTP_PORT="$BBB_HTTP_PORT" \
    -v "$BBB_DIR/stage:/work:ro" -v "$IMG:/image:ro" -v "$BMAP:/image.bmap:ro" \
    -v "$TFTP:/tftp" "$@" \
    --entrypoint /bin/sh bbb-flasher-dhcp-tftp /work/stage-inner.sh
}

case "${1:-}" in -h|--help) usage; exit 0 ;; esac
[ $# -ge 3 ] && [ $# -le 4 ] || { usage >&2; exit 1; }

BBB_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=bbb-flasher.conf
. "$BBB_DIR/bbb-flasher.conf"

REC="$1" FLASHER="$2" POST="${4:-}"
# Yocto's <image>.wic.zst is a symlink; the bmap is found next to its target.
IMG="$(readlink -f "$3")" || die "image '$3' not found"
BMAP="${IMG%.zst}.bmap"

check_recovery
check_flasher
check_image
check_post_install
case "$BBB_HTTP_PORT" in ''|*[!0-9]*) die "BBB_HTTP_PORT must be a number, got '$BBB_HTTP_PORT'" ;; esac

mkdir -p "$BBB_TFTP_ROOT"
TFTP="$(cd "$BBB_TFTP_ROOT" && pwd)"
build_toolbox
# Also keeps two runs from staging at the same time.
[ ! -e "$TFTP/.stage" ] || die "$TFTP/.stage exists: another stage.sh is running, or one was killed.
If none is running, remove it: rm -r '$TFTP/.stage'"
run_inner
echo "Staged in $TFTP"
