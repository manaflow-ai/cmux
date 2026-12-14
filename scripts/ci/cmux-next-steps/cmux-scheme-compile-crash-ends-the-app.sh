#!/usr/bin/env bash
# cmux-next.yml crash gate, in two halves (note-77):
#   pack: cmux-scheme-compile tars the Debug app it built (symlinks kept) for the crash-ends-app job;
#   gate: crash-ends-app runs the gate on a runner with a console login (the gui_runner placement or mac-gui),
#         because a runner with no GUI session never draws the app's first frame.
# Moved out of the workflow to keep cmux-next.yml under its size budget (tests/test_ci_workflow_file_size.py).
set -euo pipefail
mode="${1:-}"
case "$mode" in
  pack)
    built="$(find "$CMUX_NEXT_DERIVED_DATA/Build/Products/Debug" -maxdepth 1 -type d -name 'cmux DEV*.app' -print -quit)"
    [[ -d "$built" ]] || { echo "::error::crash gate: no cmux DEV app in $CMUX_NEXT_DERIVED_DATA (not a crash freeze)"; exit 1; }
    mkdir -p "$RUNNER_TEMP/crash-gate"
    tar -C "$(dirname "$built")" -czf "$RUNNER_TEMP/crash-gate/app.tgz" "$(basename "$built")"
    ls -l "$RUNNER_TEMP/crash-gate/app.tgz"
    ;;
  gate)
    # The fast fail: a runner with no GUI session for its user can only time out on the first frame.
    if ! launchctl print "gui/$(id -u)" >/dev/null 2>&1; then
      echo "::error::crash gate: infra/display: runner ${RUNNER_NAME:-?} has no GUI session for $(id -un) (console: $(stat -f %Su /dev/console 2>/dev/null || echo none)); not a crash freeze"
      exit 1
    fi
    unpacked="$RUNNER_TEMP/crash-gate/unpacked"
    mkdir -p "$unpacked" "$RUNNER_TEMP/crash-gate/out"
    tar -C "$unpacked" -xzf "$RUNNER_TEMP/crash-gate/app.tgz"
    built="$(find "$unpacked" -maxdepth 1 -type d -name 'cmux DEV*.app' -print -quit)"
    [[ -d "$built" ]] || { echo "::error::crash gate: the handed app has no cmux DEV app (not a crash freeze)"; exit 1; }
    tag="ci-crash-${GITHUB_RUN_ID}-${GITHUB_RUN_ATTEMPT}"
    app="$RUNNER_TEMP/crash-gate/cmux DEV ${tag}.app"
    /bin/mv "$built" "$app"
    trap 'python3 scripts/cmux-next/tag_teardown.py "$app" || true; rm -rf "$HOME/Library/Application Support/cmux-next/tags/$tag" "$HOME/Library/Application Support/cmux/tags/$tag" "$HOME/Library/Application Support/cmux-next/com.cmuxterm.app.debug.${tag//-/.}" "$HOME/Library/Caches/SentryCrash/cmux DEV $tag" "$HOME/.acpmux/builds/com.cmuxterm.app.debug--$tag" "$HOME/.cmux/mux/tags/$tag" "$app" "$unpacked"' EXIT
    python3 scripts/cmux-next/crash-ends-app-gate.py --app "$app" --out "$RUNNER_TEMP/crash-gate/out"
    ;;
  *) echo "::error::usage: $0 pack|gate"; exit 2 ;;
esac
