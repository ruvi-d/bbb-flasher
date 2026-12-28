#!/bin/sh
# The half of stage.sh that runs in the bbb-flasher-dhcp-tftp image, which has
# zstd, python3 and mkimage. Not for running by hand: stage.sh checks the
# inputs, and mounts them read-only at
#   /recovery/, /flasher/    the files to stage from those directories, no others
#   /image, /image.bmap      the zstd-compressed image and its bmap
#   /post-install            the post-install script, if there is one
#   /work                    this directory, stage/
# and the TFTP root, which this fills, at /tftp. See stage.sh for what it
# produces there. From the environment: BBB_IMAGE_NAME, BBB_POST_NAME (names to
# display, safe to use unquoted) and BBB_HTTP_PORT.
set -eu

TFTP=/tftp
NAME="$BBB_IMAGE_NAME"
POST_NAME="${BBB_POST_NAME:-}"

die() { echo "$*" >&2; exit 1; }
warn() { echo "WARNING: $*" >&2; }
mib() { echo "$(($1 / 1024 / 1024)) MiB"; }
md5_of() { md5sum < "$1" | cut -d' ' -f1; }
crc32_of() {
  python3 -Ic 'import sys, zlib
print("%08x" % zlib.crc32(sys.stdin.buffer.read()))' < "$1"
}

# Everything is put together in WORK, under its final name, and then renamed
# into place (see publish). stage.sh has checked that WORK doesn't exist.
make_workdir() {
  mkdir -p "$TFTP/recovery" "$TFTP/flasher"
  WORK="$TFTP/.stage"
  mkdir "$WORK"
  trap 'rm -rf "$WORK"' EXIT
  mkdir "$WORK/recovery" "$WORK/flasher"
}

# image_info <key>: that value from the output of check_bmap.py.
image_info() {
  value="$(printf '%s\n' "$INFO" | sed -n "s/^$1=//p")"
  [ -n "$value" ] || die "check_bmap.py did not print '$1'"
  echo "$value"
}

# One pass over the raw image: check_bmap.py checks the bmap against it, and
# prints what the flash script needs to know about both. Decompressing it also
# proves the board's zstd (the same CLI, the same default memory limit) can
# read it.
inspect_image() {
  set -o pipefail
  INFO="$(zstd -dcq -- /image | python3 -I /work/check_bmap.py /image.bmap)" ||
    die "Could not decompress and check $NAME: see the error above"
  set +o pipefail
  case "$INFO" in bad=*) die "The bmap next to $NAME doesn't match it: ${INFO#bad=}" ;; esac

  SIZE="$(image_info size)"
  CRC="$(image_info crc32)"
  BLOCK="$(image_info block)"
  BLOCKS="$(image_info blocks)"
  MAPPED="$(image_info mapped)"
  RANGES="$(image_info ranges)"
  RANGES_MD5="$(image_info md5)"
  ZSIZE="$(stat -c %s /image)"
  STAMP="$(date -u -r /image '+%Y-%m-%dT%H:%M:%SZ')"

  # A whole-disk image is bigger than its boot area (the first MiB).
  [ "$SIZE" -gt 1048576 ] || die "raw image is only $SIZE bytes: not a whole-disk image"
  [ "$(image_info mbr)" = 1 ] ||
    warn "no MBR boot signature in the first sector; is this a whole-disk image?"
  [ "$SIZE" -le $((3584 * 1024 * 1024)) ] ||
    warn "raw image is $(mib "$SIZE"), more than a 4 GB BBB eMMC holds
         (about 3.5 GiB). The flasher refuses it on boards where it doesn't fit."
}

