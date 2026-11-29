#!/usr/bin/env bash
# Put the Debug cmux DEV app the build fleet built for this head (the build fleet's
# `cmux` recipe, read through compile-checks phase scheme-debug) where the cmux
# scheme compile's own product goes: DERIVED_DATA/Build/Products/Debug/cmux DEV*.app.
# The steps after the compile (app personalities, the crash gate, the dogfood
# artifact) then read it unchanged.
#
#   fleet-scheme-app.sh JOB_ID DERIVED_DATA
#
# Needs vars.CMUX_FLEET_CONTROLLER (CONTROLLER) and an owned runner the controller
# admits (the client is fetched from the controller and checked by sha256, as
# cmux-next-batch.yml does). Exit 0: the app is in place. Anything else: no app;
# the caller compiles on this Mac instead (the logged fallback).
set -euo pipefail
job="${1:?usage: fleet-scheme-app.sh JOB_ID DERIVED_DATA}"
derived_data="${2:?usage: fleet-scheme-app.sh JOB_ID DERIVED_DATA}"
[[ "$job" =~ ^[A-Za-z0-9._:-]+$ ]] || { echo "fleet-scheme-app: bad job id" >&2; exit 2; }
[[ -n "${CONTROLLER:-}" ]] || { echo "fleet-scheme-app: CMUX_FLEET_CONTROLLER is not set" >&2; exit 2; }
work="$(mktemp -d "${TMPDIR:-/tmp}/fleet-scheme-app.XXXXXX")"
trap 'rm -rf -- "$work"' EXIT
mkdir -p "$work/client"
python3 -I "$(dirname "${BASH_SOURCE[0]}")/../../.github/actions/fleet-client/fleet_client_fetch.py" fetch "$work/client" "$CONTROLLER"
CMUX_CI_CONTROLLER="$CONTROLLER" python3 "$work/client/ci-client.py" artifact "$job" "$work/cmux.app.zip"
products="$derived_data/Build/Products/Debug"
rm -rf -- "$products"
mkdir -p "$products"
/usr/bin/ditto -x -k "$work/cmux.app.zip" "$products"
app="$(find "$products" -maxdepth 1 -type d -name 'cmux DEV*.app' -print -quit)"
[[ -d "$app" ]] || { echo "fleet-scheme-app: job $job's zip holds no cmux DEV*.app at its root" >&2; exit 1; }
/usr/bin/codesign --verify --deep --strict "$app"
echo "fleet-scheme-app: $app from build fleet job $job"
