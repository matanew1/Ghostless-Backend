#!/usr/bin/env bash
#
# dev-all.sh — bring the Ghostless backend + frontend up to date and run both.
#
# Phases:
#   1. git pull (both repos)           — skip with --no-pull
#   2. npm install (both repos)        — skip with --no-install
#   3. docker compose up infra         — Redis + Redpanda (Kafka)
#   4. prisma generate + migrate       — schema in sync with the DB
#   5. create Kafka topics
#   6. run backend (6 services) + frontend (Expo) together via concurrently
#
# Ctrl-C stops everything. Override the frontend location with FRONTEND_DIR=...
#
set -euo pipefail

# ── Paths ────────────────────────────────────────────────────────────────────
BACKEND_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FRONTEND_DIR="${FRONTEND_DIR:-$(cd "$BACKEND_DIR/.." && pwd)/Ghostless-Frontend}"

# ── Flags ────────────────────────────────────────────────────────────────────
DO_PULL=1
DO_INSTALL=1
for arg in "$@"; do
  case "$arg" in
    --no-pull)    DO_PULL=0 ;;
    --no-install) DO_INSTALL=0 ;;
    -h|--help)
      grep '^#' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "Unknown flag: $arg" >&2; exit 1 ;;
  esac
done

# ── Pretty logging ───────────────────────────────────────────────────────────
say() { printf '\n\033[1;36m▶ %s\033[0m\n' "$*"; }
die() { printf '\n\033[1;31m✗ %s\033[0m\n' "$*" >&2; exit 1; }

# ── Pre-flight ───────────────────────────────────────────────────────────────
[ -d "$FRONTEND_DIR" ] || die "Frontend not found at $FRONTEND_DIR (set FRONTEND_DIR=...)"
[ -f "$BACKEND_DIR/.env" ] || die "Missing $BACKEND_DIR/.env (copy .env.example and fill it in)"
command -v docker >/dev/null || die "docker is required (for Redis + Redpanda)"
docker info >/dev/null 2>&1 || die "Docker daemon is not running"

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
(cd "$BACKEND_DIR" && npx prisma generate && npx prisma migrate deploy)

# ── 5. Kafka topics ──────────────────────────────────────────────────────────
say "Ensuring Kafka topics exist"
(cd "$BACKEND_DIR" && npm run kafka:topics)

# ── 6. Run both ──────────────────────────────────────────────────────────────
say "Starting backend (6 services) + frontend (Expo). Ctrl-C stops both."
cd "$BACKEND_DIR"
exec npx concurrently \
  --names "backend,frontend" \
  --prefix-colors "blue,magenta" \
  --kill-others \
  "cd '$BACKEND_DIR'  && npm run start:dev" \
  "cd '$FRONTEND_DIR' && npm run dev"
