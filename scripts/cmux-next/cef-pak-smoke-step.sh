#!/usr/bin/env bash
# Real-CEF pak-drop smoke gate step for fleet / display macOS workers and Nightly DMGs.
#
# Exercises scripts/cmux-next/cef-pak-smoke.py against a real built cmux-next.app (either supplied
# via --app / --dmg / CMUX_CEF_PAK_SMOKE_APP / CMUX_CEF_PAK_SMOKE_DMG, or built as a tagged app
# via scripts/reload.sh on a display worker). Serves deterministic local 127.0.0.1 pages (<article>,
# Product JSON-LD) plus kept chrome:// pages, waits >= 5 seconds past Chromium's 1-3s debounce
# timers, and fails red on any crash signal (SIGTRAP/SIGSEGV/SIGABRT) or FATAL line in cef.log.
#
# Usage:
#   cef-pak-smoke-step.sh [--app PATH] [--dmg PATH] [--tag TAG] [--out DIR] [--dwell-seconds N]
#
# Fleet invocation (named step in ci/steps.d/cef-pak-smoke.toml):
#   cmux-ci run --step cef-pak-smoke --display --ref <sha>
#
# Exit codes:
#   0   real-CEF pak-drop smoke passed
#   1   smoke failed (crash signal, FATAL in cef.log, load failure, or unclean exit)
#   2   invalid invocation or non-macOS host
#   69  cannot-run (CEF engine unavailable on this worker; not judged)
set -euo pipefail

repo_root="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$repo_root"

app_path="${CMUX_CEF_PAK_SMOKE_APP:-}"
dmg_path="${CMUX_CEF_PAK_SMOKE_DMG:-}"
tag="${CMUX_CEF_PAK_SMOKE_TAG:-cefpaksmoke}"
out_dir="${CMUX_CEF_PAK_SMOKE_OUT:-}"
dwell_seconds="${CMUX_CEF_PAK_SMOKE_DWELL_SECONDS:-5.0}"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --app)
      [[ $# -ge 2 ]] || { echo "cef-pak-smoke-step: --app requires a path" >&2; exit 2; }
      app_path="$2"; shift 2 ;;
    --dmg)
      [[ $# -ge 2 ]] || { echo "cef-pak-smoke-step: --dmg requires a path" >&2; exit 2; }
      dmg_path="$2"; shift 2 ;;
    --tag)
      [[ $# -ge 2 ]] || { echo "cef-pak-smoke-step: --tag requires a value" >&2; exit 2; }
      tag="$2"; shift 2 ;;
    --out)
      [[ $# -ge 2 ]] || { echo "cef-pak-smoke-step: --out requires a directory" >&2; exit 2; }
      out_dir="$2"; shift 2 ;;
    --dwell-seconds)
      [[ $# -ge 2 ]] || { echo "cef-pak-smoke-step: --dwell-seconds requires a number" >&2; exit 2; }
      dwell_seconds="$2"; shift 2 ;;
    -h|--help)
      sed -n "2,22p" "$0"
      exit 0 ;;
    *)
      echo "cef-pak-smoke-step: unknown argument: $1" >&2
      exit 2 ;;
  esac
done

[[ "$(uname -s)" == "Darwin" ]] || { echo "cef-pak-smoke-step: requires macOS (Darwin)" >&2; exit 2; }

scratch="$(mktemp -d)"
mounted_dmg=""
cleanup() {
  if [[ -n "$mounted_dmg" ]]; then
    hdiutil detach "$mounted_dmg" -force >/dev/null 2>&1 || true
  fi
  rm -rf -- "$scratch"
}
trap cleanup EXIT
trap "exit 130" INT
trap "exit 143" TERM

if [[ -z "$out_dir" ]]; then
  out_dir="$scratch/report"
fi
mkdir -p "$out_dir"

if [[ -n "$dmg_path" ]]; then
  [[ -f "$dmg_path" ]] || { echo "cef-pak-smoke-step: DMG not found: $dmg_path" >&2; exit 69; }
  mounted_dmg="$scratch/dmg-mount"
  mkdir -p "$mounted_dmg"
  hdiutil attach "$dmg_path" -mountpoint "$mounted_dmg" -nobrowse -readonly -quiet
  app_path="$(find "$mounted_dmg" -maxdepth 2 -name "*.app" -type d | head -n 1)"
  if [[ -z "$app_path" || ! -d "$app_path" ]]; then
    echo "cef-pak-smoke-step: no .app bundle found inside $dmg_path" >&2
    exit 69
  fi
elif [[ -z "$app_path" ]]; then
  # Ensure pinned CEF engine is available before building a tagged app.
  cef="$(env -u GH_TOKEN -u GITHUB_TOKEN scripts/cmux-next/ensure-cef.sh --optional)"
  if [[ -z "$cef" || ! -d "$cef" ]]; then
    echo "cef-pak-smoke-step: pinned CEF engine is unavailable on this worker; not judged" >&2
    exit 69
  fi
  CMUX_DEV_BACKEND_MODE=local CMUX_NEXT_REQUIRE_CEF=1 ./scripts/reload.sh --tag "$tag" 2>&1 | tee "$scratch/reload.log"
  app_path="$(sed -n "/^App path:/{n;s/^ *//;p;}" "$scratch/reload.log" | tail -n 1)"
  if [[ -z "$app_path" || ! -d "$app_path" ]]; then
    echo "cef-pak-smoke-step: tagged reload produced no .app path" >&2
    grep -E "error:|BUILD FAILED" "$scratch/reload.log" | head -n 40 >&2 || true
    exit 1
  fi
fi

[[ -d "$app_path" ]] || { echo "cef-pak-smoke-step: app bundle not found: $app_path" >&2; exit 69; }

exec /usr/bin/python3 -I "$repo_root/scripts/cmux-next/cef-pak-smoke.py" \
  --app "$app_path" \
  --tag "$tag" \
  --out "$out_dir" \
  --json "$out_dir/summary.json" \
  --dwell-seconds "$dwell_seconds"
