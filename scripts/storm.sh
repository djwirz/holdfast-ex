#!/usr/bin/env bash
# Holdfast's k6 storm, unchanged, against our nodes, then the invariants over the
# auction's log and the payment fake's record (spec §10). It is a correctness run,
# not a benchmark and not a comparison.
#
#   VUS=30 BIDS_PER_VU=10 ENDS_IN=20 scripts/storm.sh
#
# By default two clustered nodes behind scripts/proxy.exs (NODES=1 for one), and
# Holdfast's shared fake with latency and failures injected.
#
#   CHAOS=kill   kills the node that owns the auction, halfway through
#   CHAOS=split  cuts the two nodes apart for a while, then heals them
#
# With CHAOS the checker alone decides: requests cut off by the harm done are
# reported, and k6's own thresholds can't hold.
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
NODES="${NODES:-2}"
CHAOS="${CHAOS:-none}"
SPLIT_SECONDS="${SPLIT_SECONDS:-6}"
PORT="${PORT:-3000}"
FAKE_PORT="${FAKE_PORT:-4010}"
# Every bidder signs in from one address, and bids faster than a person (spec §9).
export BID_RATE_LIMIT="${BID_RATE_LIMIT:-100000}"
export AUTH_RATE_LIMIT="${AUTH_RATE_LIMIT:-100000}"
STORM=vendor/holdfast/load/storm.ts
OUT=tmp/storm

case "$NODES" in 1 | 2) ;; *) echo "NODES is 1 or 2" >&2; exit 1 ;; esac
case "$CHAOS" in
  none) ;;
  kill | split) [ "$NODES" = 2 ] || { echo "CHAOS needs two nodes" >&2; exit 1; } ;;
  *) echo "CHAOS is none, kill or split" >&2; exit 1 ;;
esac
[ -f "$STORM" ] || { echo "run scripts/fetch-page.sh --no-build first" >&2; exit 1; }
for port in "$PORT" "$((PORT + 1))" "$((PORT + 2))" "$FAKE_PORT"; do
  if curl -s -o /dev/null "http://localhost:$port/"; then
    echo "something is already listening on port $port" >&2
    exit 1
  fi
done

# The script writes its summary to /load/results, so it runs from a copy.
mkdir -p "$OUT/results"
cp "$STORM" "$OUT/storm.ts"

pids=()
trap 'for pid in ${pids[@]+"${pids[@]}"}; do kill "$pid" 2>/dev/null || true; wait "$pid" 2>/dev/null || true; done' EXIT

# The failure mix, written into the run's settings below. The shared fake is one
# service for every node, as Stripe is.
unset STRIPE_SECRET_KEY
export FAKE_PORT
export FAKE_LATENCY_MS="${FAKE_LATENCY_MS:-150-500}"
export FAKE_DECLINE_RATE="${FAKE_DECLINE_RATE:-0.03}"
export FAKE_LOST_RESPONSE_RATE="${FAKE_LOST_RESPONSE_RATE:-0.03}"
export FAKE_SERVER_ERROR_EVERY="${FAKE_SERVER_ERROR_EVERY:-25}"
export FAKE_CANCEL_FAULT_RATE="${FAKE_CANCEL_FAULT_RATE:-0.1}"
# The gate, opened wide: the fake has no rate limit, and this run is about
# correctness. These are the account's numbers, which the nodes share. Set them to
# try it at Stripe's sandbox share (20, 5, 8, 2 and 2).
export STRIPE_ACCOUNT_RATE="${STRIPE_ACCOUNT_RATE:-500}"
export STRIPE_BURST="${STRIPE_BURST:-100}"
export STRIPE_MAX_IN_FLIGHT="${STRIPE_MAX_IN_FLIGHT:-100}"
export STRIPE_RESERVE_TOKENS="${STRIPE_RESERVE_TOKENS:-20}"
export STRIPE_RESERVE_IN_FLIGHT="${STRIPE_RESERVE_IN_FLIGHT:-20}"
scripts/fake.sh > "$OUT/$RUN.fake.log" 2>&1 &
pids+=($!)
export FAKE_PAYMENTS_URL="http://localhost:$FAKE_PORT"
for _ in $(seq 100); do
  curl -sf -o /dev/null "$FAKE_PAYMENTS_URL/healthz" && break
  sleep 0.2
done

mix do compile + ecto.create --quiet + ecto.migrate --quiet

# Distribution stays on this machine, with a cookie of this run's own.
export ERL_EPMD_ADDRESS=127.0.0.1
cookie="storm$(head -c 16 /dev/urandom | od -An -tx1 | tr -d ' \n')"
loopback="-kernel inet_dist_use_interface {127,0,0,1}"
n1="hf1@127.0.0.1"
n2="hf2@127.0.0.1"
export APP_ORIGIN="http://localhost:$PORT"

node_pids=()
start_node() { # name, port
  PORT="$2" elixir --name "$1" --cookie "$cookie" --erl "$loopback" \
    -S mix run --no-compile --no-halt > "$OUT/$RUN.${1%@*}.log" 2>&1 &
  node_pids+=($!)
  pids+=($!)
}

