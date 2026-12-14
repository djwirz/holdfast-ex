#!/usr/bin/env bash
# Checks a deployed node from outside, changing nothing: it signs nobody in and
# places no bid.
#
#   scripts/smoke.sh https://<domain>
#
# API_URL is the node's own address when <domain> is the UI in front of it (ADR
# 0023): the UI forwards only /api/*, so the health check goes to the node.
# ORIGIN is the app's configured origin, if it differs from the address (a local
# image). STREAM_SECONDS=960 also holds one event stream that long and reports
# when it ended, for the host's limit on a request's duration.
set -euo pipefail

base="${1:-${SMOKE_URL:-}}"
[ -n "$base" ] || { echo "usage: scripts/smoke.sh https://<domain>" >&2; exit 2; }
base="${base%/}"
api="${API_URL:-$base}"
api="${api%/}"
origin="${ORIGIN:-$base}"
body=$(mktemp)
headers=$(mktemp)
trap 'rm -f "$body" "$headers"' EXIT
failed=0

pass() { echo "ok    $1"; }
fail() { echo "FAIL  $1" >&2; failed=1; }

# status METHOD PATH [curl args]: the status, with the body and headers kept.
status() {
  local method=$1 path=$2
  shift 2
  curl -s -o "$body" -D "$headers" -w '%{http_code}' --max-time 20 -X "$method" "$@" "$base$path" || echo 000
}

# expect NAME STATUS METHOD PATH [curl args]
expect() {
  local name=$1 want=$2
  shift 2
  local got
  got=$(status "$@")
  if [ "$got" = "$want" ]; then pass "$name"; else fail "$name: wanted $want, got $got"; fi
}

has() { # NAME TEXT: the last body holds TEXT
  if grep -qF -- "$2" "$body"; then pass "$1"; else fail "$1"; fi
}

base=$api expect "health check" 200 GET /healthz
expect "config" 200 GET /api/config
has "GitHub sign-in is offered" '"githubSignIn":true'
has "dev sign-in is off" '"devSignIn":false'
has "a test card is required" '"cardRequired":true'
expect "dev sign-in is refused" 404 POST /api/auth/dev -H "origin: $origin" -d '{"login":"smoke"}'

expect "GitHub sign-in redirects" 302 GET /api/auth/github
if grep -qi '^location: https://github.com/login/oauth/authorize?.*code_challenge_method=S256' "$headers"; then
  pass "to GitHub, with PKCE"
else
  fail "to GitHub, with PKCE"
fi

expect "the page" 200 GET /
has "is the built page" '<div id="root"'
if [ "$api" != "$base" ]; then
  base=$api expect "the node sends page visits on" 302 GET /auctions/smoke
  if grep -qiF "location: $origin/auctions/smoke" "$headers"; then
    pass "to the app's origin"
  else
    fail "to the app's origin"
  fi
fi
expect "unknown API routes are JSON" 404 GET /api/nothing
has "with an error" '"error":"not_found"'

expect "auction list" 200 GET /api/auctions
auction=$(grep -o '{[^{}]*"status":"open"[^{}]*}' "$body" | head -1 | grep -o '"id":"[^"]*"' | cut -d'"' -f4 || true)

if [ -z "$auction" ]; then
  fail "an auction is open"
else
  pass "an auction is open: $auction"
  expect "snapshot" 200 GET "/api/auctions/$auction"
  has "names the next bid" '"minimumNextBid":'

  # A stream never ends by itself, so curl's time limit ends it.
  curl -sN --max-time 5 "$base/api/auctions/$auction/events" > "$body" || true
  has "the event stream opens with a snapshot" 'event: snapshot'

  expect "a bid needs sign-in" 401 POST "/api/auctions/$auction/bids" \
    -H "origin: $origin" -H 'idempotency-key: smoke' -d '{"amount":1000}'
  expect "a foreign origin is refused" 403 POST "/api/auctions/$auction/bids" \
    -H 'origin: https://elsewhere.example' -d '{"amount":1000}'

  if [ -n "${STREAM_SECONDS:-}" ]; then
    started=$(date +%s)
    code=0
    curl -sN --max-time "$STREAM_SECONDS" "$base/api/auctions/$auction/events" > "$body" || code=$?
    echo "note  the stream lasted $(($(date +%s) - started))s of ${STREAM_SECONDS}s (curl $code), with $(grep -c '^: ' "$body" || true) keep-alives"
  fi
fi

exit "$failed"
