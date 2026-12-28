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
#   flash-<crc32>.sh           flash.sh.in filled in for this image (HTTP)
#   post-<crc32>-<crc32>.sh    a copy of the post-install script, named by the
#                              CRC32s of the image and of the script (HTTP)
#   netflash.scr               netflash.cmd.in filled in, mkimage'd (TFTP)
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
  BMAP="${IMG%.zst}.bmap"
  [ -f "$BMAP" ] || die "bmap '$BMAP' not found: the image's bmap must be next to it.
Yocto deploys it as .wic.bmap if IMAGE_FSTYPES has wic.bmap. For a raw image,
make it before compressing: bmaptool create -o <image>.bmap <image>"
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
    -v "$IMG:/image:ro" -v "$BMAP:/image.bmap:ro" -v "$TFTP:/tftp" ${POST:+-v "$POST:/post-install:ro"} \
    --entrypoint /bin/sh bbb-flasher-server /work/stage.sh /recovery /flasher /image \
    ${POST:+/post-install}
  echo "Staged in $TFTP"
  exit 0
fi

# --- container side ---------------------------------------------------------
NAME="${BBB_IMAGE_NAME:-image}"
POST_NAME="${BBB_POST_NAME:-}"
BMAP=/image.bmap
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

[ -z "$POST" ] || sh -n "$POST" || die "post-install script $POST_NAME has a syntax error"

mkdir -p "$TFTP/recovery" "$TFTP/flasher"
tmp="$TFTP/.stage.$$"
mkdir "$tmp"
trap 'rm -rf "$tmp"' EXIT

echo "Image:  $NAME"
# One pass over the raw image: its size, the CRC32 that names the staged
# files, and whether the first sector has an MBR boot signature. Decompressing it also proves the board's
# zstd (the same CLI, the same default memory limit) can read it.
#
# Also what the flash script needs from the bmap: the block size, the number of
# blocks in the image and of those mapped, the MD5 of the mapped blocks, which
# the board checks after writing, and their ranges. The board zeroes the blocks
# that aren't mapped and never compares them with the image, so check here that
# they are zeros. A bmap that fails this, or that bmaptool would refuse, is an
# error, printed as "BAD <reason>" once all of the image is read, so that a
# corrupt image is reported as such.
set -o pipefail
OUT="$(zstd -dcq -- "$IMG" | python3 -Ic '
import hashlib, re, sys, zlib
import xml.etree.ElementTree as ET

def load_bmap(path):
    raw = open(path, "rb").read()
    xml = ET.fromstring(raw)
    text = lambda tag: xml.find(tag).text.strip()
    if xml.get("version") != "2.0":
        raise ValueError("format version %s, not 2.0" % xml.get("version"))
    want = text("BmapFileChecksum")
    zeroed = raw.replace(want.encode(), b"0" * len(want), 1)
    if hashlib.new(text("ChecksumType"), zeroed).hexdigest() != want:
        raise ValueError("its own checksum is wrong")
    size, block, blocks = int(text("ImageSize")), int(text("BlockSize")), int(text("BlocksCount"))
    ranges, end = [], 0
    for r in xml.find("BlockMap").findall("Range"):
        first, last = re.fullmatch(r"(\d+)(?:\s*-\s*(\d+))?", r.text.strip()).groups()
        first, last = int(first), int(last or first)
        if not end <= first <= last < blocks:
            raise ValueError("bad or unsorted range %d-%d" % (first, last))
        ranges.append((first, last - first + 1))
        end = last + 1
    if block < 512 or block % 512 or blocks != -(-size // block):
        raise ValueError("inconsistent sizes")
    if not ranges or sum(n for _, n in ranges) != int(text("MappedBlocksCount")):
        raise ValueError("wrong number of mapped blocks")
    return size, block, blocks, ranges

size = crc = 0
mapped_md5 = hashlib.md5()
mbr = b""

def read(n):
    "Yields the next n bytes of the image, or fewer at its end."
    global size, crc, mbr
    while n > 0 and (buf := sys.stdin.buffer.read(min(n, 1 << 20))):
        if size < 512:
            mbr = (mbr + buf)[:512]
        size += len(buf)
        crc = zlib.crc32(buf, crc)
        n -= len(buf)
        yield buf

bmap, problem = None, ""
try:
    bmap = load_bmap(sys.argv[1])
except Exception as e:
    problem = "it is not a valid bmap (%s)" % e
if bmap:
    bmap_size, block, blocks, ranges = bmap
    for first, n in ranges + [(blocks, 0)]:
        for buf in read(first * block - size):
            if buf.count(0) != len(buf):
                problem = "blocks that it leaves out are not zeros"
        for buf in read(n * block):
            mapped_md5.update(buf)
for buf in read(1 << 62):
    pass
if bmap:
    if size != bmap_size:
        problem = "it is for an image of %d bytes, not %d" % (bmap_size, size)
    # The board reads whole blocks.
    if sum(ranges[-1]) == blocks:
        mapped_md5.update(bytes(blocks * block - size if size < blocks * block else 0))
if problem:
    print("BAD", problem)
else:
    print(size, "%08x" % crc, int(mbr[510:512] == b"\x55\xaa"), block, blocks, sum(n for _, n in ranges), mapped_md5.hexdigest(),
          *("%d:%d" % r for r in ranges))
' "$BMAP")" || die "Could not decompress $NAME: truncated or corrupt?"
set +o pipefail
case "$OUT" in BAD*) die "The bmap next to $NAME doesn't match it: ${OUT#BAD }" ;; esac
set -- $OUT
SIZE=$1 CRC=$2 MBR=$3 BLOCK=$4 BLOCKS=$5 MAPPED=$6 RANGES_MD5=$7
shift 7
RANGES="$*"
MAPPED_H="$((MAPPED * BLOCK / 1024 / 1024)) MiB"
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

