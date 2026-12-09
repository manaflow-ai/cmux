#!/usr/bin/env bash
# Time first transcript paint on a fresh copy of a published NIGHTLY.
# cmux-ci run --class isolated --display --key workspace-open-nightly \
#   --script scripts/measure/workspace-open-nightly.sh --ref HARNESS_SHA --arg=build=VERSION \
#   --artifact artifacts/workspace-open-nightly.json --timeout 3600
set -euo pipefail
cd "$(dirname "$0")/../.."

args=()
for arg in "$@"; do
  case "$arg" in
    build=*|artifact=*|app-zip=*|sha256=*|source=*|pairs=*|rows=*|timeout=*|workspace-fill=*|registry-fill=*|streaming=*) args+=("--$arg") ;;
    relaunch|cold-peer|native-frame) args+=("--$arg") ;;
    *) printf 'Unknown argument %s\n' "$arg" >&2; exit 2 ;;
  esac
done
exec python3 scripts/measure/workspace-open-nightly.py artifacts/workspace-open-nightly.json ${args[@]+"${args[@]}"}
