#!/usr/bin/env bash
# nightly-next-prebuild: pack the unsigned app for nightly-next-one's take step.
set -euo pipefail
exec python3 scripts/ci/nightly_prebuild.py pack
