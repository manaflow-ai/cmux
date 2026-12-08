#!/usr/bin/env bash
set -euo pipefail

acpmux_bin="$(scripts/cmux-next/pin-cmux-tui.sh acpmux-path)"
# Why: note-499
if [[ -x "$acpmux_bin" && ( -z "${CMUX_TUI_TREE_KEY:-}" ||
      "$CMUX_TUI_TREE_KEY" == "$(scripts/cmux-next/pin-cmux-tui.sh key --rev HEAD)" ) ]]; then
  printf 'commit=%s\nsource=same-tree\n' "$(git rev-parse HEAD)" > "$acpmux_bin.ref"
  if [[ "${1:-}" == --report-same-tree ]]; then
    echo "same-tree acpmux: $acpmux_bin"
  fi
else
  acpmux_bin="$RUNNER_TEMP/cmux-next-acpmux/acpmux"
  # Another commit of this checkout's own tree may have built it already (acpmux-tree-cache.sh).
  if ! bash scripts/ci/acpmux-tree-cache.sh restore "$acpmux_bin"; then
    # A miss builds 16 codegen units, thin LTO kept: the nightly profile's acpmux
    # (scripts/ci/cmux-tui-release-profile.sh). At one unit this build was the app compile's
    # longest step (p50 19.6 min on the Macs, 2026-12-05 Xcode CI cache audit). The variable names
    # the build's cache entry and the save's name, so it never stands for a release-profile acpmux (#77081).
    CARGO_PROFILE_RELEASE_CODEGEN_UNITS=16 scripts/cmux-next/build-acpmux.sh --output "$acpmux_bin"
    CARGO_PROFILE_RELEASE_CODEGEN_UNITS=16 bash scripts/ci/acpmux-tree-cache.sh save "$acpmux_bin" || true
  fi
fi
echo "CMUX_NEXT_ACPMUX_BIN=$acpmux_bin" >> "$GITHUB_ENV"
