#!/bin/sh
# Stage one Yocto build into the TFTP root served by the flashing LAN.
#
# Usage: ./stage.sh [-h] <deploy-dir> [tftp-root]
#
#   <deploy-dir>  .../tmp/deploy/images/beaglebone-yocto
#   [tftp-root]   defaults to BBB_TFTP_ROOT from bbb-flasher.conf
#
# Produces in <tftp-root>:
#   bbb.wic.gz                 the image (copy of $BBB_IMAGE, symlink followed)
#   netflash.scr               netflash.cmd.in with size/CRC filled in, mkimage'd
#   recovery/u-boot-spl.bin    first stage for the USB station
#   recovery/u-boot.img
#   recovery/recovery.yaml
#
# mkimage and the CRC run inside the bbb-flasher-server image, so the host
# needs only docker. No root needed.
set -eu

usage() { sed -n '2,18p' "$0" | sed 's/^# \{0,1\}//'; }

case "${1:-}" in -h|--help) usage; exit 0 ;; "") usage >&2; exit 1 ;; esac

BBB_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=bbb-flasher.conf
. "$BBB_DIR/bbb-flasher.conf"

DEPLOY="$1"
TFTP="${2:-$BBB_TFTP_ROOT}"

# --- host side: re-run this script inside the toolbox container ----------
if [ -z "${BBB_STAGE_INNER:-}" ]; then
	[ -d "$DEPLOY" ] || { echo "deploy dir '$DEPLOY' not found" >&2; exit 1; }
	DEPLOY="$(cd "$DEPLOY" && pwd)"
	mkdir -p "$TFTP"
	TFTP="$(cd "$TFTP" && pwd)"
	if ! docker image inspect bbb-flasher-server >/dev/null 2>&1; then
		echo "Building the bbb-flasher-server image..."
		(cd "$BBB_DIR" && BBB_TFTP_ROOT="$TFTP" docker compose build -q server)
	fi
	docker run --rm --user "$(id -u):$(id -g)" \
		-e BBB_STAGE_INNER=1 -e BBB_IMAGE="$BBB_IMAGE" \
		-v "$BBB_DIR:/work:ro" -v "$DEPLOY:/deploy:ro" -v "$TFTP:/tftp" \
		--entrypoint /bin/sh bbb-flasher-server /work/stage.sh /deploy /tftp
	echo "Staged in $TFTP"
	exit 0
fi

# --- container side ---------------------------------------------------------
IMG="$DEPLOY/$BBB_IMAGE"
[ -e "$IMG" ] || { echo "image $IMG not found" >&2; exit 1; }
REAL="$(readlink -f "$IMG")"
for f in recovery/u-boot-spl.bin recovery/u-boot.img; do
	[ -f "$DEPLOY/$f" ] || { echo "$DEPLOY/$f not found (build u-boot-recovery)" >&2; exit 1; }
done

mkdir -p "$TFTP/recovery"
tmp="$TFTP/.stage.$$"
mkdir "$tmp"
trap 'rm -rf "$tmp"' EXIT

echo "Image:  $(basename "$REAL")"
cp "$REAL" "$tmp/bbb.wic.gz"

# Raw size, sector count and CRC32 of the decompressed image.
set -- $(python3 - "$tmp/bbb.wic.gz" <<'EOF'
import gzip, sys, zlib
size, crc = 0, 0
with gzip.open(sys.argv[1], "rb") as f:
    while chunk := f.read(1 << 20):
        size += len(chunk)
        crc = zlib.crc32(chunk, crc)
print(size, (size + 511) // 512, "%08x" % crc)
EOF
)
SIZE=$1 BLOCKS=$2 CRC=$3

# The read-back for the CRC holds the whole raw image in RAM at loadaddr
# (0x82000000); U-Boot relocates itself near the top of the 512 MiB.
if [ "$SIZE" -gt $((400 * 1024 * 1024)) ]; then
	echo "Raw image is $SIZE bytes; netflash verifies in one read and needs < 400 MiB." >&2
	echo "Teach netflash.cmd.in to verify in chunks first." >&2
	exit 1
fi

STAMP="$(date -u -r "$REAL" '+%Y-%m-%dT%H:%M:%SZ')"
sed -e "s/@SIZE@/$(printf '%x' "$SIZE")/g" \
    -e "s/@BLOCKS@/$(printf '%x' "$BLOCKS")/g" \
    -e "s/@CRC@/$CRC/g" \
    -e "s/@SIZE_H@/$((SIZE / 1024 / 1024)) MiB/g" \
    -e "s/@IMAGE@/$(basename "$REAL")/g" \
    -e "s/@STAMP@/$STAMP/g" \
    "$BBB_DIR/netflash.cmd.in" > "$tmp/netflash.cmd"
if grep -q '@[A-Z_]*@' "$tmp/netflash.cmd"; then
	echo "unfilled placeholder in netflash.cmd:" >&2
	grep -n '@[A-Z_]*@' "$tmp/netflash.cmd" >&2
	exit 1
fi
mkimage -A arm -O linux -T script -C none -n "netflash $STAMP" \
	-d "$tmp/netflash.cmd" "$tmp/netflash.scr" >/dev/null

cp "$DEPLOY/recovery/u-boot-spl.bin" "$DEPLOY/recovery/u-boot.img" \
   "$BBB_DIR/recovery.yaml" "$TFTP/recovery/"
# Image first, script last: the script's CRC must match the image it names.
chmod 0644 "$tmp/bbb.wic.gz" "$tmp/netflash.scr" "$TFTP"/recovery/*
mv -f "$tmp/bbb.wic.gz" "$TFTP/bbb.wic.gz"
mv -f "$tmp/netflash.scr" "$TFTP/netflash.scr"
cp "$tmp/netflash.cmd" "$TFTP/netflash.cmd"

echo "Built:  $STAMP"
echo "Raw:    $SIZE bytes ($BLOCKS sectors, 0x$(printf '%x' "$BLOCKS"))"
echo "CRC32:  $CRC"
cd "$TFTP" && ls -l bbb.wic.gz netflash.scr recovery/* | sed 's/^/  /'
dumpimage -l "$TFTP/netflash.scr" | sed 's/^/  /'
