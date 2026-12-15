#!/usr/bin/env bash
# App pane latency per presenter (scripts/cmux-next/app-pane-latency.py): a 120 fps movie through the pane's viewer
# (decoded to the glass) and key press to a changed pixel with Doom as the app, on a 120 Hz virtual display.
# keyprobe captures windows and posts keys, and the DEV app's pane captures Doom, so the run goes through
# screen-stream-eval.sh granted-step= (inside CmuxScreenEvalLauncher.app's Screen Recording and Accessibility, on a
# Mac where it holds them; a fleet step's own processes hold neither). Needs a logged-in console:
#   cmux-ci run --class light --label measure --script scripts/measure/app-pane-latency.sh --ref <sha> \
#     [--target-worker W --pin-strict] --artifact artifacts/app-pane-latency.tgz [--arg=--presses=200] [--arg=--record]
# The arguments go to app-pane-latency.py. artifacts/app-pane-latency.tgz holds report.json and the films.
set -uo pipefail
if [[ "${1:-}" == --granted ]]; then
  # Inside the grants (screen-stream-eval.sh granted-step= calls this): the checkout, then the harness's arguments.
  root="" args=()
  while IFS= read -r line; do if [[ -z "$root" ]]; then root="$line"; else args+=("$line"); fi; done <"${2:?--granted FILE}"
  cd "$root" || exit 3
  exec bash scripts/measure/split-spring.sh --app-cache --vdisplay=120 --vdisplay-hold=1800 --suite=app-pane-latency \
    ${args[@]+"${args[@]}"} 2>&1
fi
cd "$(dirname "$0")/../.." || exit 3
here="$PWD"
trap 'exit 143' TERM; trap 'exit 130' INT; trap 'exit 129' HUP
work="$(mktemp -d "${TMPDIR:-/tmp}/app-pane-latency.XXXXXX")"
trap 'rm -rf "$work"' EXIT
chmod 0755 "$work"
mkdir -p artifacts/split-spring && chmod -R 0777 artifacts
printf '%s\n' "$here" "$@" >"$work/args"
chmod 0644 "$work/args"
GITHUB_WORKSPACE="$here" scripts/ci/frame-pacing/console-session.sh bash scripts/measure/screen-stream-eval.sh \
  granted-step=app-pane-latency "granted-args=$work/args" 2>&1
rc=${PIPESTATUS[0]}
tar -czf artifacts/app-pane-latency.tgz -C artifacts split-spring 2>/dev/null || true
exit "$rc"
