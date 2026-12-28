#!/bin/sh
# Run the snagrecover USB station (AM335x first stage over USB) in a container.
#
# Usage: ./usb-station.sh [-h] [-d]
#   -d   run detached; follow with "docker logs -f bbb-flash-usb-station",
#        stop with "docker stop bbb-flash-usb-station"
#
# Loads <tftp-root>/recovery/{u-boot-spl.bin,u-boot.img} (put there by
# stage.sh) into any board that shows up in USB boot mode: S2 held while
# plugging in the mini-USB, or a blank eMMC (ROM falls through to USB0).
# The recovery U-Boot then fetches netflash.scr from the flashing LAN and
# boots the flasher, so "sudo ./setup.sh start <iface>" must be running too.
#
# ONLY ONE BOARD AT A TIME may be in USB boot mode: snagrecover uses fixed
# IPs and ports. Plug in the next board after the previous one logged
# RECOVERED (or its USR0 LED lit up); the station logs a WARNING if it sees
# two at once. Ctrl-C stops the station.
#
# Logs: logs/usb-station.log (one line per event) and logs/snagrecover.log,
# each rotated at 5 MiB to *.1.
#
# No sudo needed, but the container is privileged (docker group).
set -eu

usage() { awk 'NR == 1 { next } !/^#/ { exit } { print }' "$0" | sed 's/^# \{0,1\}//'; }

DETACH=""
case "${1:-}" in
  -h|--help) usage; exit 0 ;;
  -d) DETACH=-d ;;
  "") ;;
  *) usage >&2; exit 1 ;;
esac

BBB_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=bbb-flasher.conf
. "$BBB_DIR/bbb-flasher.conf"
# docker compose interpolates the whole file, the http service included.
export BBB_TFTP_ROOT SNAGBOOT_VERSION BBB_HOST_IP BBB_HTTP_PORT
# The station runs as root; it chowns its logs to this user.
BBB_UID="$(id -u)" BBB_GID="$(id -g)"
export BBB_UID BBB_GID

if [ ! -f "$BBB_TFTP_ROOT/recovery/recovery.yaml" ]; then
  echo "$BBB_TFTP_ROOT/recovery/recovery.yaml missing: run ./stage.sh <recovery-dir> <flasher-dir> <image> first" >&2
  exit 1
fi
for c in bbb-flash-server bbb-flash-http; do
  if [ "$(docker inspect -f '{{.State.Running}}' $c 2>/dev/null)" != "true" ]; then
    echo "WARNING: $c is not running, so recovered boards can't flash." >&2
    echo "         Start it with: sudo ./setup.sh start <iface>" >&2
  fi
done

mkdir -p "$BBB_DIR/logs"
cd "$BBB_DIR"
if [ -n "$DETACH" ]; then
  exec docker compose --profile usb up -d --build usb-station
fi
# Foreground; compose stops the container on Ctrl-C.
exec docker compose --profile usb up --build --abort-on-container-exit usb-station
