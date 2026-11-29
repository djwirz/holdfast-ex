#!/usr/bin/env bash
# The real test-mode suite (spec §10), by hand only. The key comes from
# STRIPE_SECRET_KEY, else from .env.local (this checkout's, then the main
# checkout's; git ignores it), else it is asked for without being shown. Only that
# line of the file is read, and the key is never printed.
# Needs Postgres (docker compose up -d).
set -euo pipefail
cd "$(dirname "$0")/.."

if [ -z "${STRIPE_SECRET_KEY:-}" ]; then
  # A worktree comes and goes; the main checkout's file stays.
  main=$(dirname "$(git rev-parse --path-format=absolute --git-common-dir)")
  for file in .env.local "$main/.env.local"; do
    [ -f "$file" ] || continue
    STRIPE_SECRET_KEY=$(sed -nE "s/^(export )?STRIPE_SECRET_KEY=[\"']?([^\"'# ]*).*/\2/p" "$file" | tail -n 1)
    [ -z "$STRIPE_SECRET_KEY" ] || break
  done
fi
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
