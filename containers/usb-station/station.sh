#!/bin/bash
# Container entrypoint: AM335x USB recovery station.
#
# Does what snagboot's am335x_usb_setup.sh does, but inside this privileged
# container instead of a root shell on the host:
#   - creates network namespace $NETNS with the BOOTP/TFTP port redirects
#     snagrecover expects (67->9067, 69->9069);
#   - polls for the ROM (0451:6141) and SPL (0451:d022) USB-Ethernet gadgets,
#     moves each new interface into $NETNS and gives it 192.168.0.100;
#   - runs "snagrecover -s am3358" in a loop. Each run waits ~30 s for a
#     board and fails when idle; that is expected and reported only as idle.
# The namespace lives in this container's mount namespace, so it goes away
# when the container stops. A gadget interface still in it then moves back
# to the host's namespace (the kernel deletes only virtual interfaces).
#
# Logs in /logs are rotated at LOG_MAX bytes (one old copy, *.1) and chowned
# to BBB_UID:BBB_GID, the host user who started the station.
set -eu

YAML="${1:-/recovery/recovery.yaml}"
NETNS=snagbootnet
SERVER_IP=192.168.0.100
CLIENT_IP=192.168.0.101
ROMUSB="451/6141/"
SPLUSB="451/d022/"
LOG=/logs/usb-station.log
SNAGLOG=/logs/snagrecover.log
LOG_MAX=$((5 * 1024 * 1024))

mkdir -p /logs
log() { echo "$(date '+%F %T') [usb-station] $*" | tee -a "$LOG"; }

# Make sure each log exists and belongs to the host user; rotate it first
# if it is over LOG_MAX. Only called while snagrecover isn't running.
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

poller_pid=""
child_pid=""
# cleanup <exit status>
cleanup() {
  trap - EXIT INT TERM
  [ -n "$child_pid" ] && kill "$child_pid" 2>/dev/null || true
  [ -n "$poller_pid" ] && kill "$poller_pid" 2>/dev/null || true
  ip netns delete "$NETNS" 2>/dev/null || true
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

ip netns delete "$NETNS" 2>/dev/null || true
ip netns add "$NETNS"
nsx() { ip netns exec "$NETNS" "$@"; }
nsx ip link set lo up
nsx iptables -t nat -A PREROUTING -p udp --dport 67 -j DNAT --to-destination :9067
nsx iptables -t nat -A PREROUTING -p udp --dport 69 -j DNAT --to-destination :9069
nsx iptables -t nat -A POSTROUTING -p udp --sport 9067 -j MASQUERADE --to-ports 67
nsx iptables -t nat -A POSTROUTING -p udp --sport 9069 -j MASQUERADE --to-ports 69

# Move a gadget interface from the host namespace into ours. Nothing here
# may abort the poller: a gadget can vanish at any moment (the ROM gadget
# goes away when SPL takes over, or the cable is pulled).
grab() {
  local ifname=$1 what=$2 n
  ip link set "$ifname" down 2>/dev/null || true
  # If the move fails the interface is gone or busy; if it is still in
  # the host namespace, the next poll tries again.
  ip link set "$ifname" netns "$NETNS" 2>/dev/null || return 0
  if nsx ip link set "$ifname" up &&
     nsx ip addr add "$SERVER_IP" dev "$ifname" &&
     nsx ip route replace 255.255.255.255 dev "$ifname" &&
     nsx ip route replace "$CLIENT_IP" dev "$ifname"; then
    log "board $what gadget appeared as $ifname, moved into $NETNS"
  else
    log "WARNING: $what gadget $ifname moved into $NETNS, but setting it up failed (unplugged?)"
  fi
  # snagrecover has one fixed IP pair, so a second gadget breaks both boards.
  n=$(nsx ip -o link show 2>/dev/null | grep -vc ': lo:' || true)
  if [ "${n:-0}" -gt 1 ]; then
    log "WARNING: $n boards in USB boot mode at once; only one is supported."
    log "         Unplug all but one; replug the others after it logs RECOVERED."
  fi
}

poll() {
  local uevent ifname product
  # Runs in the background: keep "set -e" from killing it on the first
  # failed command, since the main loop would carry on without it.
  set +e
  while true; do
    for uevent in /sys/class/net/*/device/uevent; do
      [ -e "$uevent" ] || continue
      product=$(sed -n 's/^PRODUCT=//p' "$uevent" 2>/dev/null) || continue
      ifname=${uevent#/sys/class/net/}; ifname=${ifname%%/*}
      case "$product" in
      "$ROMUSB"*) grab "$ifname" ROM ;;
      "$SPLUSB"*) grab "$ifname" SPL ;;
      esac
    done
    sleep 0.1
  done
}
start_poller() {
  poll &
  poller_pid=$!
}
start_poller

log "ready: firmware $YAML, netns $NETNS"
log "connect ONE board in USB boot mode at a time (S2 held, or blank eMMC)"

idle=0
while true; do
  if ! kill -0 "$poller_pid" 2>/dev/null; then
    log "ERROR: gadget poller exited; restarting it"
    start_poller
  fi
  rotate_logs
  out=$(mktemp)
  nsx snagrecover -s am3358 -f "$YAML" --netns "$NETNS" \
    --loglevel info --logfile "$SNAGLOG" >"$out" 2>&1 &
  child_pid=$!
  rc=0; wait "$child_pid" || rc=$?
  child_pid=""
  # tftpy warns about the read-only mount on every run; it only reads.
  sed -i '/tftproot .* is not writable/d' "$out"
  if [ "$rc" -eq 0 ]; then
    log "RECOVERED: recovery U-Boot loaded into RAM, it now fetches netflash.scr"
    idle=0
  elif ! grep -q "Done installing firmware spl" "$out" &&
       grep -q "Timeout waiting for TFTP request" "$out"; then
    # Idle: no board asked for firmware. Say so every ~5 minutes.
    [ $((idle % 10)) -eq 0 ] && log "idle, waiting for a board"
    idle=$((idle + 1))
  elif grep -q "Done installing firmware spl" "$out" &&
       grep -q "Timeout waiting for TFTP request" "$out"; then
    log "FAILED: SPL delivered, but it never asked for U-Boot over USB."
    log "        Check the serial console; an SPL that boots over its RJ45 (CPSW)"
    log "        instead of usb_ether gets netflash.scr from dnsmasq and halts."
    sed 's/^/    /' "$out" >> "$LOG"
    idle=0
  else
    log "snagrecover failed (rc=$rc):"
    sed 's/^/    /' "$out" | tee -a "$LOG"
    idle=0
    sleep 1
  fi
  rm -f "$out"
done
