#!/usr/bin/env bash
# Fires each Grafana alert once, on purpose (spec §8 and §11.6, docs/runbook.md
# "Drills"): local nodes against Holdfast's shared fake, with one fault each,
# exporting to the real stack under DEPLOYMENT_ENVIRONMENT=drill. The alerts email
# the configured address. The deployed node is not touched.
#
#   scripts/drill.sh            all four, at once, one node each
#   scripts/drill.sh capture    one of: orphaned, stale, capture, gate
#
# Waits until Grafana reports each alert Alerting for its own node (up to
# DRILL_WAIT seconds, default 900) and prints one line per drill. Exits 1 if one
# didn't fire.
#
# Needs Postgres (docker compose up -d) and scripts/fetch-page.sh --no-build. It
# reads only OTEL_EXPORTER_OTLP_ENDPOINT and OTEL_EXPORTER_OTLP_HEADERS from
# .env.railway, and GRAFANA_URL and GRAFANA_TOKEN from .env.local, of the main
# checkout (never DATABASE_URL, which is the deployed one), and prints none of
# them. Reads Grafana's alert state only.
set -euo pipefail
cd "$(dirname "$0")/.."

ONLY="${1:-all}"
WAIT="${DRILL_WAIT:-900}"
RUN="drill$(date +%H%M%S)"
OUT=tmp/drill
mkdir -p "$OUT"

# The main checkout holds the env files (git ignores them, so a worktree has none).
main=$(dirname "$(git rev-parse --path-format=absolute --git-common-dir)")
pick() { # FILE NAME: the value of one variable, without sourcing the file
  local line
  line=$(grep -E "^$2=" "$1" | head -1) || true
  line="${line#*=}"
  line="${line%\"}"
  line="${line#\"}"
  printf '%s' "$line"
}
OTEL_EXPORTER_OTLP_ENDPOINT=$(pick "$main/.env.railway" OTEL_EXPORTER_OTLP_ENDPOINT)
OTEL_EXPORTER_OTLP_HEADERS=$(pick "$main/.env.railway" OTEL_EXPORTER_OTLP_HEADERS)
GRAFANA_URL=$(pick "$main/.env.local" GRAFANA_URL)
GRAFANA_TOKEN=$(pick "$main/.env.local" GRAFANA_TOKEN)
for v in OTEL_EXPORTER_OTLP_ENDPOINT OTEL_EXPORTER_OTLP_HEADERS GRAFANA_URL GRAFANA_TOKEN; do
  [ -n "${!v}" ] || { echo "$v is not in the main checkout's env files" >&2; exit 2; }
done
GRAFANA_URL="${GRAFANA_URL%/}"
export OTEL_EXPORTER_OTLP_ENDPOINT OTEL_EXPORTER_OTLP_HEADERS
export DEPLOYMENT_ENVIRONMENT=drill

pids=()
cleanup() { for pid in ${pids[@]+"${pids[@]}"}; do kill "$pid" 2>/dev/null || true; done; }
trap cleanup EXIT

mix do compile + ecto.create --quiet + ecto.migrate --quiet
export ERL_EPMD_ADDRESS=127.0.0.1
cookie="drill$(head -c 16 /dev/urandom | od -An -tx1 | tr -d ' \n')"
loopback="-kernel inet_dist_use_interface {127,0,0,1}"
unset STRIPE_SECRET_KEY CLUSTER_NODES

# start_fake NAME PORT [ENV=VALUE...]
start_fake() {
  local name=$1 port=$2
  shift 2
  env FAKE_PORT="$port" FAKE_LATENCY_MS=20-60 FAKE_DECLINE_RATE=0 FAKE_LOST_RESPONSE_RATE=0 \
    FAKE_SERVER_ERROR_EVERY=0 FAKE_CANCEL_FAULT_RATE=0 "$@" \
    scripts/fake.sh > "$OUT/$RUN.$name.fake.log" 2>&1 &
  fake_pid=$!
  pids+=($fake_pid)
  for _ in $(seq 100); do
    curl -sf -o /dev/null "http://localhost:$port/healthz" && return 0
    sleep 0.2
  done
  echo "$name: the fake didn't start" >&2
  return 1
}

# start_node NAME PORT FAKE_PORT [ENV=VALUE...]: the node's name is its `instance`
start_node() {
  local name=$1 port=$2 fake=$3
  shift 3
  env PORT="$port" APP_ORIGIN="http://localhost:$port" FAKE_PAYMENTS_URL="http://localhost:$fake" \
    BID_RATE_LIMIT=100000 AUTH_RATE_LIMIT=100000 "$@" \
    elixir --name "$name@127.0.0.1" --cookie "$cookie" --erl "$loopback" \
    -S mix run --no-compile --no-halt > "$OUT/$RUN.$name.log" 2>&1 &
  pids+=($!)
  for _ in $(seq 150); do
    curl -sf -o /dev/null "http://localhost:$port/api/config" && return 0
    sleep 0.2
  done
  echo "$name: no answer on $port, see $OUT/$RUN.$name.log" >&2
  return 1
}

# seed SECONDS TITLE: opens an auction in the shared database, prints its id
seed() { mix holdfast.seed --ends-in "$1" --title "$2" | tail -1; }

