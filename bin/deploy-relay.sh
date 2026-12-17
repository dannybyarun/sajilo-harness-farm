#!/bin/bash
# deploy-relay.sh - sync this repo's runtime files into an installed instance,
# restart the relay service(s) and verify /relay-health.
#
#   make deploy
#   bin/deploy-relay.sh [--root /path/to/instance] [--no-restart] [--no-verify]
#
# The deployed live resources (live-*.txt and the captured harness-spec.json)
# are left untouched: only code and shipped assets are synced.
set -u

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
REPO_DIR=${SAJILO_REPO_DIR:-$(dirname "$SCRIPT_DIR")}
DEFAULT_ROOT=/data/home/.sajilo
if [ -n "${SAJILO_ROOT:-}" ]; then
  ROOT=$SAJILO_ROOT
elif [ -d "$DEFAULT_ROOT" ]; then
  ROOT=$DEFAULT_ROOT
else
  ROOT="${HOME:-/data/home}/.sajilo"
fi
RESTART=${SAJILO_DEPLOY_RESTART:-1}
VERIFY=${SAJILO_DEPLOY_VERIFY:-1}
SERVICES=${SAJILO_DEPLOY_SERVICES:-"sajilo-harness-relay-standalone sajilo-harness-relay sajilo-harness-usque"}

usage() {
  cat <<'EOF'
usage: deploy-relay.sh [--root PATH] [--no-restart] [--no-verify]
  --root PATH    installed instance root (default: SAJILO_ROOT, /data/home/.sajilo)
  --no-restart   copy files only; do not restart systemd services
  --no-verify    skip the /relay-health check after restarting
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    --root)
      [ $# -ge 2 ] || { echo "deploy: --root requires a path" >&2; exit 2; }
      ROOT=$2
      shift 2
      ;;
    --root=*) ROOT=${1#--root=}; shift ;;
    --no-restart) RESTART=0; shift ;;
    --no-verify) VERIFY=0; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "deploy: unknown argument: $1" >&2; usage >&2; exit 2 ;;
  esac
done

[ -d "$ROOT" ] || { echo "deploy: instance root not found: $ROOT" >&2; exit 1; }
ROOT=$(CDPATH= cd -- "$ROOT" && pwd)
PLUGIN_DIR="$ROOT/home/.config/opencode/plugin"
BIN_DIR="$ROOT/bin"

sync_file() {
  local src=$1 dest=$2 mode=$3 tmp
  [ -f "$src" ] || { echo "deploy: missing source file: $src" >&2; return 1; }
  mkdir -p "$(dirname "$dest")" || return 1
  tmp="${dest}.deploy.$$"
  cp -f "$src" "$tmp" || { rm -f "$tmp"; return 1; }
  chmod "$mode" "$tmp" 2>/dev/null || true
  mv -f "$tmp" "$dest" || { rm -f "$tmp"; return 1; }
}

fail=0
sync_file "$REPO_DIR/plugin/sajilo-relay.ts" "$PLUGIN_DIR/sajilo-relay.ts" 0644 || fail=1
for f in agent-prompt.txt agent-tools.json sajilo-overlay.md title-prompt.txt; do
  sync_file "$REPO_DIR/plugin/resources/$f" "$PLUGIN_DIR/resources/$f" 0644 || fail=1
done
sync_file "$REPO_DIR/sajilo" "$BIN_DIR/sajilo" 0755 || fail=1
for f in sajilo-relay.ts sajilo-doctor.ts; do
  sync_file "$REPO_DIR/bin/$f" "$BIN_DIR/$f" 0644 || fail=1
done
for f in warp-rotate.sh tunnel-watchdog.sh tunnel-farm.sh sajilo-rebrand.sh; do
  sync_file "$REPO_DIR/bin/$f" "$BIN_DIR/$f" 0755 || fail=1
done
[ "$fail" -eq 0 ] || { echo "deploy: sync failed" >&2; exit 1; }
echo "deploy: synced repo files -> $ROOT"

restart_service() {
  local unit=$1
  command -v systemctl >/dev/null 2>&1 || return 0
  if ! systemctl cat "$unit" >/dev/null 2>&1; then
    echo "deploy: service $unit not installed; skipped"
    return 0
  fi
  if [ "$(id -u)" -eq 0 ]; then
    systemctl restart "$unit" || return 1
  elif sudo -n systemctl restart "$unit" 2>/dev/null; then
    :
  else
    systemctl restart "$unit" || return 1
  fi
  echo "deploy: restarted $unit"
}

if [ "$RESTART" = "1" ]; then
  for unit in $SERVICES; do
    restart_service "$unit" || { echo "deploy: failed to restart $unit" >&2; exit 1; }
  done
fi

PORT=""
if [ -f "$ROOT/state/relay.env" ]; then
  PORT=$(sed -n 's/^SAJILO_RELAY_PORT=//p' "$ROOT/state/relay.env" | tail -n 1)
fi
if [ -z "$PORT" ]; then
  PORT=${SAJILO_RELAY_PORT:-43915}
fi

if [ "$VERIFY" = "1" ]; then
  URL="http://127.0.0.1:$PORT/relay-health"
  body=""
  for _ in $(seq 1 40); do
    body=$(curl -fsS -m 3 "$URL" 2>/dev/null) || body=""
    case "$body" in
      *'"ok":true'*)
        echo "deploy: $URL ok"
        exit 0
        ;;
    esac
    sleep 0.5
  done
  echo "deploy: $URL did not report ok:true" >&2
  [ -n "$body" ] && printf '%s\n' "$body" | head -c 500 >&2 && echo >&2
  exit 1
fi
