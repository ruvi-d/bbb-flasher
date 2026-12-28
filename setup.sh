#!/usr/bin/env bash
# Host-side setup for the BBB flashing LAN, and start/stop of the DHCP+TFTP,
# HTTP and USB station containers. This is the only part that needs root.
#
# Usage:
#   sudo ./setup.sh start <iface>   # static IP, firewall opening, start the containers
#   sudo ./setup.sh stop [iface]    # undo all of it, stop the containers
#   sudo ./setup.sh restart         # stop, then start again on the same iface
#   ./setup.sh status               # show interface, containers, leases, TFTP root, reports
#
# Run ./stage.sh first: start refuses to run with nothing staged. After that,
# stage.sh can be run again at any time, without a restart here.
#
# While started, the USB station loads the recovery U-Boot into any board that
# shows up in USB boot mode. ONLY ONE BOARD AT A TIME: see "Flash boards" in
# README.md. Its logs are usb-station.log and snagrecover.log in
# run/logs/.
#
# <iface> is the NIC of the dedicated flashing LAN (see "ip -br link"); it is
# required, there is no default. stop/restart/status use the interface the
# last start recorded in /run/bbb-flasher.state; give stop an iface if that
# file is gone (e.g. after a reboot).
#
# Nothing here routes or NATs: the flashing LAN stays isolated from the
# host's other networks (no default route or DNS is handed out either).
# Nothing here survives a reboot either (the containers have no restart
# policy): after a host reboot, run start again.

set -euo pipefail

BBB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=bbb-flasher.conf
. "$BBB_DIR/bbb-flasher.conf"
# Used by containers/docker-compose.yml.
export BBB_TFTP_ROOT SNAGBOOT_VERSION BBB_HOST_IP BBB_HTTP_PORT

STATE_FILE="/run/bbb-flasher.state"
RUN_DIR="$BBB_DIR/run"
STATE_DIR="$RUN_DIR/state"
LOG_DIR="$RUN_DIR/logs"
# The user who ran sudo: owner of everything this script and the containers
# leave in the repo, so it can be read and deleted without root.
OWNER="${SUDO_UID:-0}:${SUDO_GID:-0}"
# The http and usb-station containers chown their logs to the same user.
export BBB_UID="${SUDO_UID:-0}" BBB_GID="${SUDO_GID:-0}"

usage() {
  # The comment block at the top of this file, up to the first code line.
  awk 'NR == 1 { next } !/^#/ { exit } { print }' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
}

