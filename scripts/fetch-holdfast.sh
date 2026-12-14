#!/usr/bin/env bash
# Fetches Holdfast at the pinned commit, for its shared Stripe fake and its k6
# storm, run as black boxes. Nothing is built and nothing of it is copied into
# this repo: vendor/ is ignored. A bump is a reviewed change here.
set -euo pipefail
cd "$(dirname "$0")/.."

REPO=https://github.com/djwirz/holdfast.git
COMMIT=427109f8813b6f72a7bb0b8bd42b6033bf250756
DIR=vendor/holdfast

if [ ! -d "$DIR/.git" ]; then
  git init -q "$DIR"
  git -C "$DIR" remote add origin "$REPO"
fi
git -C "$DIR" fetch -q --depth 1 origin "$COMMIT"
git -C "$DIR" checkout -q --detach "$COMMIT"
