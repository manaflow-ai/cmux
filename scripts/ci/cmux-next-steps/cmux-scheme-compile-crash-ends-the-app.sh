#!/usr/bin/env bash
# cmux-next.yml crash gate (note-77). Modes:
#   pack: cmux-scheme-compile tars the Debug app it built (symlinks kept) for the crash-ends-app job;
#   gate: crash-ends-app runs the gate on the app it was handed, on a runner with a console login (the gui_runner
#         placement), because a runner with no GUI session never draws the app's first frame;
#   (none): the older in-place gate inside cmux-scheme-compile, kept until that workflow shape is gone.
# Moved out of the workflow to keep cmux-next.yml under its size budget (tests/test_ci_workflow_file_size.py);
# the step's env: still sets every input, and the step runs it with `bash -e`.
set -euo pipefail
mode="${1:-}"
derived_app() {
  local built
  built="$(find "$CMUX_NEXT_DERIVED_DATA/Build/Products/Debug" -maxdepth 1 -type d -name 'cmux DEV*.app' -print -quit)"
  [[ -d "$built" ]] || { echo "::error::crash gate: no cmux DEV app in $CMUX_NEXT_DERIVED_DATA (not a crash freeze)"; exit 1; }
  printf '%s\n' "$built"
}
should_pack() {
  python3 - <<'PY'
import json
import os

try:
    with open(os.environ["GITHUB_EVENT_PATH"], encoding="utf-8") as stream:
        event = json.load(stream)
except (KeyError, OSError, ValueError):
    event = {}
pull = event.get("pull_request") or {}
labels = {item.get("name") for item in pull.get("labels") or []}
name = os.environ.get("GITHUB_EVENT_NAME", "")
action = event.get("action", "")
label = (event.get("label") or {}).get("name", "")
base = (pull.get("base") or {}).get("ref", "")
head_repo = (pull.get("head") or {}).get("repo", {}).get("full_name", "")
repository = os.environ.get("GITHUB_REPOSITORY", "")
one_shot = os.environ.get("FULL_CI", "1")
run = (
    name != "pull_request"
    or action == "labeled" and label == "ready-to-land"
    or "ready-to-land" in labels
    or "full-ci" in labels and (
        base != "feat-cmux-next"
        or action == "labeled" and label == "full-ci"
        or one_shot == "0"
    )
)
if name == "pull_request" and head_repo != repository:
    run = False
print("true" if run else "false")
PY
}
if [[ "$mode" == pack ]]; then
  if [[ "$(should_pack)" != true ]]; then
    echo "pack=false" >> "${GITHUB_OUTPUT:-/dev/null}"
    echo "crash gate: not scheduled on this push"
    exit 0
  fi
  echo "pack=true" >> "${GITHUB_OUTPUT:-/dev/null}"
  built="$(derived_app)"
  mkdir -p "$RUNNER_TEMP/crash-gate"
  if command -v pigz >/dev/null 2>&1; then
    tar -C "$(dirname "$built")" -cf - "$(basename "$built")" | pigz -1 > "$RUNNER_TEMP/crash-gate/app.tgz"
  else
    GZIP=-1 tar -C "$(dirname "$built")" -czf "$RUNNER_TEMP/crash-gate/app.tgz" "$(basename "$built")"
  fi
  ls -l "$RUNNER_TEMP/crash-gate/app.tgz"
  exit 0
fi
[[ -z "$mode" || "$mode" == gate ]] || { echo "::error::usage: $0 [pack|gate]"; exit 2; }
# The fast fail: a runner with no GUI session for its user can only time out waiting for the first frame.
if ! launchctl print "gui/$(id -u)" >/dev/null 2>&1; then
  echo "::error::crash gate: infra/display: runner ${RUNNER_NAME:-?} has no GUI session for $(id -un) (console: $(stat -f %Su /dev/console 2>/dev/null || echo none)); not a crash freeze"
  exit 1
fi
tag="ci-crash-${GITHUB_RUN_ID}-${GITHUB_RUN_ATTEMPT}"
app="$RUNNER_TEMP/crash-gate/cmux DEV ${tag}.app"
unpacked="$RUNNER_TEMP/crash-gate/unpacked"
mkdir -p "$RUNNER_TEMP/crash-gate/out"
if [[ "$mode" == gate ]]; then
  mkdir -p "$unpacked"
  if command -v pigz >/dev/null 2>&1; then
    pigz -dc "$RUNNER_TEMP/crash-gate/app.tgz" | tar -C "$unpacked" -xf -
  else
    tar -C "$unpacked" -xzf "$RUNNER_TEMP/crash-gate/app.tgz"
  fi
  built="$(find "$unpacked" -maxdepth 1 -type d -name 'cmux DEV*.app' -print -quit)"
  [[ -d "$built" ]] || { echo "::error::crash gate: the handed-on app holds no cmux DEV app (not a crash freeze)"; exit 1; }
  /bin/mv "$built" "$app"
else
  /bin/cp -c -R "$(derived_app)" "$app" 2>/dev/null || { rm -rf "$app"; /bin/cp -R "$(derived_app)" "$app"; }
fi
trap 'python3 scripts/cmux-next/tag_teardown.py "$app" || true; rm -rf "$HOME/Library/Application Support/cmux-next/tags/$tag" "$HOME/Library/Application Support/cmux/tags/$tag" "$HOME/Library/Application Support/cmux-next/com.cmuxterm.app.debug.${tag//-/.}" "$HOME/Library/Caches/SentryCrash/cmux DEV $tag" "$HOME/.acpmux/builds/com.cmuxterm.app.debug--$tag" "$HOME/.cmux/mux/tags/$tag" "$app" "$unpacked"' EXIT
python3 scripts/cmux-next/crash-ends-app-gate.py --app "$app" --out "$RUNNER_TEMP/crash-gate/out"