# The bmap and the post-install script are named by their own CRC as well, so
# that a board never gets another version than the one its flash script was
# made for.
file_crc() { python3 -Ic 'import sys, zlib
print("%08x" % zlib.crc32(sys.stdin.buffer.read()))' < "$1"; }
cp "$BMAP" "$tmp/image.bmap"
BMAP_FILE="bbb-$CRC-$(file_crc "$tmp/image.bmap").bmap"
BMAP_MD5="$(md5sum < "$tmp/image.bmap" | cut -d' ' -f1)"
POST_FILE="" POST_MD5=""
if [ -n "$POST" ]; then
  cp "$POST" "$tmp/post.sh"
  POST_FILE="post-$CRC-$(file_crc "$tmp/post.sh").sh"
  POST_MD5="$(md5sum < "$tmp/post.sh" | cut -d' ' -f1)"
fi

STAMP="$(date -u -r "$IMG" '+%Y-%m-%dT%H:%M:%SZ')"
# A file, not arguments: the ranges of a fragmented image can be too long for one.
cat > "$tmp/render.sed" <<EOF
s/@CRC@/$CRC/g
s/@FILE@/$FILE/g
s/@SIZE@/$SIZE/g
s/@SIZE_H@/$((SIZE / 1024 / 1024)) MiB/g
s/@ZST_H@/$((ZSIZE / 1024 / 1024)) MiB/g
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
render() {
  sed -f "$tmp/render.sed" "$1" > "$2"
  if grep -q '@[A-Z_]*@' "$2"; then
    echo "unfilled placeholder in $(basename "$1"):" >&2
    grep -n '@[A-Z_]*@' "$2" >&2
    exit 1
  fi
}
render "$BBB_DIR/netflash.cmd.in" "$tmp/netflash.cmd"
render "$BBB_DIR/flash.sh.in" "$tmp/$SCRIPT"
sh -n "$tmp/$SCRIPT" || die "rendered $SCRIPT has a syntax error"
mkimage -A arm -O linux -T script -C none -n "netflash $STAMP" \
  -d "$tmp/netflash.cmd" "$tmp/netflash.scr" >/dev/null

# Everything is staged in $tmp (same filesystem) and renamed into place, so
# dnsmasq, the HTTP server and the USB station never serve a half-copied file.
mkdir "$tmp/recovery" "$tmp/flasher"
cp "$IMG" "$tmp/image.zst"
cp "$REC/u-boot-spl.bin" "$REC/u-boot.img" "$BBB_DIR/recovery.yaml" "$tmp/recovery/"
for f in $FLASHER_FILES; do cp "$FLASHER/$f" "$tmp/flasher/"; done
chmod 0644 "$tmp/image.zst" "$tmp/image.bmap" "$tmp/$SCRIPT" "$tmp/netflash.scr" "$tmp/netflash.cmd" \
  "$tmp"/recovery/* "$tmp"/flasher/*
for f in u-boot-spl.bin u-boot.img recovery.yaml; do
  mv -f "$tmp/recovery/$f" "$TFTP/recovery/$f"
done
for f in $FLASHER_FILES; do
  mv -f "$tmp/flasher/$f" "$TFTP/flasher/$f"
done
# Image, bmap and post-install script, then flash script, then netflash.scr:
# nothing may name a file that isn't there yet.
mv -f "$tmp/image.zst" "$TFTP/$FILE"
mv -f "$tmp/image.bmap" "$TFTP/$BMAP_FILE"
if [ -n "$POST" ]; then
  chmod 0644 "$tmp/post.sh"
  mv -f "$tmp/post.sh" "$TFTP/$POST_FILE"
fi
mv -f "$tmp/$SCRIPT" "$TFTP/$SCRIPT"
mv -f "$tmp/netflash.scr" "$TFTP/netflash.scr"
mv -f "$tmp/netflash.cmd" "$TFTP/netflash.cmd"

# Drop the files of earlier runs, including gzip images from the old U-Boot
# gzwrite flasher.
for f in "$TFTP"/bbb-*.img.zst "$TFTP"/bbb-*.bmap "$TFTP"/flash-*.sh "$TFTP"/post-*.sh "$TFTP"/bbb-*.img.gz "$TFTP"/bbb*.wic.gz; do
  [ -e "$f" ] || continue
  n="$(basename "$f")"
  case "$n" in "$FILE"|"$BMAP_FILE"|"$SCRIPT"|"$POST_FILE") continue ;; esac
  rm -f "$f"
  echo "Removed old $n"
done
# The flasher used to live in recovery/flasher/, inside the directory the
# USB station mounts.
if [ -d "$TFTP/recovery/flasher" ]; then
  rm -rf "$TFTP/recovery/flasher"
  echo "Removed old recovery/flasher/ (the flasher is in flasher/ now)"
fi

echo "Post-install: ${POST_NAME:-none}"
echo "Zstd:   $((ZSIZE / 1024 / 1024)) MiB"
echo "Built:  $STAMP"
echo "Raw:    $SIZE bytes"
echo "Bmap:   the board writes only the $MAPPED_H that hold data"
echo "CRC32:  $CRC"
echo "MD5:    $RANGES_MD5 (of the blocks that hold data, checked by the board after writing)"
cd "$TFTP" && ls -l "$FILE" "$BMAP_FILE" "$SCRIPT" ${POST_FILE:+"$POST_FILE"} netflash.scr recovery/*.* flasher/* | sed 's/^/  /'
dumpimage -l "$TFTP/netflash.scr" | sed 's/^/  /'
