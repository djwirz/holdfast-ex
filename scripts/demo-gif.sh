#!/usr/bin/env bash
# Starts a node and Holdfast's shared fake on this machine, opens an auction that
# ends in 40 seconds, and records docs/img/demo.gif with scripts/demo-gif.mjs.
# Needs Postgres (docker compose up -d), scripts/fetch-holdfast.sh run once, and the
# tools named at the top of scripts/demo-gif.mjs. The page is holdfast-web's image in
# front of the node (ADR 0023), which reaches the host as Docker Desktop allows.
set -euo pipefail
cd "$(dirname "$0")/.."

PORT="${PORT:-3000}"
FAKE_PORT="${FAKE_PORT:-4010}"
UI_PORT="${UI_PORT:-8081}"
OUT="${OUT:-docs/img/demo.gif}"
for port in "$PORT" "$FAKE_PORT" "$UI_PORT"; do
  if curl -s -o /dev/null "http://localhost:$port/"; then
    echo "something is already listening on port $port" >&2
    exit 1
  fi
done
mkdir -p tmp/demo-gif

pids=()
cleanup() {
  docker rm -f hfx-demo-ui > /dev/null 2>&1 || true
  for pid in ${pids[@]+"${pids[@]}"}; do kill "$pid" 2>/dev/null || true; wait "$pid" 2>/dev/null || true; done
}
trap cleanup EXIT
scripts/ui-image.sh

unset STRIPE_SECRET_KEY
FAKE_PORT="$FAKE_PORT" FAKE_LATENCY_MS=100-250 FAKE_DECLINE_RATE=0 FAKE_LOST_RESPONSE_RATE=0 \
  FAKE_SERVER_ERROR_EVERY=0 FAKE_CANCEL_FAULT_RATE=0 scripts/fake.sh > tmp/demo-gif/fake.log 2>&1 &
pids+=($!)
for _ in $(seq 100); do
  curl -sf -o /dev/null "http://localhost:$FAKE_PORT/healthz" && break
  sleep 0.2
done

mix do compile + ecto.create --quiet + ecto.migrate --quiet
PORT="$PORT" APP_ORIGIN="http://localhost:$UI_PORT" FAKE_PAYMENTS_URL="http://localhost:$FAKE_PORT" \
  mix run --no-compile --no-halt > tmp/demo-gif/node.log 2>&1 &
pids+=($!)
for _ in $(seq 150); do
  curl -sf -o /dev/null "http://localhost:$PORT/api/config" && break
  sleep 0.2
done

docker run -d --rm --name hfx-demo-ui -p "127.0.0.1:$UI_PORT:8080" \
  --add-host=host.docker.internal:host-gateway \
  -e API_HOST=host.docker.internal -e API_PORT="$PORT" holdfast-web:pinned > /dev/null
for _ in $(seq 100); do
  curl -sf -o /dev/null "http://localhost:$UI_PORT/api/config" && break
  sleep 0.2
done

auction=$(mix holdfast.seed --ends-in 40 --title "A synthetic lamp" | tail -1)
BASE="http://localhost:$UI_PORT" AUCTION="$auction" OUT="$OUT" fnm exec --using 26 node scripts/demo-gif.mjs