# signin PORT LOGIN: prints the cookie header to send
signin() {
  curl -si -X POST "http://localhost:$1/api/auth/dev" -H "origin: http://localhost:$1" \
    -d "{\"login\":\"$2\"}" | grep -i '^set-cookie:' | head -1 | sed -E 's/^[^:]*: *//; s/;.*//' | tr -d '\r'
}

# bid PORT AUCTION COOKIE AMOUNT KEY: prints the HTTP status
bid() {
  curl -s -o /dev/null -w '%{http_code}' -X POST "http://localhost:$1/api/auctions/$2/bids" \
    -H "origin: http://localhost:$1" -H "cookie: $3" -H "idempotency-key: $5" -d "{\"amount\":$4}"
}

# -- the four drills: each starts its own fake and node, and causes its fault -----

drill_orphaned() { # the fake refuses every cancel, so an outbid hold is never let go
  start_fake orphaned 4021 FAKE_CANCEL_FAIL=permanent
  start_node drill_orphaned 3121 4021
  local auction ann bob
  auction=$(seed 3600 "Drill: orphaned holds")
  ann=$(signin 3121 ann)
  bob=$(signin 3121 bob)
  bid 3121 "$auction" "$ann" 1000 "$RUN-a1" > /dev/null
  bid 3121 "$auction" "$bob" 1100 "$RUN-b1" > /dev/null
}

drill_stale() { # the fake goes away, so HoldKeeper never gets the provider's list
  start_fake stale 4022
  start_node drill_stale 3122 4022
  kill "$fake_pid"
}

drill_capture() { # the fake refuses every capture, so the winner can't be charged
  start_fake capture 4023 FAKE_CAPTURE_FAIL=permanent
  start_node drill_capture 3123 4023
  local auction ann
  auction=$(seed 15 "Drill: capture")
  ann=$(signin 3123 ann)
  bid 3123 "$auction" "$ann" 1000 "$RUN-a1" > /dev/null
}

drill_gate() { # twenty auctions close together, and their captures queue for one slow slot
  # Safety calls go before bids, so cancels never back up by their own demand
  # (a first version of this drill tried, and the wait stayed under a second). A
  # close does queue them: twenty winners to capture, one provider call at a time,
  # each twenty seconds. The bids are slow for the same reason, so the auctions are
  # long enough for all of them.
  start_fake gate 4024 FAKE_LATENCY_MS=20000-20000
  start_node drill_gate 3124 4024 STRIPE_ACCOUNT_RATE=100 STRIPE_BURST=100 STRIPE_MAX_IN_FLIGHT=1 \
    STRIPE_RESERVE_TOKENS=0 STRIPE_RESERVE_IN_FLIGHT=0
  local ann auction n
  ann=$(signin 3124 ann)
  for n in $(seq 20); do
    auction=$(seed 420 "Drill: gate $n")
    # The status of each goes in a file: a drill whose bids never arrived proves nothing.
    echo "gate bid $n: $(bid 3124 "$auction" "$ann" 1000 "$RUN-g$n")" >> "$OUT/$RUN.bids.log" &
    pids+=($!)
  done
}

# -- Grafana's view ------------------------------------------------------------

# firing TITLE INSTANCE: Grafana says that rule is Alerting for that instance
firing() {
  curl -fsS --max-time 20 -H "authorization: Bearer $GRAFANA_TOKEN" \
    "$GRAFANA_URL/api/prometheus/grafana/api/v1/rules" 2>/dev/null |
    jq -e --arg t "$1" --arg i "$2@127.0.0.1" '
      [.data.groups[].rules[] | select(.name == $t) | .alerts[]?
        | select(.labels.instance == $i and (.state == "Alerting" or .state == "Firing"))]
      | length > 0' > /dev/null
}

# The rule titles (ops/alerts.json), for each drill.
title_of() {
  case "$1" in
    orphaned) echo "Orphaned holds" ;;
    stale) echo "HoldKeeper can't see the holds" ;;
    capture) echo "Capture keeps failing" ;;
    gate) echo "Gate is starving cancels" ;;
    *) return 1 ;;
  esac
}

if [ "$ONLY" = all ]; then drills=(orphaned stale capture gate); else drills=("$ONLY"); fi
for d in "${drills[@]}"; do
  title_of "$d" > /dev/null || { echo "unknown drill $d" >&2; exit 2; }
  echo "$d: starting"
  "drill_$d"
done

# Bash 3.2 (macOS) has no associative arrays: one marker file a drill.
started=$(date +%s)
mark="$OUT/$RUN.fired"
mkdir -p "$mark"
while [ "$(($(date +%s) - started))" -lt "$WAIT" ]; do
  left=0
  for d in "${drills[@]}"; do
    [ ! -f "$mark/$d" ] || continue
    if firing "$(title_of "$d")" "drill_$d"; then
      date -u +%Y-%m-%dT%H:%MZ > "$mark/$d"
      echo "FIRED  $(title_of "$d") (drill_$d) at $(cat "$mark/$d"), $(($(date +%s) - started))s in"
    else
      left=1
    fi
  done
  [ "$left" = 1 ] || break
  sleep 20
done

status=0
for d in "${drills[@]}"; do
  [ -f "$mark/$d" ] || { echo "NOT FIRED  $(title_of "$d") within ${WAIT}s: see $OUT/$RUN.drill_$d.log" >&2; status=1; }
done
exit "$status"
