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
#                   are followed.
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
#   flash-<crc32>.sh           flash.sh.in filled in for this image, with
#                              the post-install script inside (HTTP)
#   netflash.scr               netflash.cmd.in filled in, mkimage'd (TFTP)
#   netflash.cmd               the same script as text, for reference
#   recovery/u-boot-spl.bin    first stage for the USB station
#   recovery/u-boot.img
#   recovery/recovery.yaml
#   flasher/{zImage,am335x-boneblack.dtb,initramfs.cpio.zst}   (TFTP)
#
# Safe to run while boards are flashing: the image and flash script the
# previous netflash.scr names are kept, so a board that already fetched that
# script still finds them. Older ones are removed.
#
# The digests and mkimage run inside the bbb-flasher-server
# image, so the host needs only docker. No root needed.
set -eu

usage() { awk 'NR == 1 { next } !/^#/ { exit } { print }' "$0" | sed 's/^# \{0,1\}//'; }
die() { echo "$*" >&2; exit 1; }

case "${1:-}" in -h|--help) usage; exit 0 ;; esac

BBB_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=bbb-flasher.conf
. "$BBB_DIR/bbb-flasher.conf"

FLASHER_FILES="zImage am335x-boneblack.dtb initramfs.cpio.zst"
YOCTO_HINT="In Yocto, \"bitbake bbb-recovery\" (meta-hockey) deploys both to
tmp/deploy/images/beaglebone-yocto/bbb-recovery/{recovery,flasher}."

[ $# -ge 3 ] && [ $# -le 4 ] || { usage >&2; exit 1; }
# The host side below re-runs this in the container with the same arguments,
# and BBB_TFTP_ROOT set to where the TFTP root is mounted there.
REC="$1" FLASHER="$2" IMG="$3" POST="${4:-}" TFTP="$BBB_TFTP_ROOT"

# --- host side: re-run this script inside the toolbox container ----------
if [ -z "${BBB_STAGE_INNER:-}" ]; then
  [ -e "$REC" ] || die "recovery dir '$REC' not found"
  [ -d "$REC" ] || die "'$REC' is not a directory: give the recovery dir first, then the flasher dir, then the image"
  for f in u-boot-spl.bin u-boot.img; do
    [ -f "$REC/$f" ] || die "$REC/$f not found: the recovery dir must hold u-boot-spl.bin and u-boot.img.
$YOCTO_HINT"
  done
  [ -e "$FLASHER" ] || die "flasher dir '$FLASHER' not found"
  [ -d "$FLASHER" ] || die "'$FLASHER' is not a directory: give the recovery dir first, then the flasher dir, then the image"
  for f in $FLASHER_FILES; do
    [ -f "$FLASHER/$f" ] || die "$FLASHER/$f not found: the flasher dir must hold
zImage, am335x-boneblack.dtb and initramfs.cpio.zst.
$YOCTO_HINT"
  done
  [ -e "$IMG" ] || die "image '$IMG' not found"
  [ -f "$IMG" ] || die "image '$IMG' is not a regular file"
  [ "$(od -An -tx1 -N4 "$IMG" | tr -d ' \n')" = 28b52ffd ] ||
    die "image '$IMG' is not zstd-compressed: give the .wic.zst Yocto deploys
(or compress a raw image first: zstd <image>)"
  if [ -n "$POST" ]; then
    [ ! -d "$POST" ] || die "'$POST' is a directory: the fourth argument is the post-install script
(to stage into another TFTP root, set BBB_TFTP_ROOT=<dir> in the environment)"
    [ -f "$POST" ] || die "post-install script '$POST' not found"
    [ -s "$POST" ] || die "post-install script '$POST' is empty"
  fi
  case "$BBB_HTTP_PORT" in ''|*[!0-9]*) die "BBB_HTTP_PORT must be a number, got '$BBB_HTTP_PORT'" ;; esac
  REC="$(cd "$REC" && pwd)"
  FLASHER="$(cd "$FLASHER" && pwd)"
  IMG="$(readlink -f "$IMG")"
  # Only for display, in the U-Boot and flash scripts: keep it to
  # characters that need no quoting in sed, hush or sh.
  NAME="$(basename "$IMG" | tr -c 'A-Za-z0-9._+\n-' '_')"
  POST_NAME=""
  if [ -n "$POST" ]; then
    POST_NAME="$(basename "$POST" | tr -c 'A-Za-z0-9._+\n-' '_')"
    POST="$(readlink -f "$POST")"
  fi
  mkdir -p "$TFTP"
  TFTP="$(cd "$TFTP" && pwd)"
  # Cheap when nothing changed; picks up Dockerfile changes.
  # The classic builder ignores -q, so the output is shown only on failure.
  if ! out="$(cd "$BBB_DIR" && BBB_TFTP_ROOT="$TFTP" SNAGBOOT_VERSION="$SNAGBOOT_VERSION" \
    BBB_HOST_IP="$BBB_HOST_IP" BBB_HTTP_PORT="$BBB_HTTP_PORT" \
    docker compose build -q server 2>&1)"; then
    echo "$out" >&2
    die "Building the bbb-flasher-server image failed"
  fi
  docker run --rm --user "$(id -u):$(id -g)" \
    -e BBB_STAGE_INNER=1 -e BBB_IMAGE_NAME="$NAME" -e BBB_POST_NAME="$POST_NAME" \
    -e BBB_HTTP_PORT="$BBB_HTTP_PORT" -e BBB_TFTP_ROOT=/tftp \
    -v "$BBB_DIR:/work:ro" -v "$REC:/recovery:ro" -v "$FLASHER:/flasher:ro" \
    -v "$IMG:/image:ro" -v "$TFTP:/tftp" ${POST:+-v "$POST:/post-install:ro"} \
    --entrypoint /bin/sh bbb-flasher-server /work/stage.sh /recovery /flasher /image \
    ${POST:+/post-install}
  echo "Staged in $TFTP"
  exit 0
