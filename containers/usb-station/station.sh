#!/bin/bash
# Container entrypoint: AM335x USB recovery station, for any number of boards
# at once.
#
# snagrecover has fixed IPs and ports, so each board gets a network namespace
# and a snagrecover run of its own: a session. Sessions are keyed by USB port
# path (such as 7-1.4.4), since a board's ROM and SPL gadgets show up on the
# same port but under unpredictable interface names.
#
# The main loop polls for the ROM (0451:6141) and SPL (0451:d022) USB-Ethernet
# gadgets. For each ROM gadget it does what snagboot's am335x_usb_setup.sh
# does, but inside this privileged container instead of a root shell on the
# host:
#   - creates the namespace bbb-<port> with the BOOTP/TFTP port redirects
#     snagrecover expects (67->9067, 69->9069);
#   - runs "snagrecover -s am3358" in it, in the background;
#   - moves the interface into it and gives it 192.168.0.100.
# The board's SPL gadget then goes into the same namespace.
#
# A session ends with its snagrecover run, and its namespace is deleted. A
# gadget interface still in it moves back to the host's namespace (the kernel
# deletes only virtual interfaces), so a board still in the ROM is picked up
# again by the next poll. The namespaces live in this container's mount
# namespace, so they go away when the container stops.
#
# Logs in /logs are rotated at LOG_MAX bytes (one old copy, *.1) and chowned
# to BBB_UID:BBB_GID, the host user who started the station.
set -eu

YAML="${1:-/recovery/recovery.yaml}"
SERVER_IP=192.168.0.100
CLIENT_IP=192.168.0.101
ROMUSB="451/6141/"
SPLUSB="451/d022/"
SPL_PID=d022
LOG=/logs/usb-station.log
SNAGLOG=/logs/snagrecover.log
LOG_MAX=$((5 * 1024 * 1024))

mkdir -p /logs
log() { echo "$(date '+%F %T') [usb-station] $*" | tee -a "$LOG"; }

# Make sure each log exists and belongs to the host user; rotate it first
# if it is over LOG_MAX. Every write opens the log anew, so this is safe while
# sessions run.
own() { chown "${BBB_UID:-0}:${BBB_GID:-0}" "$@" 2>/dev/null || true; }
rotate_logs() {
  local f
  for f in "$LOG" "$SNAGLOG"; do
    if [ -f "$f" ] && [ "$(stat -c %s "$f")" -gt "$LOG_MAX" ]; then
      mv -f "$f" "$f.1"
      own "$f.1"
    fi
    touch "$f"
    own "$f"
  done
}
rotate_logs

if [ ! -f "$YAML" ]; then
  log "ERROR: $YAML not found. Run ./stage.sh first."
  exit 1
fi

declare -A SESSION=()   # port -> PID of its session
declare -A ROM_MOVED=() # port -> 1 once its ROM gadget is in the namespace
declare -A IGNORED=()   # port -> 1 once an SPL gadget there was reported

# USB product ID of what is on a port now, or empty. Unlike /sys/class/net,
# this doesn't depend on the namespace the interface is in.
port_id() { cat "/sys/bus/usb/devices/$1/idProduct" 2>/dev/null; }

make_netns() {
  local ns=$1
  ip netns add "$ns" &&
    ip netns exec "$ns" ip link set lo up &&
    ip netns exec "$ns" iptables -t nat -A PREROUTING -p udp --dport 67 -j DNAT --to-destination :9067 &&
    ip netns exec "$ns" iptables -t nat -A PREROUTING -p udp --dport 69 -j DNAT --to-destination :9069 &&
    ip netns exec "$ns" iptables -t nat -A POSTROUTING -p udp --sport 9067 -j MASQUERADE --to-ports 67 &&
    ip netns exec "$ns" iptables -t nat -A POSTROUTING -p udp --sport 9069 -j MASQUERADE --to-ports 69
}

# Move a gadget interface from the host namespace into its session's. False if
# it is still in the host namespace (busy, or being renamed by udev) or gone:
# if it is still there, the next poll tries again.
grab() {
  local ifname=$1 what=$2 port=$3 ns="bbb-$3"
  ip link set "$ifname" down 2>/dev/null
  ip link set "$ifname" netns "$ns" 2>/dev/null || return 1
  if ip netns exec "$ns" ip link set "$ifname" up &&
     ip netns exec "$ns" ip addr add "$SERVER_IP" dev "$ifname" &&
     ip netns exec "$ns" ip route replace 255.255.255.255 dev "$ifname" &&
     ip netns exec "$ns" ip route replace "$CLIENT_IP" dev "$ifname"; then
    log "$port: board $what gadget appeared as $ifname, moved into $ns"
  else
    log "$port: WARNING: $what gadget $ifname moved into $ns, but setting it up failed (unplugged?)"
  fi
  return 0
}

