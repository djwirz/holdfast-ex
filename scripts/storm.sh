#!/usr/bin/env bash
# Holdfast's k6 storm, unchanged, against one node of ours, then the invariants
# over the auction's log (spec §10). It is a correctness run, not a benchmark and
# not a comparison.
#
#   VUS=30 BIDS_PER_VU=10 ENDS_IN=20 scripts/storm.sh
#
# Payments are Holdfast's shared fake with latency and failures injected, and the
# checker also reads the fake's record. PAYMENTS=memory uses the in-memory adapter.
#
# Needs Postgres (docker compose up -d), Docker, and scripts/fetch-page.sh
# --no-build run once.
set -euo pipefail
cd "$(dirname "$0")/.."

# k6 2.4.0
K6_IMAGE="grafana/k6@sha256:d41bb79cd8de5a7ad619b53570e3712633e8bff0937010a5c6c57a4747e7a276"
VUS="${VUS:-30}"
BIDS_PER_VU="${BIDS_PER_VU:-10}"
ENDS_IN="${ENDS_IN:-20}"
RUN="${RUN:-$(date +%Y%m%d-%H%M%S)}"
PAYMENTS="${PAYMENTS:-fake}"
export PORT="${PORT:-3000}"
# Every bidder signs in from one address, and bids faster than a person (spec §9).
export BID_RATE_LIMIT="${BID_RATE_LIMIT:-100000}"
export AUTH_RATE_LIMIT="${AUTH_RATE_LIMIT:-100000}"
STORM=vendor/holdfast/load/storm.ts
OUT=tmp/storm

[ -f "$STORM" ] || { echo "run scripts/fetch-page.sh --no-build first" >&2; exit 1; }
if curl -s -o /dev/null "http://localhost:$PORT/api/config"; then
  echo "something is already listening on port $PORT" >&2
  exit 1
fi

# The script writes its summary to /load/results, so it runs from a copy.
mkdir -p "$OUT/results"
cp "$STORM" "$OUT/storm.ts"

pids=()
trap 'for pid in ${pids[@]+"${pids[@]}"}; do kill "$pid" 2>/dev/null; wait "$pid" 2>/dev/null || true; done' EXIT

unset STRIPE_SECRET_KEY FAKE_PAYMENTS_URL
check_args=()
case "$PAYMENTS" in
  fake)
    # The failure mix, written into the run's log below.
    export FAKE_PORT="${FAKE_PORT:-4010}"
    export FAKE_LATENCY_MS="${FAKE_LATENCY_MS:-150-500}"
    export FAKE_DECLINE_RATE="${FAKE_DECLINE_RATE:-0.03}"
    export FAKE_LOST_RESPONSE_RATE="${FAKE_LOST_RESPONSE_RATE:-0.03}"
    export FAKE_SERVER_ERROR_EVERY="${FAKE_SERVER_ERROR_EVERY:-25}"
    export FAKE_CANCEL_FAULT_RATE="${FAKE_CANCEL_FAULT_RATE:-0.1}"
    # The gate, opened wide: the fake has no rate limit, and this run is about
    # correctness. Set these to try it at Stripe's sandbox share (20 a second).
    export STRIPE_ACCOUNT_RATE="${STRIPE_ACCOUNT_RATE:-500}"
    export STRIPE_BURST="${STRIPE_BURST:-100}"
    export STRIPE_MAX_IN_FLIGHT="${STRIPE_MAX_IN_FLIGHT:-100}"
    export STRIPE_RESERVE_TOKENS="${STRIPE_RESERVE_TOKENS:-20}"
    export STRIPE_RESERVE_IN_FLIGHT="${STRIPE_RESERVE_IN_FLIGHT:-20}"
    if curl -s -o /dev/null "http://localhost:$FAKE_PORT/healthz"; then
      echo "something is already listening on port $FAKE_PORT" >&2
      exit 1
    fi
    scripts/fake.sh > "$OUT/$RUN.fake.log" 2>&1 &
    pids+=($!)
    export FAKE_PAYMENTS_URL="http://localhost:$FAKE_PORT"
    check_args=(--fake "$FAKE_PAYMENTS_URL")
    for _ in $(seq 100); do
      curl -sf -o /dev/null "$FAKE_PAYMENTS_URL/healthz" && break
      sleep 0.2
    done
    settings="payments: shared fake, latency ${FAKE_LATENCY_MS}ms, declines ${FAKE_DECLINE_RATE}, lost responses ${FAKE_LOST_RESPONSE_RATE}, server error every ${FAKE_SERVER_ERROR_EVERY}, cancel faults ${FAKE_CANCEL_FAULT_RATE}
gate: ${STRIPE_ACCOUNT_RATE}/s, burst ${STRIPE_BURST}, in flight ${STRIPE_MAX_IN_FLIGHT}, reserved ${STRIPE_RESERVE_TOKENS} tokens and ${STRIPE_RESERVE_IN_FLIGHT} slots"
    ;;
  memory) settings="payments: in-memory, no added latency or faults" ;;
  *) echo "PAYMENTS is fake or memory" >&2; exit 1 ;;
esac

mix do compile + ecto.create --quiet + ecto.migrate --quiet
mix run --no-halt > "$OUT/$RUN.node.log" 2>&1 &
pids+=($!)
for _ in $(seq 100); do
  curl -s -o /dev/null "http://localhost:$PORT/api/config" && break
  sleep 0.2
done

auction=$(mix holdfast.seed --ends-in "$ENDS_IN" --title "Load storm $RUN" | tail -1)
{
  echo "auction $auction: $VUS bidders x $BIDS_PER_VU bids, ends in ${ENDS_IN}s"
  echo "$settings"
} | tee "$OUT/$RUN.settings.txt"

# On Linux the node listens only on loopback, so k6 shares the host's network.
# Docker Desktop reaches the host by name instead.
if [ "$(uname)" = "Linux" ]; then
  network=(--network host)
  base="http://localhost:$PORT"
else
  network=(--add-host=host.docker.internal:host-gateway)
  base="http://host.docker.internal:$PORT"
fi

status=0
docker run --rm "${network[@]}" --user "$(id -u):$(id -g)" \
  -v "$PWD/$OUT:/load" \
  -e BASE="$base" -e ORIGIN="http://localhost:$PORT" \
  -e AUCTION_ID="$auction" -e VUS="$VUS" -e BIDS_PER_VU="$BIDS_PER_VU" -e ENDS_IN="$ENDS_IN" \
  -e RUN="$RUN" \
  "$K6_IMAGE" run --quiet /load/storm.ts || status=$?

mix holdfast.check "$auction" --wait 150 ${check_args[@]+"${check_args[@]}"} || status=$?

echo "results: $OUT/$RUN.*"
exit "$status"