fi

# --- container side ---------------------------------------------------------
NAME="${BBB_IMAGE_NAME:-image}"
POST_NAME="${BBB_POST_NAME:-}"
for f in u-boot-spl.bin u-boot.img; do
  [ -s "$REC/$f" ] || die "$REC/$f is missing or empty"
done
for f in $FLASHER_FILES; do
  [ -s "$FLASHER/$f" ] || die "$FLASHER/$f is missing or empty"
done
# u-boot.img is a legacy uImage or a FIT; anything else is probably the
# wrong file (MLO, u-boot.bin, ...).
case "$(od -An -tx1 -N4 "$REC/u-boot.img" | tr -d ' \n')" in
  27051956|d00dfeed) ;;
  *) echo "WARNING: $REC/u-boot.img is neither a uImage nor a FIT image" >&2 ;;
esac
# An ARM zImage has 0x016f2818 at offset 0x24; the initramfs must be zstd.
[ "$(od -An -tx4 -j36 -N4 "$FLASHER/zImage" | tr -d ' \n')" = 016f2818 ] ||
  echo "WARNING: $FLASHER/zImage is not an ARM zImage" >&2
[ "$(od -An -tx1 -N4 "$FLASHER/initramfs.cpio.zst" | tr -d ' \n')" = 28b52ffd ] ||
  echo "WARNING: $FLASHER/initramfs.cpio.zst is not zstd-compressed" >&2

# The lines in flash.sh.in that the post-install script goes between.
POST_MARK='#__BBBFLASH_POST_INSTALL__'
POST_END='__BBBFLASH_POST_INSTALL_END__'
if [ -n "$POST" ]; then
  sh -n "$POST" || die "post-install script $POST_NAME has a syntax error"
  ! grep -qxF "$POST_END" "$POST" ||
    die "post-install script $POST_NAME contains the line $POST_END, which would end it early"
fi

