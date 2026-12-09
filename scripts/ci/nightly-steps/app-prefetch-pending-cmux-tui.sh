#!/usr/bin/env bash
# nightly.yml build-nightly-app: "Prefetch the cmux-tui client while the tree publishes". Moved out of the workflow
# to keep nightly.yml under its size budget (tests/test_workflow_file_size.py); the step's env: still sets every input.
#
# The tree was pending in 10 of 15 nightly-next runs (2026-11-03), so "Fetch the resolved cmux-tui tree companions"
# skipped its prefetch and "Bundle the cmux-tui client" waited for the tree and downloaded the client after the
# compile: 45-139 s there against 15-33 s with the prefetch. This starts the same wait (await-tree-client.sh) and
# the same install into CMUX_TUI_CLIENT_COMMIT's cache in the background, beside the compile.
# A successful exact-key install leaves an atomic receipt for app-bundle-cmux-tui-client.sh. The bundle
# still verifies the commit manifest, capabilities, companions and every binary digest; it can skip rediscovery.
#   start   start the background wait and install
#   run     (the background command) wait for the tree's client, then install it on a scratch bundle
#   fallback  (the background command) the newest published tree within 24 h, the two looks resolve-tree-pending.sh
#             ran in the build's gate (104 s ahead of the build in run 47451759537), now beside the compile; its
#             answer goes to cmux-tui-prefetch/fallback.out only on success, and app-bundle-cmux-tui-client.sh reads it
set -euo pipefail
# nightly-next compiles arm64 only (NIGHTLY_COMPILE_ARCHS); thin-app-bundle.sh drops any x86_64 slice
# before signing, so fetch only the slices the variants ship. Run 42675465011 failed on an x86_64 slice
# files.cmux.com trickled at 6 KB/s, a slice that build would have thrown away.
client_arch=universal
[[ "${NIGHTLY_COMPILE_ARCHS:-}" == arm64 ]] && client_arch=arm64
scratch="$RUNNER_TEMP/cmux-tui-prefetch/cmux.app"
case "${1:-}" in
  start)
    rm -rf "${scratch%/*}"
    mkdir -p "$scratch/Contents"
    # app-bundle-cmux-tui-client.sh counts its bounded tree wait from here, beside the compile.
    date +%s >"${scratch%/*}/started_epoch"
    GH_TOKEN="${PREFETCH_GH_TOKEN:-}" \
      python3 scripts/ci/background_build.py start --state "$RUNNER_TEMP/nightly-helper-builds" cmux-tui-client -- \
      bash "$0" run \
      || echo "::warning title=cmux-tui prefetch::could not start; Bundle the cmux-tui client downloads it"
    GH_TOKEN="${PREFETCH_GH_TOKEN:-}" \
      python3 scripts/ci/background_build.py start --state "$RUNNER_TEMP/nightly-helper-builds" cmux-tui-fallback -- \
      bash "$0" fallback \
      || echo "::warning title=cmux-tui prefetch::could not start the fallback search; Bundle the cmux-tui client searches itself"
    ;;
  fallback)
    out="${scratch%/*}/fallback.out"
    cache="$(mktemp -d)"
    look() {
      CMUX_TUI_TREE_PROBE_CACHE="$cache" CMUX_TUI_TREE_TIP_WAIT_SECONDS=0 CMUX_TUI_TREE_SAME_PATHS="" CMUX_TUI_TREE_DISPATCH="" GITHUB_STEP_SUMMARY="" \
        CMUX_TUI_TREE_SEARCH_COMMITS="$1" bash scripts/cmux-next/pin-cmux-tui.sh resolve-newest-published </dev/null
    }
    { look "${CMUX_TUI_TREE_SEARCH_COMMITS:-50}" \
        || CMUX_TUI_TREE_CHANNEL_LOOK=1 look "${CMUX_TUI_TREE_FALLBACK_SEARCH_COMMITS:-300}"; } >"$out.part"
    mv "$out.part" "$out"
    ;;
  run)
    read -r -a candidates < <(printf '%s\n' "$TREE_CANDIDATES")
    commit="$(scripts/cmux-next/await-tree-client.sh "$CMUX_TUI_CLIENT_KEY" "${candidates[@]}")"
    ./scripts/install-cmux-tui-client.sh "$scratch" \
      --arch "$client_arch" \
      --manifest-url "https://files.cmux.com/cmux-tui/${commit}/manifest.json" \
      --expected-commit "$commit" \
      --require-capability wireguard-hub \
      --require-acpmux
    # Only publish the receipt after the installer verified the manifest and bytes. The start action
    # clears this directory, and the key binds the receipt to the exact requested tree.
    printf '%s %s\n' "$CMUX_TUI_CLIENT_KEY" "$commit" >"${scratch%/*}/exact.out.part"
    mv "${scratch%/*}/exact.out.part" "${scratch%/*}/exact.out"
    ;;
  *) echo "usage: $0 start | run | fallback" >&2; exit 2 ;;
esac
