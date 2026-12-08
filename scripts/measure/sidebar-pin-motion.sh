#!/usr/bin/env bash
# Films of a sidebar Pin and Unpin Workspace (scripts/measure/sidebar_pin_motion.py says the flow) on a fresh build of a
# commit, on a fleet Mac with a display: before/after evidence of a pin motion change (Lawrence 2026-12-01, "pin
# animation is bad, esp how it goes from right to left like the pin icon").
#   cmux-ci run --class exclusive --display --label measure --script scripts/measure/sidebar-pin-motion.sh \
#     --ref <feat-cmux-next sha> [--arg=build=SHA] --artifact .build/sidebar-pin-motion/report.tgz --timeout 3600
# build=SHA films the app built at SHA (a commit before a fix) with this checkout's driver.
# Output: SPM lines and report.tgz (pin-unpin.mov, its frames.json, events.json, result.json, logs).
set -uo pipefail
cd "$(git rev-parse --show-toplevel)" || exit 3
root="$PWD"
. scripts/measure/app-at-commit.sh
build=""
for arg in "$@"; do
  case "$arg" in
    build=*) build="${arg#build=}" ;;
    *) echo "sidebar-pin-motion.sh: unknown argument $arg" >&2; exit 2 ;;
  esac
done
[[ -z "$build" || "$build" =~ ^[0-9a-f]{7,40}$ ]] || { echo "sidebar-pin-motion.sh: build=SHA" >&2; exit 2; }
[[ "$(uname -s)" == Darwin ]] || { echo "sidebar-pin-motion.sh: runs on a Mac" >&2; exit 2; }
tmp="$(mktemp -d)"
report="$root/.build/sidebar-pin-motion"  # finish reads it: set in the block mktemp-trap.test.py runs alone
finish() {
  tar -czf "$report/report.tgz" -C "$report" --exclude report.tgz . 2>/dev/null || true
  measure_remove_scratch "$tmp"
}
trap finish EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
rm -rf "$report"
mkdir -p "$report"
echo "SPM host=$(scutil --get ComputerName 2>/dev/null || hostname) macos=$(sw_vers -productVersion) harness_rev=$(git rev-parse HEAD) build=${build:-harness}"
tag="pinmotion"
git submodule update --init --depth 1 ghostty ghostty-next >/dev/null
if [[ -n "$build" ]]; then
  app="$(measure_app_at_commit "$build" "$tag" "$tmp/at")"
  ref="$build"
else
  CMUX_DEV_BACKEND_MODE=local ./scripts/reload.sh --tag "$tag" >"$report/reload.log" 2>&1
  app="$(sed -n '/^App path:/{n;s/^ *//;p;}' "$report/reload.log" | tail -n 1)"
  ref="$(git rev-parse HEAD)"
fi
[[ -n "$app" && -d "$app" ]] || { echo "SPM FAIL rig: the build printed no app path"; tail -n 40 "$report/reload.log" 2>/dev/null; exit 3; }
echo "SPM build ref=$ref app=$app"
CMUX_BENCH_LAUNCH=direct python3 scripts/measure/sidebar_pin_motion.py --app "$app" --ref "$ref" --out "$report"
