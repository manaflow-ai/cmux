#!/usr/bin/env bash
# nightly-next-prebuild: skip the whole job (LEFT_SLOT=1) when nightly-next-one already passed its take step.
set -euo pipefail
exec python3 scripts/ci/nightly_prebuild.py gate
