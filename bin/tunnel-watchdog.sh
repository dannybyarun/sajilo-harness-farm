#!/bin/bash
# tunnel-watchdog.sh - proactive keeper for every usque tunnel slot.
#
# Probes each slot's local HTTP proxy and repairs only the slot that is dead
# or hung, via `warp-rotate.sh --slot N`. Each slot has its own port, pid
# file, config and log, so repairing one never touches another.
set -u

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
ROOT=${SAJILO_ROOT:-$(dirname "$SCRIPT_DIR")}
STATE=${SAJILO_STATE:-"$ROOT/state"}
LOG="$STATE/watchdog.log"
ROTATOR=${SAJILO_RELAY_ROTATOR:-"$ROOT/bin/warp-rotate.sh"}

SLOTS=${SAJILO_TUNNEL_SLOTS:-1}
if [ -z "${SAJILO_TUNNEL_SLOTS:-}" ] && [ -s "$STATE/tunnel-slots" ]; then
  SLOTS=$(cat "$STATE/tunnel-slots" 2>/dev/null || echo 1)
fi
case "$SLOTS" in ''|*[!0-9]*) SLOTS=1 ;; esac
[ "$SLOTS" -lt 1 ] && SLOTS=1

resolve_base_port() {
  local p=""
  if [ -n "${SAJILO_TUNNEL_PORT:-}" ]; then
    printf '%s' "$SAJILO_TUNNEL_PORT"
    return 0
  fi
  if [ -n "${WARP_PROXY_PORT:-}" ]; then
    printf '%s' "$WARP_PROXY_PORT"
    return 0
  fi
  case "${HTTPS_PROXY:-}" in
    *127.0.0.1:*)
      p="${HTTPS_PROXY##*:}"
      p="${p%%/*}"
      if [ -n "$p" ]; then printf '%s' "$p"; return 0; fi
      ;;
  esac
  if [ -s "$STATE/port" ]; then
    p=$(cat "$STATE/port" 2>/dev/null)
    if [ -n "$p" ]; then printf '%s' "$p"; return 0; fi
  fi
  printf '%s' "40005"
}
BASE_PORT=$(resolve_base_port)
if [ -s "$STATE/port" ]; then
  BASE_PORT=$(cat "$STATE/port" 2>/dev/null || printf '%s' "$BASE_PORT")
fi

slot_pidfile() {
  if [ "$1" -eq 0 ]; then printf '%s' "$STATE/usque.pid"
  else printf '%s' "$STATE/usque-$1.pid"; fi
}
slot_lastfile() {
  if [ "$1" -eq 0 ]; then printf '%s' "$STATE/.watchdog.last"
  else printf '%s' "$STATE/.watchdog.last-$1"; fi
}

probe() {
  local port=$1
  curl -s --max-time 10 -x "http://127.0.0.1:$port" \
    https://www.cloudflare.com/cdn-cgi/trace 2>/dev/null | grep -q '^warp=on'
}

usque_alive() {
  local pidfile=$1 port=$2 d pid argline
  if [ -s "$pidfile" ]; then
    pid=$(cat "$pidfile" 2>/dev/null)
    if [ -n "$pid" ] && [ -d "/proc/$pid" ]; then
      argline=$(tr '\0' ' ' <"/proc/$pid/cmdline" 2>/dev/null) || argline=""
      case "$argline" in
        *"-p $port "*) return 0 ;;
      esac
    fi
  fi
  for d in /proc/[0-9]*; do
    pid=${d#/proc/}
    [ "$(cat "$d/comm" 2>/dev/null)" = "usque" ] || continue
    argline=$(tr '\0' ' ' <"$d/cmdline" 2>/dev/null) || continue
    case "$argline" in
      *"-p $port "*) return 0 ;;
    esac
  done
  return 1
}

if [ ! -f "$ROTATOR" ]; then
  printf 'watchdog: rotator not found at %s\n' "$ROTATOR" >>"$LOG" 2>/dev/null || true
  exit 1
fi

overall=0
for SLOT in $(seq 0 $((SLOTS - 1))); do
  PORT=$((BASE_PORT + SLOT))
  PIDFILE=$(slot_pidfile "$SLOT")
  LAST=$(slot_lastfile "$SLOT")

  if [ -f "$LAST" ]; then
    now=$(date +%s)
    last=$(cat "$LAST" 2>/dev/null || echo 0)
    if [ $((now - last)) -lt 300 ]; then
      continue
    fi
  fi

  if probe "$PORT"; then
    : >>"$LOG" 2>/dev/null || true
    tail -n 299 "$LOG" 2>/dev/null >"$LOG.tmp" && mv "$LOG.tmp" "$LOG" 2>/dev/null || true
    printf 'probe ok slot %s port %s %s\n' "$SLOT" "$PORT" "$(date -u +%FT%TZ)" >>"$LOG" 2>/dev/null || true
    continue
  fi

  if usque_alive "$PIDFILE" "$PORT"; then
    sleep 10
    if probe "$PORT"; then
      printf 'probe slow but ok slot %s %s\n' "$SLOT" "$(date -u +%FT%TZ)" >>"$LOG" 2>/dev/null || true
      continue
    fi
    sleep 15
    if probe "$PORT"; then
      printf 'probe slow, recovered slot %s %s\n' "$SLOT" "$(date -u +%FT%TZ)" >>"$LOG" 2>/dev/null || true
      continue
    fi
    printf 'probe failed 3x with usque alive slot %s %s — treating the tunnel as hung\n' \
      "$SLOT" "$(date -u +%FT%TZ)" >>"$LOG" 2>/dev/null || true
  fi

  date +%s >"$LAST"
  printf '\n--- watchdog: slot %s tunnel down on port %s at %s — repairing ---\n' \
    "$SLOT" "$PORT" "$(date -u +%FT%TZ)" >>"$LOG" 2>/dev/null || true
  bash "$ROTATOR" --restart-only --slot "$SLOT" >>"$LOG" 2>&1
  rc=$?
  if [ "$rc" != "0" ]; then
    printf 'watchdog: slot %s restart-only failed (rc=%s) — rotating to a new identity\n' \
      "$SLOT" "$rc" >>"$LOG" 2>/dev/null || true
    bash "$ROTATOR" --rotate-only --slot "$SLOT" >>"$LOG" 2>&1
    rc=$?
  fi
  printf 'watchdog repair slot %s rc=%s at %s\n' "$SLOT" "$rc" "$(date -u +%FT%TZ)" >>"$LOG" 2>/dev/null || true
  [ "$rc" -eq 0 ] || overall=$rc
done
exit "$overall"
