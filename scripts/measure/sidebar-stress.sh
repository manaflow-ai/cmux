#!/usr/bin/env bash
# Sidebar stress at 1x and at scale, customization included, on a fleet Mac: builds a tagged cmux-next app (bench
# config: Release optimization with the debug.* control commands kept) at this checkout, then runs
# scripts/cmux-next/sidebar-stress-profiles.py against it (sidebar-stress-bench.py once per profile, each a fresh
# launch: 1x = 20 workspaces in 1 group with 1, 10, 50 custom sections; scale = 500 workspaces in 50 groups with 50).
# Writes sidebar-stress.json (every profile's results, no traces) in the checkout for --artifact.
# This unlisted measure script runs at a reviewed commit on feat-cmux-next or main. For a prebuilt
# Release app with bench hooks, the reviewed harness ref and app build SHA are independent:
#   cmux-ci run --class light --display --script scripts/measure/sidebar-stress.sh --ref <harness-sha> \
#     --arg=artifact-job=<job> --arg=build=<app-sha> --artifact sidebar-stress.json
# To build from the harness checkout, use the build-first route. At a PR head use
# split-spring.sh --arg=--suite=sidebar-stress (same driver):
#   cmux-ci run --class exclusive --label measure --measurement --display --script scripts/measure/sidebar-stress.sh \
#     --ref <sha> --artifact sidebar-stress.json [--arg=--profiles=1x,scale] [--arg=--no-trace]
set -euo pipefail
cd "$(git rev-parse --show-toplevel)"
source scripts/measure/remove-scratch.sh
tag="sbstress"
reload_config=() bench_args=() artifact_job="" build=""
for arg in "$@"; do
  case "$arg" in
    --config=*) reload_config=(--config "${arg#--config=}") ;;
    artifact-job=*)
      artifact_job="${arg#artifact-job=}"
      [[ "$artifact_job" =~ ^[0-9a-f]{24}$ ]] || { echo "sidebar-stress: artifact-job= takes a full job ID" >&2; exit 2; }
      ;;
    build=*)
      build="${arg#build=}"
      [[ "$build" =~ ^[0-9a-f]{40}$ ]] || { echo "sidebar-stress: build= takes a full commit SHA" >&2; exit 2; }
      ;;
    *) bench_args+=("$arg") ;;
  esac
done
set -- ${bench_args[@]+"${bench_args[@]}"}
if [[ -n "$artifact_job" || -n "$build" ]]; then
  if [[ -z "$artifact_job" || -z "$build" || -n "${reload_config[0]:-}" ]]; then
    echo "sidebar-stress: artifact-job= and build= must be supplied together without --config" >&2
    exit 2
  fi
  for arg in "$@"; do
    case "${arg%%=*}" in
      --app|--tag|--out|--json)
        echo "sidebar-stress: ${arg%%=*} is set by the managed artifact run" >&2
        exit 2
        ;;
    esac
  done
fi
out="$(mktemp -d)"
trap 'measure_remove_scratch "$out"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
if [[ -n "$artifact_job" ]]; then
  source scripts/measure/tab-switch.sh
  tsw_artifact_app "$artifact_job" "$build" "$out" || exit 3
  app_under_test "$build" bench "" "$out" "$PWD" "$tag" sidebar-stress "$ARTIFACT_APP" || exit 3
  app="${APP_ARGS[1]}"
  tag="$(python3 -B - "$app" <<'PY'
import sys
sys.path.insert(0, "scripts/cmux-next")
from bench_launch import tag_of

print(tag_of(sys.argv[1]))
PY
)"
else
  [[ -n "${reload_config[0]:-}" ]] || reload_config=(--config bench)
  git submodule update --init --depth 1 ghostty ghostty-next >/dev/null
  CMUX_DEV_BACKEND_MODE=local ./scripts/reload.sh --tag "$tag" ${reload_config[@]+"${reload_config[@]}"} >"$out/reload.log" 2>&1 \
    || { tail -n 40 "$out/reload.log" >&2; grep -E "error:|BUILD FAILED" "$out/reload.log" | head -n 60 >&2 || true; exit 1; }
  app="$(sed -n '/^App path:/{n;s/^ *//;p;}' "$out/reload.log" | tail -n 1)"
  if [[ -z "$app" || ! -d "$app" ]]; then
    echo "sidebar-stress: the tagged reload printed no app path" >&2
    grep -E "error:|BUILD FAILED" "$out/reload.log" | head -n 60 >&2 || true
    exit 1
  fi
fi
echo "sidebar-stress: ref $(git rev-parse HEAD) host $(hostname -s) macOS $(sw_vers -productVersion 2>/dev/null || echo ?)"
python3 scripts/cmux-next/sidebar-stress-profiles.py --tag "$tag" --app "$app" --out "$out" \
  --json "$PWD/sidebar-stress.json" "$@"
