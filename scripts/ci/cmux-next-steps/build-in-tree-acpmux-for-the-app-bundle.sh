#!/usr/bin/env bash
set -euo pipefail

# Alias bundles take acpmux provenance from the bundled cmux-tui.
# Keep the standalone build for older bundle scripts that copy the binary.
if grep -Fxq 'mode=alias-to-cmux' scripts/cmux-next/bundle-acpmux.sh 2>/dev/null; then
  echo "acpmux will use the bundled cmux-tui alias"
  printf 'CMUX_NEXT_ACPMUX_BIN=\n' >> "$GITHUB_ENV"
  exit 0
fi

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
    scripts/cmux-next/build-acpmux.sh --output "$acpmux_bin"
    bash scripts/ci/acpmux-tree-cache.sh save "$acpmux_bin" || true
  fi
fi
echo "CMUX_NEXT_ACPMUX_BIN=$acpmux_bin" >> "$GITHUB_ENV"
