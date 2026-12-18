#!/bin/sh
# Stage a disk image and the recovery bootloaders into the TFTP root served
# by the flashing LAN.
#
# Usage: ./stage.sh [-h] <recovery-dir> <image> [tftp-root]
#
#   <recovery-dir>  directory holding the recovery U-Boot that the USB
#                   station loads into RAM: u-boot-spl.bin and u-boot.img
#                   (Yocto: .../tmp/deploy/images/beaglebone-yocto/recovery)
#   <image>         whole-disk image to write to the eMMC from sector 0:
#                   raw (.img, .wic, ...), or compressed with gzip, xz, bzip2
#                   or zstd, or a zip holding just that file. The format is
#                   told by its contents, not its name. Symlinks are followed.
#   [tftp-root]     defaults to BBB_TFTP_ROOT from bbb-flasher.conf
#
# Limits: the image, compressed with gzip, must be at most 400 MiB, since
# the board fetches it whole into RAM before writing; the raw image must
# fit on the eMMC (about 3.5 GiB on a 4 GB BBB).
#
# Produces in <tftp-root>:
#   bbb-<crc32>.img.gz         the image as one gzip member (copied if it
#                              already is one, recompressed otherwise), named
#                              by the CRC32 of its raw contents
#   netflash.scr               netflash.cmd.in filled in for this image, mkimage'd
#   netflash.cmd               the same script as text, for reference
#   recovery/u-boot-spl.bin    first stage for the USB station
#   recovery/u-boot.img
#   recovery/recovery.yaml
#
# Safe to run while boards are flashing: the image the previous netflash.scr
# names is kept, so a board that already fetched that script still finds
# its image. Older bbb-*.gz images are removed.
#
# The conversion, CRCs and mkimage run inside the bbb-flasher-server image,
# so the host needs only docker. No root needed.
set -eu

usage() { awk 'NR == 1 { next } !/^#/ { exit } { print }' "$0" | sed 's/^# \{0,1\}//'; }
die() { echo "$*" >&2; exit 1; }

case "${1:-}" in -h|--help) usage; exit 0 ;; esac
[ $# -ge 2 ] && [ $# -le 3 ] || { usage >&2; exit 1; }

BBB_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=bbb-flasher.conf
. "$BBB_DIR/bbb-flasher.conf"

REC="$1"
IMG="$2"
TFTP="${3:-$BBB_TFTP_ROOT}"

# --- host side: re-run this script inside the toolbox container ----------
if [ -z "${BBB_STAGE_INNER:-}" ]; then
	[ -e "$REC" ] || die "recovery dir '$REC' not found"
	[ -d "$REC" ] || die "'$REC' is not a directory: give the directory holding u-boot-spl.bin and u-boot.img (recovery dir first, image second)"
	for f in u-boot-spl.bin u-boot.img; do
		[ -f "$REC/$f" ] || die "$REC/$f not found: the recovery dir must hold u-boot-spl.bin and u-boot.img"
	done
	[ -e "$IMG" ] || die "image '$IMG' not found"
	[ -f "$IMG" ] || die "image '$IMG' is not a regular file"
	REC="$(cd "$REC" && pwd)"
	IMG="$(readlink -f "$IMG")"
	# Only for display, in the U-Boot script: keep it to characters that
	# need no quoting in sed or hush.
	NAME="$(basename "$IMG" | tr -c 'A-Za-z0-9._+\n-' '_')"
	mkdir -p "$TFTP"
	TFTP="$(cd "$TFTP" && pwd)"
	# Cheap when nothing changed; picks up Dockerfile changes (e.g. zstd).
	# The classic builder ignores -q, so the output is shown only on failure.
	if ! out="$(cd "$BBB_DIR" && BBB_TFTP_ROOT="$TFTP" SNAGBOOT_VERSION="$SNAGBOOT_VERSION" \
		docker compose build -q server 2>&1)"; then
		echo "$out" >&2
		die "Building the bbb-flasher-server image failed"
	fi
	docker run --rm --user "$(id -u):$(id -g)" \
		-e BBB_STAGE_INNER=1 -e BBB_IMAGE_NAME="$NAME" \
		-v "$BBB_DIR:/work:ro" -v "$REC:/recovery:ro" -v "$IMG:/image:ro" -v "$TFTP:/tftp" \
		--entrypoint /bin/sh bbb-flasher-server /work/stage.sh /recovery /image /tftp
	echo "Staged in $TFTP"
	exit 0
fi

# --- container side ---------------------------------------------------------
NAME="${BBB_IMAGE_NAME:-image}"
for f in u-boot-spl.bin u-boot.img; do
	[ -s "$REC/$f" ] || die "$REC/$f is missing or empty"
done
# u-boot.img is a legacy uImage or a FIT; anything else is probably the
# wrong file (MLO, u-boot.bin, ...).
case "$(od -An -tx1 -N4 "$REC/u-boot.img" | tr -d ' \n')" in
	27051956|d00dfeed) ;;
	*) echo "WARNING: $REC/u-boot.img is neither a uImage nor a FIT image" >&2 ;;
