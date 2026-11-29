#!/usr/bin/env bash
# Holdfast's shared Stripe fake from the pinned commit, as is (spec §10). Point a
# node at it with FAKE_PAYMENTS_URL=http://localhost:4010. Its FAKE_* settings
# (latency, declines, lost responses, server errors, cancel faults) pass through.
#
# Needs Node 26 or later (or fnm with it) and scripts/fetch-page.sh --no-build.
set -euo pipefail
cd "$(dirname "$0")/.."

SCRIPT=vendor/holdfast/server/src/payments/fake-server.ts
[ -f "$SCRIPT" ] || { echo "run scripts/fetch-page.sh --no-build first" >&2; exit 1; }

NODE=node
# `fnm exec` would stay as the parent, and killing it would leave Node running. So
# ask it where Node 26 is, and become that.
node -e 'process.exit(Number(process.versions.node.split(".")[0]) >= 26 ? 0 : 1)' 2>/dev/null ||
  NODE=$(fnm exec --using 26 node -p process.execPath)
exec "$NODE" "$SCRIPT"
