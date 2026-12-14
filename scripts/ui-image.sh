#!/usr/bin/env bash
# Builds holdfast-web's image at a pinned commit, for the checks that put it in
# front of this node (ADR 0023). A bump is a reviewed change here. The deployed
# UI is not pinned: Railway builds holdfast-web's main.
#
#   scripts/ui-image.sh [tag]    default holdfast-web:pinned. Needs Docker.
set -euo pipefail

REPO=https://github.com/djwirz/holdfast-web.git
COMMIT=f525ff5102f37254e91a8ad350d4537bbfd05108

docker build -q -t "${1:-holdfast-web:pinned}" -f Dockerfile.web "$REPO#$COMMIT" > /dev/null
