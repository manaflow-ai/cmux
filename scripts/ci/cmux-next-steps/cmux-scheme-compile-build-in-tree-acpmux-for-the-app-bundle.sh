#!/usr/bin/env bash
# cmux-next.yml cmux-scheme-compile: "Build in-tree acpmux for the app bundle".
# Moved out of the workflow to keep cmux-next.yml under its size budget (tests/test_ci_workflow_file_size.py);
# the step's env: still sets every input, and the step runs it with `bash -e` as GitHub's default `bash -e {0}`
# ran the inline block.
set -euo pipefail
acpmux_bin="$(scripts/cmux-next/pin-cmux-tui.sh acpmux-path)"
# Why: note-499
if [[ -x "$acpmux_bin" && ( -z "${CMUX_TUI_TREE_KEY:-}" ||
      "$CMUX_TUI_TREE_KEY" == "$(scripts/cmux-next/pin-cmux-tui.sh key --rev HEAD)" ) ]]; then
  printf 'commit=%s\nsource=same-tree\n' "$(git rev-parse HEAD)" > "$acpmux_bin.ref"
  echo "same-tree acpmux: $acpmux_bin"
else
  acpmux_bin="$RUNNER_TEMP/cmux-next-acpmux/acpmux"
  # Another commit of this checkout's own tree may have built it already (acpmux-tree-cache.sh).
  if ! bash scripts/ci/acpmux-tree-cache.sh restore "$acpmux_bin"; then
    # A miss builds 16 codegen units, thin LTO kept: the nightly profile's acpmux
    # (scripts/ci/cmux-tui-release-profile.sh). At one unit this build was the app compile's
    # longest step (p50 19.6 min on the Macs, 2026-12-05 Xcode CI cache audit). The variable names
    # the build's cache entry and the save's name, so it never stands for a release-profile acpmux.
    CARGO_PROFILE_RELEASE_CODEGEN_UNITS=16 scripts/cmux-next/build-acpmux.sh --output "$acpmux_bin"
    CARGO_PROFILE_RELEASE_CODEGEN_UNITS=16 bash scripts/ci/acpmux-tree-cache.sh save "$acpmux_bin" || true
  fi
fi
echo "CMUX_NEXT_ACPMUX_BIN=$acpmux_bin" >> "$GITHUB_ENV"
