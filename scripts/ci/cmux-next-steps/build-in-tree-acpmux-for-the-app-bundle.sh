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
  # Restored under the name the save below writes: the codegen-unit override is part of the entry's name, and a
  # restore without it asked for an entry no step ever saved (every DEV Release compile missed, cmux#77081).
  if ! CARGO_PROFILE_RELEASE_CODEGEN_UNITS=16 bash scripts/ci/acpmux-tree-cache.sh restore "$acpmux_bin"; then
    # DEV daily may have selected an ancestor's tree before HEAD's tree was published.
    # Try HEAD's attested companion once. build-acpmux.sh checks its architecture and
    # uses Cargo if the companion is unavailable.
    if [[ "${CMUX_NEXT_RUNNER:-}" == build-fleet-step && -n "${CMUX_TUI_TREE_KEY:-}" ]] &&
       ! compgen -v CARGO_PROFILE_RELEASE_ >/dev/null; then
      bash scripts/ci/timeout.sh --kill-after=5 20 env \
        -u CMUX_TUI_TREE_KEY -u CMUX_TUI_TREE_PUBLISHER_SHA \
        CMUX_TUI_TREE_WAIT_SECONDS=0 CMUX_TUI_TREE_DISPATCH=0 \
        scripts/cmux-next/pin-cmux-tui.sh fetch-acpmux ||
        echo "Exact-tree acpmux companion unavailable; continuing with the normal build."
    fi
    # A miss builds 16 codegen units, thin LTO kept: the nightly profile's acpmux
    # (scripts/ci/cmux-tui-release-profile.sh). At one unit this build was the app compile's
    # longest step (p50 19.6 min on the Macs, 2026-12-05 Xcode CI cache audit). The variable names
    # the build's cache entry and the save's name, so it never stands for a release-profile acpmux.
    # It is set per command, so the companion check above (compgen CARGO_PROFILE_RELEASE_) does not see it.
    CARGO_PROFILE_RELEASE_CODEGEN_UNITS=16 scripts/cmux-next/build-acpmux.sh --output "$acpmux_bin"
    CARGO_PROFILE_RELEASE_CODEGEN_UNITS=16 bash scripts/ci/acpmux-tree-cache.sh save "$acpmux_bin" || true
  fi
fi
echo "CMUX_NEXT_ACPMUX_BIN=$acpmux_bin" >> "$GITHUB_ENV"