# One snagrecover run for the board on a port. Runs in the background.
session() {
  local port=$1 ns="bbb-$1" out="/tmp/$1.out" snaglog="/tmp/$1.log" rc=0
  rm -f "$out" "$snaglog"
  ip netns exec "$ns" snagrecover -s am3358 -f "$YAML" --netns "$ns" \
    --loglevel info --logfile "$snaglog" >"$out" 2>&1 || rc=$?
  # One block per run, so that parallel runs don't interleave.
  { flock 9; sed "s/^/[$port] /" "$snaglog" >&9; } 9>>"$SNAGLOG" 2>/dev/null
  # tftpy warns about the read-only mount on every run; it only reads.
  sed -i '/tftproot .* is not writable/d' "$out"

  if [ "$rc" -eq 0 ]; then
    log "$port: RECOVERED: recovery U-Boot loaded into RAM, it now fetches netflash.scr"
  elif ! grep -q "Timeout waiting for TFTP request" "$out"; then
    log "$port: snagrecover failed (rc=$rc):"
    sed "s/^/    $port: /" "$out" | tee -a "$LOG"
  elif grep -q "Done installing firmware spl" "$out"; then
    log "$port: FAILED: SPL delivered, but it never asked for U-Boot over USB."
    log "$port:         Unless it was unplugged, another board may have blocked the USB hub,"
    log "$port:         such as one booting from its eMMC. Retry with S2. If it always fails,"
    log "$port:         see docs/troubleshooting.md."
    sed "s/^/    $port: /" "$out" >> "$LOG"
  elif [ -n "$(port_id "$port")" ]; then
    log "$port: the board's ROM never asked for the SPL, trying again"
  else
    log "$port: the board went away before it asked for the SPL"
  fi
  rm -f "$out" "$snaglog"
  [ "$rc" -eq 0 ] || sleep 1

  # Keep the namespace until the SPL gadget is gone: back in the host's, it
  # would look like a board without a session.
  while [ "$(port_id "$port")" = "$SPL_PID" ]; do sleep 0.5; done
}

start_session() {
  local port=$1
  rotate_logs
  if ! make_netns "bbb-$port"; then
    log "$port: ERROR: could not set up network namespace bbb-$port, trying again"
    ip netns delete "bbb-$port" 2>/dev/null
    sleep 1
    return 1
  fi
  session "$port" &
  SESSION[$port]=$!
}

# Ends a session, whether it is still running or not.
end_session() {
  local port=$1 pids
  kill "${SESSION[$port]}" 2>/dev/null
  pids=$(ip netns pids "bbb-$port" 2>/dev/null)
  # shellcheck disable=SC2086
  [ -z "$pids" ] || kill $pids 2>/dev/null
  wait "${SESSION[$port]}" 2>/dev/null
  ip netns delete "bbb-$port" 2>/dev/null
  unset "SESSION[$port]" "ROM_MOVED[$port]"
}

on_rom() {
  local ifname=$1 port=$2
  # A second ROM gadget on the port: the board was reset, or swapped for
  # another. The old session may be past the SPL, so it can't serve it.
  if [ -n "${ROM_MOVED[$port]:-}" ]; then
    [ -z "$(ip netns pids "bbb-$port" 2>/dev/null)" ] ||
      log "$port: board reset or swapped during its recovery, starting over"
    end_session "$port"
  fi
  [ -n "${SESSION[$port]:-}" ] || start_session "$port" || return
  if grab "$ifname" ROM "$port"; then ROM_MOVED[$port]=1; fi
}

on_spl() {
  local ifname=$1 port=$2
  if [ -n "${SESSION[$port]:-}" ]; then
    grab "$ifname" SPL "$port"
  elif [ -z "${IGNORED[$port]:-}" ]; then
    # Its ROM stage was not ours (the station was just started?), and
    # snagrecover can only start from the ROM.
    log "$port: WARNING: board is already in SPL, not in USB boot mode: power-cycle it into recovery"
    IGNORED[$port]=1
  fi
}

# cleanup <exit status>
cleanup() {
  local port
  trap - EXIT INT TERM
  set +e
  for port in "${!SESSION[@]}"; do end_session "$port"; done
  if [ "$1" -eq 0 ]; then
    log "stopped"
  else
    log "ERROR: stopped by a failed command (exit status $1), see docker logs"
  fi
  exit "$1"
}
# INT and TERM are "docker stop", which isn't a failure.
trap 'cleanup $?' EXIT
trap 'cleanup 0' INT TERM

# Left over if the container was killed and started again.
for ns in $(ip netns list | awk '/^bbb-/ { print $1 }'); do
  ip netns delete "$ns"
done

# Fail now, where setup.sh notices, and not when the first board shows up.
make_netns bbb-selftest
ip netns delete bbb-selftest

# From here on nothing may abort the station: a gadget can vanish at any
# moment (the ROM gadget goes away when SPL takes over, or the cable is
# pulled), and any command on it then fails.
set +e

log "ready: firmware $YAML"
log "connect boards in USB boot mode (S2 held, or blank eMMC), any number at once"

while true; do
  for port in "${!SESSION[@]}"; do
    kill -0 "${SESSION[$port]}" 2>/dev/null || end_session "$port"
  done
  for port in "${!IGNORED[@]}"; do
    [ "$(port_id "$port")" = "$SPL_PID" ] || unset "IGNORED[$port]"
  done
  for uevent in /sys/class/net/*/device/uevent; do
    [ -e "$uevent" ] || continue
    product=$(sed -n 's/^PRODUCT=//p' "$uevent" 2>/dev/null)
    case "$product" in
    "$ROMUSB"*) handler=on_rom ;;
    "$SPLUSB"*) handler=on_spl ;;
    *) continue ;;
    esac
    ifname=${uevent#/sys/class/net/}; ifname=${ifname%%/*}
    # .../7-1.4/7-1.4.4/7-1.4.4:1.0 -> 7-1.4.4
    port=$(readlink -f "/sys/class/net/$ifname/device") || continue
    port=${port##*/}; port=${port%%:*}
    # Gone since the glob: readlink then gives a path without a USB port.
    [ -e "/sys/bus/usb/devices/$port/idProduct" ] || continue
    "$handler" "$ifname" "$port"
  done
  sleep 0.1
done
