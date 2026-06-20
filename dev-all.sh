#!/usr/bin/env bash
#
# dev-all.sh — bring the Ghostless backend + frontend up to date and run both,
#              then launch the mobile app on a simulator.
#
# Phases:
#   0. kill any stale dev processes and free the dev ports   (always)
#   1. git pull (both repos)            — skip with --no-pull
#   2. npm install (both repos)         — skip with --no-install
#   3. docker compose up infra          — Redis + Redpanda (Kafka)
#   4. prisma generate + migrate
#   5. create Kafka topics
#   6. start backend (6 services) in the background, wait until healthy
#   7. launch the mobile app (foreground). Ctrl-C tears everything down.
#
# Mobile target (phase 7), pick one:
#   (default)   iOS simulator      — npx expo run:ios
#   --android   Android emulator   — npx expo run:android
#   --metro     Metro only (scan the QR yourself; add --tunnel for off-LAN devices)
#   --web       Web build in the browser
#
# Other flags: --no-pull  --no-install  --tunnel (only with --metro)  -h/--help
# Override the frontend location with FRONTEND_DIR=...
#
set -euo pipefail

# ── Paths ────────────────────────────────────────────────────────────────────
BACKEND_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FRONTEND_DIR="${FRONTEND_DIR:-$(cd "$BACKEND_DIR/.." && pwd)/Ghostless-Frontend}"
BACKEND_LOG="${TMPDIR:-/tmp}/ghostless-backend.log"
DEV_PORTS="9000 3000 3001 3002 3003 3004 3005"

# ── Flags ────────────────────────────────────────────────────────────────────
DO_PULL=1
DO_INSTALL=1
MOBILE_TARGET="ios"   # ios | android | metro | web
USE_TUNNEL=0
for arg in "$@"; do
  case "$arg" in
    --no-pull)    DO_PULL=0 ;;
    --no-install) DO_INSTALL=0 ;;
    --android)    MOBILE_TARGET="android" ;;
    --metro)      MOBILE_TARGET="metro" ;;
    --web)        MOBILE_TARGET="web" ;;
    --ios)        MOBILE_TARGET="ios" ;;
    --tunnel)     USE_TUNNEL=1 ;;
    -h|--help)    grep '^#' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "Unknown flag: $arg" >&2; exit 1 ;;
  esac
done

# ── Pretty logging ───────────────────────────────────────────────────────────
say() { printf '\n\033[1;36m▶ %s\033[0m\n' "$*"; }
die() { printf '\n\033[1;31m✗ %s\033[0m\n' "$*" >&2; exit 1; }

# ── Kill stale dev processes and free the ports (idempotent) ─────────────────
kill_dev_processes() {
  for pat in 'expo start' 'expo run' 'nest start' 'concurrently' 'react-native' 'metro'; do
    pkill -9 -f "$pat" 2>/dev/null || true
  done
  for port in $DEV_PORTS; do
    local pid
    pid="$(lsof -nP -tiTCP:"$port" -sTCP:LISTEN 2>/dev/null || true)"
    [ -n "$pid" ] && kill -9 $pid 2>/dev/null || true
  done
}

# ── Cleanup on exit: stop the backend we started ─────────────────────────────
cleanup() {
  say "Shutting down backend + dev processes…"
  kill_dev_processes
}
trap cleanup EXIT INT TERM

# ── Wait until a URL responds (or time out) ──────────────────────────────────
wait_for_url() {
  local url="$1" tries="${2:-60}" i
  for i in $(seq 1 "$tries"); do
    curl -sf -m 3 "$url" >/dev/null 2>&1 && return 0
    sleep 2
  done
  return 1
}

# ── Pre-flight ───────────────────────────────────────────────────────────────
[ -d "$FRONTEND_DIR" ] || die "Frontend not found at $FRONTEND_DIR (set FRONTEND_DIR=...)"
[ -f "$BACKEND_DIR/.env" ] || die "Missing $BACKEND_DIR/.env (copy .env.example and fill it in)"
command -v docker >/dev/null || die "docker is required (for Redis + Redpanda)"
docker info >/dev/null 2>&1 || die "Docker daemon is not running"

# ── 0. Clean slate ───────────────────────────────────────────────────────────
say "Stopping any previous dev run and freeing ports ($DEV_PORTS)"
kill_dev_processes
sleep 1

# ── 1. Pull latest ───────────────────────────────────────────────────────────
if [ "$DO_PULL" = 1 ]; then
  for dir in "$BACKEND_DIR" "$FRONTEND_DIR"; do
    say "git pull — $(basename "$dir")"
    git -C "$dir" pull --ff-only || echo "  (skipped: not fast-forwardable — local changes or diverged)"
  done
fi

# ── 2. Install deps ──────────────────────────────────────────────────────────
if [ "$DO_INSTALL" = 1 ]; then
  say "npm install — backend";  (cd "$BACKEND_DIR"  && npm install)
  say "npm install — frontend"; (cd "$FRONTEND_DIR" && npm install)
fi

# ── 3. Infrastructure (Redis + Redpanda) ─────────────────────────────────────
say "Starting infra (Redis + Redpanda) via docker compose"
(cd "$BACKEND_DIR" && docker compose up -d)

say "Waiting for Redpanda to be healthy"
for i in $(seq 1 30); do
  if (cd "$BACKEND_DIR" && docker compose exec -T redpanda rpk cluster health 2>/dev/null | grep -q 'Healthy:.*true'); then
    echo "  Redpanda is healthy."; break
  fi
  [ "$i" = 30 ] && die "Redpanda did not become healthy in time"
  sleep 2
done

# ── 4. Prisma: generate client + apply migrations ────────────────────────────
say "Prisma generate + migrate deploy"
(cd "$BACKEND_DIR" && npx prisma generate && npx prisma migrate deploy) \
  || die "Prisma failed — is DATABASE_URL reachable? (Supabase direct connection is IPv6-only.)"

# ── 5. Kafka topics ──────────────────────────────────────────────────────────
say "Ensuring Kafka topics exist"
(cd "$BACKEND_DIR" && npm run kafka:topics)

# ── 6. Backend (6 services) in the background ────────────────────────────────
say "Starting backend (6 services). Logs → $BACKEND_LOG"
(cd "$BACKEND_DIR" && npm run start:dev) >"$BACKEND_LOG" 2>&1 &

say "Waiting for the API gateway to report healthy (http://localhost:3000/health)"
if wait_for_url "http://localhost:3000/health" 60; then
  echo "  Backend is up."
else
  echo "  --- last 40 backend log lines ---"; tail -40 "$BACKEND_LOG" || true
  die "Backend did not become healthy — see $BACKEND_LOG"
fi

# ── 7. Launch the mobile app (foreground) ────────────────────────────────────
cd "$FRONTEND_DIR"
case "$MOBILE_TARGET" in
  ios)
    say "Launching the app on the iOS simulator (first build can take a few minutes)…"
    npx expo run:ios --port 9000
    ;;
  android)
    say "Launching the app on the Android emulator (first build can take a few minutes)…"
    npx expo run:android --port 9000
    ;;
  web)
    say "Starting the app in the browser…"
    npx expo start --port 9000 --web
    ;;
  metro)
    if [ "$USE_TUNNEL" = 1 ]; then
      say "Starting Metro (tunnel). Scan the QR with a dev build."
      npx expo start --port 9000 --tunnel
    else
      say "Starting Metro (LAN). Scan the QR with a dev build, or press i / a."
      npx expo start --port 9000
    fi
    ;;
esac