mkdir -p "$TFTP/recovery" "$TFTP/flasher"
tmp="$TFTP/.stage.$$"
mkdir "$tmp"
trap 'rm -rf "$tmp"' EXIT

echo "Image:  $NAME"
# One pass over the raw image: its size, the CRC32 that names the staged
# files, the MD5 the board checks after writing, and whether the first
# sector has an MBR boot signature. Decompressing it also proves the board's
# zstd (the same CLI, the same default memory limit) can read it.
set -o pipefail
OUT="$(zstd -dcq -- "$IMG" | python3 -Ic '
import hashlib, sys, zlib
size = crc = 0
md5 = hashlib.md5()
mbr = b""
while buf := sys.stdin.buffer.read(1 << 20):
    if size < 512:
        mbr = (mbr + buf)[:512]
    size += len(buf)
    crc = zlib.crc32(buf, crc)
    md5.update(buf)
print(size, "%08x" % crc, md5.hexdigest(), int(mbr[510:512] == b"\x55\xaa"))
')" || die "Could not decompress $NAME: truncated or corrupt?"
set +o pipefail
set -- $OUT
SIZE=$1 CRC=$2 MD5=$3 MBR=$4
ZSIZE="$(stat -c %s "$IMG")"
FILE="bbb-$CRC.img.zst"
SCRIPT="flash-$CRC.sh"

# A whole-disk image is bigger than its boot area (the first MiB).
[ "$SIZE" -gt 1048576 ] || die "raw image is only $SIZE bytes: not a whole-disk image"
[ "$MBR" = 1 ] ||
  echo "WARNING: no MBR boot signature in the first sector; is this a whole-disk image?" >&2

if [ "$SIZE" -gt $((3584 * 1024 * 1024)) ]; then
  echo "WARNING: raw image is $((SIZE / 1024 / 1024)) MiB, more than a 4 GB BBB eMMC holds" >&2
  echo "         (about 3.5 GiB). The flasher refuses it on boards where it doesn't fit." >&2
fi

STAMP="$(date -u -r "$IMG" '+%Y-%m-%dT%H:%M:%SZ')"
render() {
  sed -e "s/@CRC@/$CRC/g" \
      -e "s/@MD5@/$MD5/g" \
      -e "s/@FILE@/$FILE/g" \
      -e "s/@SIZE@/$SIZE/g" \
      -e "s/@SIZE_H@/$((SIZE / 1024 / 1024)) MiB/g" \
      -e "s/@ZST_H@/$((ZSIZE / 1024 / 1024)) MiB/g" \
      -e "s/@HTTP_PORT@/$BBB_HTTP_PORT/g" \
      -e "s/@IMAGE@/$NAME/g" \
      -e "s/@STAMP@/$STAMP/g" \
      -e "s/@POST@/$POST_NAME/g" \
      "$1" > "$2"
  if grep -q '@[A-Z_]*@' "$2"; then
    echo "unfilled placeholder in $(basename "$1"):" >&2
    grep -n '@[A-Z_]*@' "$2" >&2
    exit 1
  fi
}
render "$BBB_DIR/netflash.cmd.in" "$tmp/netflash.cmd"
render "$BBB_DIR/flash.sh.in" "$tmp/$SCRIPT"
if [ -n "$POST" ]; then
  # After render, so that it leaves any @...@ in the post-install script alone.
  grep -qxF "$POST_MARK" "$tmp/$SCRIPT" || die "flash.sh.in has no $POST_MARK line"
  sed -e "/^$POST_MARK\$/{" -e "r $POST" -e d -e '}' "$tmp/$SCRIPT" > "$tmp/$SCRIPT.post"
  mv "$tmp/$SCRIPT.post" "$tmp/$SCRIPT"
fi
sh -n "$tmp/$SCRIPT" || die "rendered $SCRIPT has a syntax error"
mkimage -A arm -O linux -T script -C none -n "netflash $STAMP" \
  -d "$tmp/netflash.cmd" "$tmp/netflash.scr" >/dev/null

