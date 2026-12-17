#!/bin/bash
# tunnel-farm.sh - manage this instance's independent usque tunnel slots.
#
# Slot 0 uses tunnel/config.json, state/usque.pid, state/usque.log and
# TUNNEL_PORT. Slot N>=1 gets tunnel/slot-N/config.json, state/usque-N.pid,
# state/usque-N.log and TUNNEL_PORT+N. Each slot is a separate usque process
# with its own WARP registration, so rotating one never touches another.
set -u

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
ROOT=${SAJILO_ROOT:-$(dirname "$SCRIPT_DIR")}
BIN_DIR="$SCRIPT_DIR"
STATE=${SAJILO_STATE:-"$ROOT/state"}
TUNNEL_DIR="$ROOT/tunnel"
USQUE="$BIN_DIR/usque"
ROTATOR="$BIN_DIR/warp-rotate.sh"
if [ -n "${LOCALAPPDATA:-}" ]; then
  REGISTRY="$LOCALAPPDATA/sajilo/tunnels.json"
else
  REGISTRY="$ROOT/home/.local/share/sajilo/tunnels.json"
fi
BASE_PORT=${SAJILO_TUNNEL_PORT:-40005}
if [ -s "$STATE/port" ]; then
  BASE_PORT=$(cat "$STATE/port" 2>/dev/null || printf '%s' "$BASE_PORT")
fi
SLOTS=${SAJILO_TUNNEL_SLOTS:-1}
if [ -s "$STATE/tunnel-slots" ] && [ -z "${SAJILO_TUNNEL_SLOTS:-}" ]; then
  SLOTS=$(cat "$STATE/tunnel-slots" 2>/dev/null || printf '1')
fi
case "$SLOTS" in ''|*[!0-9]*) SLOTS=1 ;; esac
[ "$SLOTS" -lt 1 ] && SLOTS=1

slot_port() { [ "$1" -eq 0 ] && printf '%s' "$BASE_PORT" || printf '%s' "$((BASE_PORT + $1))"; }
slot_conf() {
  if [ "$1" -eq 0 ]; then printf '%s' "$TUNNEL_DIR/config.json"
  else printf '%s' "$TUNNEL_DIR/slot-$1/config.json"; fi
}
slot_pidfile() {
  if [ "$1" -eq 0 ]; then printf '%s' "$STATE/usque.pid"
  else printf '%s' "$STATE/usque-$1.pid"; fi
}
slot_log() {
  if [ "$1" -eq 0 ]; then printf '%s' "$STATE/usque.log"
  else printf '%s' "$STATE/usque-$1.log"; fi
}

probe() {
  local port=$1
  curl -s --max-time 10 -x "http://127.0.0.1:$port" \
    https://www.cloudflare.com/cdn-cgi/trace 2>/dev/null | grep -q '^warp=on'
}

exit_ip() {
  local port=$1
  curl -s --max-time 10 -x "http://127.0.0.1:$port" \
    https://www.cloudflare.com/cdn-cgi/trace 2>/dev/null |
    sed -n 's/^ip=//p' | head -n 1
}

pid_for_port() {
  local want=$1 d pid argline
  for d in /proc/[0-9]*; do
    pid=${d#/proc/}
    [ "$(cat "$d/comm" 2>/dev/null)" = "usque" ] || continue
    argline=$(tr '\0' ' ' <"$d/cmdline" 2>/dev/null) || continue
    case "$argline" in
      *http-proxy*"-p $want "*) printf '%s\n' "$pid"; return 0 ;;
    esac
  done
  return 1
}

ensure_slot() {
  local s=$1 port conf pidfile log
  port=$(slot_port "$s")
  conf=$(slot_conf "$s")
  pidfile=$(slot_pidfile "$s")
  log=$(slot_log "$s")
  mkdir -p "$(dirname "$conf")" "$STATE" 2>/dev/null || true
  if [ ! -s "$conf" ]; then
    if ! env -u HTTPS_PROXY -u HTTP_PROXY -u https_proxy -u http_proxy \
        -u ALL_PROXY -u all_proxy \
        "$USQUE" register -a -c "$conf" -n "sajilo-slot${s}-$(date +%s)" >>"$log" 2>&1; then
      printf 'tunnel-farm: slot %s registration failed (see %s)\n' "$s" "$log" >&2
      return 1
    fi
  fi
  if probe "$port"; then
    local pid
    pid=$(pid_for_port "$port" || true)
    [ -n "$pid" ] && printf '%s\n' "$pid" >"$pidfile"
    return 0
  fi
  SAJILO_ROOT="$ROOT" SAJILO_STATE="$STATE" SAJILO_TUNNEL_PORT="$BASE_PORT" \
    bash "$ROTATOR" --restart-only --slot "$s" >/dev/null 2>&1 || true
  probe "$port"
}

ensure_all() {
  local s rc=0
  for s in $(seq 0 $((SLOTS - 1))); do
    ensure_slot "$s" || rc=1
  done
  # Two registrations can occasionally land on the same exit IP (one bucket).
  # Rotate the higher slot until every slot has an address of its own.
  local attempt i j pi pj ipi ipj
  for attempt in 1 2 3; do
    local dup=0
    for i in $(seq 0 $((SLOTS - 1))); do
      pi=$(slot_port "$i"); ipi=$(exit_ip "$pi")
      [ -n "$ipi" ] || continue
      for j in $(seq $((i + 1)) $((SLOTS - 1))); do
        pj=$(slot_port "$j"); ipj=$(exit_ip "$pj")
        [ -n "$ipj" ] || continue
        if [ "$ipi" = "$ipj" ]; then
          dup=1
          SAJILO_ROOT="$ROOT" SAJILO_STATE="$STATE" SAJILO_TUNNEL_PORT="$BASE_PORT" \
            bash "$ROTATOR" --rotate-only --slot "$j" >/dev/null 2>&1 || rc=1
        fi
      done
    done
    [ "$dup" -eq 0 ] && break
  done
  write_registry
  return "$rc"
}

write_registry() {
  local s port pidfile pid ip tmp dir
  dir=$(dirname "$REGISTRY")
  mkdir -p "$dir" 2>/dev/null || return 0
  tmp="$REGISTRY.tmp.$$"
  printf '{"tunnels":[' >"$tmp"
  local first=1
  for s in $(seq 0 $((SLOTS - 1))); do
    port=$(slot_port "$s")
    pidfile=$(slot_pidfile "$s")
    pid=$(cat "$pidfile" 2>/dev/null || true)
    ip=$(exit_ip "$port")
    [ "$first" -eq 1 ] || printf ',' >>"$tmp"
    first=0
    printf '{"port":%s,"root":"%s","slot":%s,"pid":%s,"exitIp":"%s"}' \
      "$port" "$ROOT" "$s" "${pid:-0}" "$ip" >>"$tmp"
  done
  printf ']}\n' >>"$tmp"
  mv "$tmp" "$REGISTRY" 2>/dev/null || rm -f "$tmp"
}

show_status() {
  local s port ip pid
  for s in $(seq 0 $((SLOTS - 1))); do
    port=$(slot_port "$s")
    pid=$(cat "$(slot_pidfile "$s")" 2>/dev/null || true)
    ip=$(exit_ip "$port")
    printf 'slot %s: port %s pid %s exit %s\n' "$s" "$port" "${pid:-?}" "${ip:-DOWN}"
  done
}

case "${1:-ensure}" in
  ensure) ensure_all ;;
  status) show_status ;;
  *) printf 'usage: tunnel-farm.sh [ensure|status]\n' >&2; exit 2 ;;
esac