if [ "$NODES" = 1 ]; then
  start_node "$n1" "$PORT"
else
  export CLUSTER_NODES="$n1,$n2"
  start_node "$n1" "$((PORT + 1))"
  start_node "$n2" "$((PORT + 2))"
  elixir scripts/proxy.exs "$PORT" "$((PORT + 1))" "$((PORT + 2))" > "$OUT/$RUN.proxy.log" 2>&1 &
  pids+=($!)
fi

ports=("$PORT")
[ "$NODES" = 1 ] || ports=("$((PORT + 1))" "$((PORT + 2))" "$PORT")
for port in "${ports[@]}"; do
  for _ in $(seq 150); do
    curl -sf -o /dev/null "http://localhost:$port/api/config" && break
    sleep 0.2
  done
  curl -sf -o /dev/null "http://localhost:$port/api/config" || {
    echo "nothing answers on port $port: see $OUT/$RUN.*.log" >&2
    exit 1
  }
done

chaos() {
  elixir --hidden --name "probe$$@127.0.0.1" --cookie "$cookie" --erl "$loopback" \
    scripts/chaos.exs "$@"
}

auction=$(mix holdfast.seed --ends-in "$ENDS_IN" --title "Load storm $RUN" | tail -1)
{
  echo "auction $auction: $VUS bidders x $BIDS_PER_VU bids, ends in ${ENDS_IN}s"
  echo "nodes: $NODES, chaos: $CHAOS"
  echo "payments: shared fake, latency ${FAKE_LATENCY_MS}ms, declines ${FAKE_DECLINE_RATE}, lost responses ${FAKE_LOST_RESPONSE_RATE}, server error every ${FAKE_SERVER_ERROR_EVERY}, cancel faults ${FAKE_CANCEL_FAULT_RATE}"
  echo "gate, for the account: ${STRIPE_ACCOUNT_RATE}/s, burst ${STRIPE_BURST}, in flight ${STRIPE_MAX_IN_FLIGHT}, reserved ${STRIPE_RESERVE_TOKENS} tokens and ${STRIPE_RESERVE_IN_FLIGHT} slots"
} | tee "$OUT/$RUN.settings.txt"

# On Linux the nodes listen only on loopback, so k6 shares the host's network.
# Docker Desktop reaches the host by name instead.
if [ "$(uname)" = "Linux" ]; then
  network=(--network host)
  base="http://localhost:$PORT"
else
  network=(--add-host=host.docker.internal:host-gateway)
  base="http://host.docker.internal:$PORT"
fi

# Halfway through the auction, once bids are flowing.
harm() {
  for _ in $(seq 300); do
    [ "$(curl -s "http://localhost:$PORT/api/auctions/$auction" | grep -c '"currentHigh":{')" = 1 ] && break
    sleep 0.2
  done
  sleep "$((ENDS_IN / 3))"
  owner=$(chaos owner "$n1" "$n2" "$auction")
  case "$CHAOS" in
    kill)
      index=0
      [ "$owner" != "$n2" ] || index=1
      echo "chaos: killing $owner, which owned the auction" | tee -a "$OUT/$RUN.settings.txt"
      kill -9 "${node_pids[$index]}"
      ;;
    split)
      echo "chaos: splitting the nodes for ${SPLIT_SECONDS}s, $owner owning the auction" | tee -a "$OUT/$RUN.settings.txt"
      chaos split "$n1" "$n2"
      sleep "$SPLIT_SECONDS"
      chaos heal "$n1" "$n2" "$cookie"
      echo "chaos: healed" | tee -a "$OUT/$RUN.settings.txt"
      ;;
  esac
}

harm_pid=""
if [ "$CHAOS" != none ]; then
  harm &
  harm_pid=$!
fi

status=0
k6_status=0
docker run --rm "${network[@]}" --user "$(id -u):$(id -g)" \
  -v "$PWD/$OUT:/load" \
  -e BASE="$base" -e ORIGIN="http://localhost:$PORT" \
  -e AUCTION_ID="$auction" -e VUS="$VUS" -e BIDS_PER_VU="$BIDS_PER_VU" -e ENDS_IN="$ENDS_IN" \
  -e RUN="$RUN" \
  "$K6_IMAGE" run --quiet /load/storm.ts || k6_status=$?

if [ -n "$harm_pid" ]; then
  # A run where the harm never happened proves nothing.
  wait "$harm_pid" || { echo "the chaos step failed" >&2; status=1; }
  echo "k6 exit status $k6_status (reported, not counted, with chaos)"
else
  status=$k6_status
fi

mix holdfast.check "$auction" --wait 150 --fake "$FAKE_PAYMENTS_URL" || status=$?

if [ "$NODES" = 2 ]; then
  echo "writers that lost a seq: $(cat "$OUT/$RUN".hf?.log | grep -c '(stop) :conflict' || true)"
  echo "node-down notices: $(cat "$OUT/$RUN".hf?.log | grep -c 'node down' || true)"
fi

echo "results: $OUT/$RUN.*"
exit "$status"