require_cmds() {
  local cmd missing=()
  for cmd in "$@"; do
    command -v "$cmd" >/dev/null 2>&1 || missing+=("$cmd")
  done
  if [[ ${#missing[@]} -gt 0 ]]; then
    echo "Missing required command(s): ${missing[*]}. See README prerequisites." >&2
    exit 1
  fi
}

require_root() {
  if [[ $EUID -ne 0 ]]; then
    echo "Must run as root: sudo $0 $*" >&2
    exit 1
  fi
}

# stage.sh puts netflash.scr in place after all the files it needs, so its
# presence means a complete stage. The station needs recovery/.
require_staged() {
  local f
  for f in netflash.scr recovery/recovery.yaml; do
    if [[ ! -f "$BBB_TFTP_ROOT/$f" ]]; then
      echo "$BBB_TFTP_ROOT/$f not found: run ./stage.sh <recovery-dir> <flasher-dir> <image> first." >&2
      exit 1
    fi
  done
}

compose() { ( cd "$BBB_DIR/containers" && docker compose "$@" ); }

# Interface recorded by the last start, or empty.
recorded_iface() {
  [[ -f "$STATE_FILE" ]] && sed -n 's/^link_iface=//p' "$STATE_FILE" || true
}

# HTTP port the last start opened, or BBB_HTTP_PORT if none was recorded, so
# stop removes the rule start added even if bbb-flasher.conf changed since.
recorded_http_port() {
  local p=""
  [[ -f "$STATE_FILE" ]] && p="$(sed -n 's/^http_port=//p' "$STATE_FILE")"
  echo "${p:-$BBB_HTTP_PORT}"
}

firewalld_running() {
  command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state >/dev/null 2>&1
}

# INPUT rules for the flashing NIC. Host firewalls (ufw etc.) usually drop
# unsolicited input, which would swallow DHCP (67), TFTP (69) and the
# flasher's HTTP (BBB_HTTP_PORT, passed as $3) requests. TFTP data and SSH
# replies come back as ESTABLISHED via conntrack.
fw_rules() {
  local op=$1 iface=$2 http_port=$3
  local rules=(
    "-i $iface -p udp --dport 67 -j ACCEPT"
    "-i $iface -p udp --dport 69 -j ACCEPT"
    "-i $iface -p tcp --dport $http_port -j ACCEPT"
    "-i $iface -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT"
  )
  local r
  for r in "${rules[@]}"; do
    # shellcheck disable=SC2086
    if [[ $op == add ]]; then
      iptables -C INPUT $r 2>/dev/null || iptables -I INPUT 1 $r
    else
      while iptables -D INPUT $r 2>/dev/null; do :; done
    fi
  done
}

# Dotted netmask for dnsmasq from BBB_PREFIX, so the two can't disagree.
prefix_to_netmask() {
  local p=$1 m
  if ! [[ $p =~ ^[0-9]+$ ]] || (( p < 1 || p > 30 )); then
    echo "BBB_PREFIX must be 1..30, got '$p'" >&2
    exit 1
  fi
  m=$(( (0xffffffff << (32 - p)) & 0xffffffff ))
  echo "$(( m >> 24 & 255 )).$(( m >> 16 & 255 )).$(( m >> 8 & 255 )).$(( m & 255 ))"
}

render_conf() {
  local iface=$1 netmask
  netmask="$(prefix_to_netmask "$BBB_PREFIX")"
  sed -e "s/@IFACE@/${iface}/g" \
      -e "s/@DHCP_START@/${BBB_DHCP_START}/g" \
      -e "s/@DHCP_END@/${BBB_DHCP_END}/g" \
      -e "s/@NETMASK@/${netmask}/g" \
      "$BBB_DIR/containers/dhcp-tftp/dnsmasq.conf.in" > "$STATE_DIR/dnsmasq.conf"
}

# Hand runtime files back to the invoking user. dnsmasq runs as root in its
# container and rewrites the lease file, so this runs on start and on stop.
give_back() {
  [[ -n "${SUDO_UID:-}" ]] || return 0
  chown -R "$OWNER" "$@" 2>/dev/null || true
}

# "compose up -d" succeeds even if a container exits right away, for example
# because its port is taken. Give them a moment, then check that all still run.
check_containers() {
  local running service failed=()
  sleep 3
  running="$(compose ps --status running --services)"
  for service in dhcp-tftp http usb-station; do
    grep -qx "$service" <<< "$running" || failed+=("$service")
  done
  [[ ${#failed[@]} -gt 0 ]] || return 0
  for service in "${failed[@]}"; do
    echo "ERROR: the $service container isn't running. Its last output:" >&2
    compose logs --no-log-prefix --tail 10 "$service" >&2 || true
  done
  echo "Fix that, then run: sudo $0 restart   (or undo everything: sudo $0 stop)" >&2
  exit 1
}

start() {
  if [[ -z "${1:-}" ]]; then
    echo "Missing interface: sudo $0 start <iface>   (the flashing LAN NIC, see 'ip -br link')" >&2
    exit 1
  fi
  require_root start
  require_cmds ip iptables sed docker
  docker compose version >/dev/null 2>&1 || { echo "'docker compose' (v2) not found." >&2; exit 1; }
  prefix_to_netmask "$BBB_PREFIX" >/dev/null   # validate before touching the NIC
  if ! [[ $BBB_HTTP_PORT =~ ^[0-9]+$ ]] || (( BBB_HTTP_PORT < 1 || BBB_HTTP_PORT > 65535 )); then
    echo "BBB_HTTP_PORT must be 1..65535, got '$BBB_HTTP_PORT'" >&2
    exit 1
  fi

  if [[ -f "$STATE_FILE" ]]; then
    echo "Already running ($STATE_FILE exists). Run '$0 stop' first, or '$0 restart'." >&2
    exit 1
  fi

  local iface="$1"
  if ! ip link show "$iface" >/dev/null 2>&1; then
    echo "Interface '$iface' not found." >&2
    exit 1
  fi
  # Refuse the uplink: DHCP on the office network would be a very bad day.
  if ip route show default | grep -qw "dev $iface"; then
    echo "Interface '$iface' carries the default route; refusing to serve DHCP on it." >&2
    exit 1
  fi
  require_staged

  # Before touching the host, so that a failed build leaves nothing to undo.
  echo "Building the container images (the first time takes a while)..."
  compose build

  echo "Flashing LAN on '$iface': ${BBB_HOST_IP}/${BBB_PREFIX}, DHCP ${BBB_DHCP_START}-${BBB_DHCP_END}, HTTP port ${BBB_HTTP_PORT}"
  printf 'link_iface=%s\nhttp_port=%s\n' "$iface" "$BBB_HTTP_PORT" > "$STATE_FILE"

  # Keep NetworkManager from running a DHCP client on it or dropping our IP.
  if command -v nmcli >/dev/null 2>&1; then
    nmcli device set "$iface" managed no 2>/dev/null || true
  fi
  ip addr replace "${BBB_HOST_IP}/${BBB_PREFIX}" dev "$iface"
  ip link set "$iface" up

  fw_rules add "$iface" "$BBB_HTTP_PORT"

  # firewalld keeps its own nftables table, where the iptables ACCEPTs above
  # don't help; move the NIC into the trusted zone for this session only.
  if firewalld_running; then
    local prev_zone
    prev_zone="$(firewall-cmd --get-zone-of-interface="$iface" 2>/dev/null || true)"
    echo "prev_fw_zone=${prev_zone}" >> "$STATE_FILE"
    firewall-cmd --zone=trusted --change-interface="$iface" >/dev/null
  fi

  # Directories the containers bind-mount. stage.sh made the TFTP root.
  mkdir -p "$STATE_DIR" "$LOG_DIR"
  render_conf "$iface"
  give_back "$STATE_DIR" "$LOG_DIR"
  # The mkdir above may have made run/ too; stage.sh must be able to write there.
  [[ -z "${SUDO_UID:-}" ]] || chown "$OWNER" "$RUN_DIR"

  echo "Starting the DHCP/TFTP, HTTP and USB station containers..."
  compose up -d
  check_containers

  echo "Done. Connect ONE board in USB boot mode at a time. Follow the logs with:"
  echo "  docker logs -f bbb-flasher-usb-station   (USB recovery)"
  echo "  docker logs -f bbb-flasher-dhcp-tftp     (DHCP/TFTP)"
  echo "  docker logs -f bbb-flasher-http          (flasher downloads and results)"
}

stop() {
  require_root stop
  local iface="${1:-}"
  if [[ -z "$iface" ]]; then
    iface="$(recorded_iface)"
  fi

  echo "Stopping containers..."
  compose down || true
  give_back "$STATE_DIR" "$LOG_DIR"

  if [[ -z "$iface" ]]; then
    echo "No interface recorded in $STATE_FILE and none given: containers stopped," >&2
    echo "but the IP and firewall rules were left alone. Run: sudo $0 stop <iface>" >&2
    exit 1
  fi

  fw_rules del "$iface" "$(recorded_http_port)"
  if firewalld_running && [[ -f "$STATE_FILE" ]] && grep -q '^prev_fw_zone=' "$STATE_FILE"; then
    local prev_zone
    prev_zone="$(sed -n 's/^prev_fw_zone=//p' "$STATE_FILE")"
    if [[ -n "$prev_zone" ]]; then
      firewall-cmd --zone="$prev_zone" --change-interface="$iface" >/dev/null 2>&1 || true
    else
      firewall-cmd --zone=trusted --remove-interface="$iface" >/dev/null 2>&1 || true
    fi
  fi

  ip addr del "${BBB_HOST_IP}/${BBB_PREFIX}" dev "$iface" 2>/dev/null || true
  if command -v nmcli >/dev/null 2>&1; then
    nmcli device set "$iface" managed yes 2>/dev/null || true
  fi
  rm -f "$STATE_FILE"
  echo "Done."
}

status() {
  local iface
  iface="$(recorded_iface)"
  echo "== interface"
  if [[ -n "$iface" ]]; then
    ip -br addr show "$iface" 2>/dev/null || echo "$iface: not present"
  else
    echo "(not started: no $STATE_FILE)"
  fi
  echo "== containers"
  docker ps -a --filter name=bbb-flasher- --format '{{.Names}}\t{{.Status}}' || true
  echo "== DHCP leases (expiry mac ip host)"
  cat "$STATE_DIR/dnsmasq.leases" 2>/dev/null | awk '{print $1, $2, $3, $4}' || true
  echo "== TFTP/HTTP root $BBB_TFTP_ROOT (HTTP on ${BBB_HOST_IP}:$(recorded_http_port))"
  ls -la "$BBB_TFTP_ROOT" "$BBB_TFTP_ROOT/recovery" "$BBB_TFTP_ROOT/flasher" 2>/dev/null || echo "(missing)"
  echo "== last flash reports ($LOG_DIR/flash-reports.log)"
  tail -n 10 "$LOG_DIR/flash-reports.log" 2>/dev/null || echo "(none yet)"
}

restart() {
  require_root restart
  local iface
  iface="$(recorded_iface)"
  if [[ -z "$iface" ]]; then
    echo "Not started (no $STATE_FILE); use: sudo $0 start <iface>" >&2
    exit 1
  fi
  require_staged   # start checks it too, but by then everything is stopped
  stop "$iface"
  start "$iface"
}

case "${1:-}" in
  -h|--help) usage ;;
  start) start "${2:-}" ;;
  stop) stop "${2:-}" ;;
  restart) restart ;;
  status) status ;;
  *) usage >&2; exit 1 ;;
esac
