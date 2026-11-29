#!/usr/bin/env bash
# The real test-mode suite (spec §10), by hand only. Asks for the key without
# showing it unless STRIPE_SECRET_KEY is already set; it is never written down.
# Needs Postgres (docker compose up -d).
set -euo pipefail
cd "$(dirname "$0")/.."

if [ -z "${STRIPE_SECRET_KEY:-}" ]; then
  read -rsp "Stripe test-mode secret key (sk_test_...): " STRIPE_SECRET_KEY
  echo
fi
case "$STRIPE_SECRET_KEY" in
  sk_test_*) ;;
  *) echo "that isn't a test-mode secret key" >&2; exit 1 ;;
esac
export STRIPE_SECRET_KEY

exec mix test --only stripe_live