# Copies the inputs to WORK. The bmap and the post-install script are named by
# their own CRC as well as the image's, so that a board never gets another
# version than the one its flash script was made for.
copy_inputs() {
  cp /recovery/* /work/recovery.yaml "$WORK/recovery/"
  cp /flasher/* "$WORK/flasher/"

  IMAGE_FILE="bbb-$CRC.img.zst"
  cp /image "$WORK/$IMAGE_FILE"

  cp /image.bmap "$WORK/image.bmap"
  BMAP_FILE="bbb-$CRC-$(crc32_of "$WORK/image.bmap").bmap"
  BMAP_MD5="$(md5_of "$WORK/image.bmap")"
  mv "$WORK/image.bmap" "$WORK/$BMAP_FILE"

  POST_FILE="" POST_MD5=""
  if [ -e /post-install ]; then
    cp /post-install "$WORK/post.sh"
    POST_FILE="post-$CRC-$(crc32_of "$WORK/post.sh").sh"
    POST_MD5="$(md5_of "$WORK/post.sh")"
    mv "$WORK/post.sh" "$WORK/$POST_FILE"
  fi
}

# render <template> <output>: fills in the @...@ values.
render() {
  sed -f "$WORK/render.sed" "$1" > "$2"
  if grep -q '@[A-Z0-9_]*@' "$2"; then
    echo "unfilled placeholder in $(basename "$1"):" >&2
    grep -n '@[A-Z0-9_]*@' "$2" >&2
    exit 1
  fi
}

render_scripts() {
  FLASH_SCRIPT="flash-$CRC.sh"
  MAPPED_H="$(mib $((MAPPED * BLOCK)))"
  # A file, not arguments: the ranges of a fragmented image can be too long for one.
  cat > "$WORK/render.sed" <<EOF
s/@CRC@/$CRC/g
s/@FILE@/$IMAGE_FILE/g
s/@SIZE@/$SIZE/g
s/@SIZE_H@/$(mib "$SIZE")/g
s/@ZST_H@/$(mib "$ZSIZE")/g
s/@HTTP_PORT@/$BBB_HTTP_PORT/g
s/@IMAGE@/$NAME/g
s/@STAMP@/$STAMP/g
s/@POST@/$POST_NAME/g
s/@POST_FILE@/$POST_FILE/g
s/@POST_MD5@/$POST_MD5/g
s/@BMAP_FILE@/$BMAP_FILE/g
s/@BMAP_MD5@/$BMAP_MD5/g
s/@BLOCK@/$BLOCK/g
s/@BLOCKS@/$BLOCKS/g
s/@RANGES@/$RANGES/g
s/@RANGES_MD5@/$RANGES_MD5/g
s/@MAPPED_H@/$MAPPED_H/g
EOF
  render /work/netflash.cmd.in "$WORK/netflash.cmd"
  render /work/flash.sh.in "$WORK/$FLASH_SCRIPT"
  sh -n "$WORK/$FLASH_SCRIPT" || die "rendered $FLASH_SCRIPT has a syntax error"
  mkimage -A arm -O linux -T script -C none -n "netflash $STAMP" \
    -d "$WORK/netflash.cmd" "$WORK/netflash.scr" >/dev/null
}

# Renames everything into place (WORK is on the same filesystem), so dnsmasq,
# the HTTP server and the USB station never serve a half-copied file. The order
# matters: image, bmap and post-install script, then flash script, then
# netflash.scr, so that nothing names a file that isn't there yet.
publish() {
  find "$WORK" -type f -exec chmod 0644 {} +
  cd "$WORK"
  for f in recovery/* flasher/* "$IMAGE_FILE" "$BMAP_FILE" ${POST_FILE:+"$POST_FILE"} \
    "$FLASH_SCRIPT" netflash.scr netflash.cmd; do
    mv -f "$f" "$TFTP/$f"
  done
  cd "$TFTP"
}

# Drops the files of earlier runs, including those of older versions of the
# flasher: gzip images, and recovery/flasher/, inside the directory the USB
# station mounts.
remove_old_files() {
  for f in "$TFTP"/bbb-*.img.zst "$TFTP"/bbb-*.bmap "$TFTP"/flash-*.sh "$TFTP"/post-*.sh \
    "$TFTP"/bbb-*.img.gz "$TFTP"/bbb*.wic.gz; do
    [ -e "$f" ] || continue
    n="$(basename "$f")"
    case "$n" in "$IMAGE_FILE"|"$BMAP_FILE"|"$FLASH_SCRIPT"|"$POST_FILE") continue ;; esac
    rm -f "$f"
    echo "Removed old $n"
  done
  if [ -d "$TFTP/recovery/flasher" ]; then
    rm -rf "$TFTP/recovery/flasher"
    echo "Removed old recovery/flasher/ (the flasher is in flasher/ now)"
  fi
}

print_summary() {
  echo "Post-install: ${POST_NAME:-none}"
  echo "Zstd:   $(mib "$ZSIZE")"
  echo "Built:  $STAMP"
  echo "Raw:    $SIZE bytes"
  echo "Bmap:   the board writes only the $MAPPED_H that hold data"
  echo "CRC32:  $CRC"
  echo "MD5:    $RANGES_MD5 (of the blocks that hold data, checked by the board after writing)"
  cd "$TFTP"
  ls -l "$IMAGE_FILE" "$BMAP_FILE" "$FLASH_SCRIPT" ${POST_FILE:+"$POST_FILE"} \
    netflash.scr recovery/*.* flasher/* | sed 's/^/  /'
  dumpimage -l netflash.scr | sed 's/^/  /'
}

# Checked here and not in stage.sh: the board runs it with busybox sh too.
[ ! -e /post-install ] || sh -n /post-install ||
  die "post-install script $POST_NAME has a syntax error"

make_workdir
echo "Image:  $NAME"
inspect_image
copy_inputs
render_scripts
publish
remove_old_files
print_summary