# The CRC the live netflash.scr names (empty if none): a board may have
# fetched that script already and still need its flash script and image.
PREV=""
PREV_OLD_FLASHER=""
if [ -f "$TFTP/netflash.scr" ]; then
  PREV="$(grep -oE '(flash|bbb)-[0-9a-f]{8}' "$TFTP/netflash.scr" | head -n 1 | sed 's/.*-//')" || true
  # Before the flasher moved to flasher/, netflash.scr booted it from
  # recovery/flasher/.
  if grep -q 'recovery/flasher/' "$TFTP/netflash.scr"; then
    PREV_OLD_FLASHER=1
  fi
fi

# Everything is staged in $tmp (same filesystem) and renamed into place, so
# dnsmasq, the HTTP server and the USB station never serve a half-copied file.
mkdir "$tmp/recovery" "$tmp/flasher"
cp "$IMG" "$tmp/image.zst"
cp "$REC/u-boot-spl.bin" "$REC/u-boot.img" "$BBB_DIR/recovery.yaml" "$tmp/recovery/"
for f in $FLASHER_FILES; do cp "$FLASHER/$f" "$tmp/flasher/"; done
chmod 0644 "$tmp/image.zst" "$tmp/$SCRIPT" "$tmp/netflash.scr" "$tmp/netflash.cmd" \
  "$tmp"/recovery/* "$tmp"/flasher/*
for f in u-boot-spl.bin u-boot.img recovery.yaml; do
  mv -f "$tmp/recovery/$f" "$TFTP/recovery/$f"
done
for f in $FLASHER_FILES; do
  mv -f "$tmp/flasher/$f" "$TFTP/flasher/$f"
done
# Image, then flash script, then netflash.scr: nothing may name a file that
# isn't there yet.
mv -f "$tmp/image.zst" "$TFTP/$FILE"
mv -f "$tmp/$SCRIPT" "$TFTP/$SCRIPT"
mv -f "$tmp/netflash.scr" "$TFTP/netflash.scr"
mv -f "$tmp/netflash.cmd" "$TFTP/netflash.cmd"

# Keep this image's files and those the previous script named; drop the
# rest, including gzip images from the old U-Boot gzwrite flasher.
for f in "$TFTP"/bbb-*.img.zst "$TFTP"/flash-*.sh "$TFTP"/bbb-*.img.gz "$TFTP"/bbb*.wic.gz; do
  [ -e "$f" ] || continue
  n="$(basename "$f")"
  case "$n" in *"$CRC"*) continue ;; esac
  if [ -n "$PREV" ]; then
    case "$n" in *"$PREV"*) continue ;; esac
  fi
  rm -f "$f"
  echo "Removed old $n"
done
# The flasher used to live in recovery/flasher/, inside the directory the
# USB station mounts. Remove it, unless the previous netflash.scr still
# boots it from there; then the next stage.sh does.
if [ -d "$TFTP/recovery/flasher" ]; then
  if [ -n "$PREV_OLD_FLASHER" ]; then
    echo "Kept:   recovery/flasher/ (named by the previous netflash.scr; the next stage.sh removes it)"
  else
    rm -rf "$TFTP/recovery/flasher"
    echo "Removed old recovery/flasher/ (the flasher is in flasher/ now)"
  fi
fi

echo "Post-install: ${POST_NAME:-none}"
echo "Zstd:   $((ZSIZE / 1024 / 1024)) MiB"
echo "Built:  $STAMP"
echo "Raw:    $SIZE bytes"
echo "CRC32:  $CRC"
echo "MD5:    $MD5 (checked by the board after writing)"
[ -n "$PREV" ] && [ "$PREV" != "$CRC" ] && echo "Kept:   files for $PREV (named by the previous netflash.scr)"
cd "$TFTP" && ls -l "$FILE" "$SCRIPT" netflash.scr recovery/*.* flasher/* | sed 's/^/  /'
dumpimage -l "$TFTP/netflash.scr" | sed 's/^/  /'
