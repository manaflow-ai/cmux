#!/usr/bin/env bash
# Produce and validate the directory handed off by the optional output cache.
set -euo pipefail
scripts/cmux-next/build-web-bundles.sh --force --out-root "$1"
scripts/cmux-next/build-web-bundles.sh --from "$1"