esac

mkdir -p "$TFTP/recovery"
tmp="$TFTP/.stage.$$"
mkdir "$tmp"
trap 'rm -rf "$tmp"' EXIT

echo "Image:  $NAME"
# Raw size, raw CRC32, gzip size and the read-back lines for @VERIFY@.
OUT="$(python3 -I "$BBB_DIR/prepare-image.py" "$IMG" "$tmp/image.gz" "$tmp/verify.cmd")" ||
	die "Could not prepare $NAME"
set -- $OUT
SIZE=$1 CRC=$2 GZSIZE=$3 PARTS=$4 FORMAT=$5 HOW=$6
FILE="bbb-$CRC.img.gz"

if [ "$SIZE" -gt $((3584 * 1024 * 1024)) ]; then
	echo "WARNING: raw image is $((SIZE / 1024 / 1024)) MiB, more than a 4 GB BBB eMMC holds" >&2
	echo "         (about 3.5 GiB). netflash will fail on boards where it doesn't fit." >&2
fi

STAMP="$(date -u -r "$IMG" '+%Y-%m-%dT%H:%M:%SZ')"
sed -e "s/@CRC@/$CRC/g" \
    -e "s/@FILE@/$FILE/g" \
    -e "s/@SIZE_H@/$((SIZE / 1024 / 1024)) MiB/g" \
    -e "s/@GZ_H@/$((GZSIZE / 1024 / 1024)) MiB/g" \
    -e "s/@PARTS@/$PARTS/g" \
    -e "s/@IMAGE@/$NAME/g" \
    -e "s/@STAMP@/$STAMP/g" \
    -e "/^@VERIFY@\$/r $tmp/verify.cmd" \
    -e "/^@VERIFY@\$/d" \
    "$BBB_DIR/netflash.cmd.in" > "$tmp/netflash.cmd"
if grep -q '@[A-Z_]*@' "$tmp/netflash.cmd"; then
	echo "unfilled placeholder in netflash.cmd:" >&2
	grep -n '@[A-Z_]*@' "$tmp/netflash.cmd" >&2
	exit 1
fi
mkimage -A arm -O linux -T script -C none -n "netflash $STAMP" \
	-d "$tmp/netflash.cmd" "$tmp/netflash.scr" >/dev/null

# The image the live netflash.scr names (empty if none): a board may have
# fetched that script already and still need it.
PREV=""
if [ -f "$TFTP/netflash.scr" ]; then
	PREV="$(sed -n 's/.*tftp ${loadaddr} \(bbb[^ ;]*\.gz\).*/\1/p' "$TFTP/netflash.scr" | head -n 1)"
fi

# Everything is staged in $tmp (same filesystem) and renamed into place, so
# dnsmasq and the USB station never serve a half-copied file.
mkdir "$tmp/recovery"
cp "$REC/u-boot-spl.bin" "$REC/u-boot.img" "$BBB_DIR/recovery.yaml" "$tmp/recovery/"
chmod 0644 "$tmp/image.gz" "$tmp/netflash.scr" "$tmp/netflash.cmd" "$tmp"/recovery/*
for f in u-boot-spl.bin u-boot.img recovery.yaml; do
	mv -f "$tmp/recovery/$f" "$TFTP/recovery/$f"
done
# Image first, script last: the script must never name an image that isn't
# there yet.
mv -f "$tmp/image.gz" "$TFTP/$FILE"
mv -f "$tmp/netflash.scr" "$TFTP/netflash.scr"
mv -f "$tmp/netflash.cmd" "$TFTP/netflash.cmd"

# Keep the new image and the one the previous script named; drop the rest
# (bbb*.wic.gz: names from before images could be any format).
for f in "$TFTP"/bbb-*.img.gz "$TFTP"/bbb*.wic.gz; do
	[ -e "$f" ] || continue
	n="$(basename "$f")"
	[ "$n" = "$FILE" ] || [ "$n" = "$PREV" ] || { rm -f "$f"; echo "Removed old $n"; }
done

echo "Format: $FORMAT ($HOW to gzip, $((GZSIZE / 1024 / 1024)) MiB)"
echo "Built:  $STAMP"
echo "Raw:    $SIZE bytes, verified in $PARTS part(s)"
echo "CRC32:  $CRC"
[ -n "$PREV" ] && [ "$PREV" != "$FILE" ] && echo "Kept:   $PREV (named by the previous netflash.scr)"
cd "$TFTP" && ls -l "$FILE" netflash.scr recovery/* | sed 's/^/  /'
dumpimage -l "$TFTP/netflash.scr" | sed 's/^/  /'
