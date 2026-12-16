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
#   in-run  (the background command) build-cmux-tui-client.sh for the tip; the path of its cmux-tui goes to
#           cmux-tui-prefetch/in-run.out, and app-bundle-cmux-tui-client.sh installs it when the tree is unpublished
set -euo pipefail
# nightly-next compiles arm64 only (NIGHTLY_COMPILE_ARCHS); thin-app-bundle.sh drops any x86_64 slice
# before signing, so fetch only the slices the variants ship. Run 42675465011 failed on an x86_64 slice
# files.cmux.com trickled at 6 KB/s, a slice that build would have thrown away.
client_arch=universal
[[ "${NIGHTLY_COMPILE_ARCHS:-}" == arm64 ]] && client_arch=arm64
if [[ "${TRACK:-}" == rc || " ${NIGHTLY_COMPILE_ARCHS:-} " == *" x86_64 "* ]]; then
  export CMUX_TUI_TREE_REQUIRE_X86_64=1
fi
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
    if [[ "${CMUX_TUI_TREE_REQUIRE_X86_64:-}" != 1 ]]; then
      GH_TOKEN="${PREFETCH_GH_TOKEN:-}" \
        python3 scripts/ci/background_build.py start --state "$RUNNER_TEMP/nightly-helper-builds" cmux-tui-fallback -- \
        bash "$0" fallback \
        || echo "::warning title=cmux-tui prefetch::could not start the fallback search; Bundle the cmux-tui client searches itself"
    fi
    # The in-run tree (RFD 0021): build the tip's own client set beside the compile, so the bundle step never
    # takes an older commit or tree when the tip's tree is still publishing. Leo, 2026-12-10: "ok in these
    # cases i hope you're just building off the latest". arm64 only: the host builds its own arch.
    if [[ "$client_arch" == arm64 && "${CMUX_TUI_TREE_IN_RUN:-on}" != off ]]; then
      python3 scripts/ci/background_build.py start --state "$RUNNER_TEMP/nightly-helper-builds" cmux-tui-in-run -- \
        bash "$0" in-run \
        || echo "::warning title=cmux-tui prefetch::could not start the in-run client build; Bundle the cmux-tui client builds it itself"
    fi
    # An RC build needs the tree's universal client, and no feat-cmux-next push builds x86_64, so the tree it waits
    # for may never come. RC Intel dry run 49240190172 (2026-12-14) asked for it only after the compile, 42 min in,
    # got a plain arm64 run, and failed. Ask now (request-tree-publish.sh: one rc_dry=intel artifacts dispatch),
    # so the universal tree builds beside the compile; the bundle step's wait then finds it.
    if [[ "${CMUX_TUI_TREE_REQUIRE_X86_64:-}" == 1 ]]; then
      read -r -a cands < <(printf '%s\n' "${TREE_CANDIDATES:-}") || true
      if [[ "${CMUX_TUI_CLIENT_KEY:-}" =~ ^[0-9a-f]{40}$ && ${#cands[@]} -gt 0 ]]; then
        GH_TOKEN="${PREFETCH_GH_TOKEN:-}" bash scripts/cmux-next/request-tree-publish.sh \
          "$CMUX_TUI_CLIENT_KEY" "${cands[${#cands[@]}-1]}" \
          || echo "::warning title=cmux-tui prefetch::could not request the universal tree $CMUX_TUI_CLIENT_KEY; Bundle the cmux-tui client requests it again"
      fi
    fi
    ;;
  in-run)
    # Lower priority than the app compile it runs beside.
    out="${scratch%/*}/in-run.out"
    # Warm, by the tree hash first: build-cmux-tui-client.sh keys its output by the tip's cmux-tui tree key
    # (cmux_tui_tree_key.py: the crate dirs, Cargo.lock, the toolchain) in cmux-tui/target/client-local/<key>,
    # which the warm builder keeps (warm-checkout.sh), so a tree built once compiles nothing again. A changed
    # tree rebuilds in the persistent cmux-tui/target/client-app with the in-run profile: LTO off, 256 codegen
    # units on the giant crates, incremental on (no sccache, which turns incremental off),
    # the same every run so no crate refingerprints.
    # Leo, 2026-12-10: "this should just incrementally rebuild and be able to have a warm thing". One idle
    # Linux host (96 cores, load 20-37), ba2183c843d9 then e79216fb3834 (26 of 920 crates changed):
    # thin LTO, 16 units, wrapper on: cold 616 s, changed 580 s (the cmux-tui link 113 s); this profile: cold
    # 547 s, changed 393 s (the link under 7 s); unchanged 0-1 s either way. lld gained nothing (448 s), and
    # acpmux (one crate, 1M lines) is now 363 s of the changed build (cargo build --timings).
    # rustc-parallel-acpmux.sh compiles acpmux alone with rustc's parallel frontend (-Zthreads=8, non-incremental)
    # and passes every other crate through. One 30-core Mac, the same pair, 24 jobs, load 12-15: changed 326 s -> 239 s
    # (acpmux 298 s -> 196 s). CMUX_TUI_ACPMUX_THREADS=0 turns it off.
    CARGO_PROFILE_RELEASE_CODEGEN_UNITS="${CMUX_TUI_IN_RUN_CODEGEN_UNITS:-256}" CARGO_PROFILE_RELEASE_LTO=off \
      CARGO_PROFILE_RELEASE_INCREMENTAL=true CARGO_INCREMENTAL=1 RUSTC_WRAPPER="$PWD/scripts/ci/nightly-steps/rustc-parallel-acpmux.sh" CARGO_BUILD_RUSTC_WRAPPER="$PWD/scripts/ci/nightly-steps/rustc-parallel-acpmux.sh" \
      nice -n 10 bash scripts/cmux-next/build-cmux-tui-client.sh --print-path >"$out.part"
    mv "$out.part" "$out"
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
    # A retry must earn its own discovery receipt, even when the tree did not change.
    rm -f "${scratch%/*}/exact.out"
    read -r -a candidates < <(printf '%s\n' "$TREE_CANDIDATES")
    commit="$(scripts/cmux-next/await-tree-client.sh "$CMUX_TUI_CLIENT_KEY" "${candidates[@]}")"
    # The local-client shortcut skips manifest and companion checks.
    CMUX_TUI_CLIENT_LOCAL="" ./scripts/install-cmux-tui-client.sh "$scratch" \
      --arch "$client_arch" \
      --manifest-url "https://files.cmux.com/cmux-tui/${commit}/manifest.json" \
      --expected-commit "$commit" \
      --require-capability wireguard-hub \
      --require-acpmux \
      --require-companions
    # The installer checks every selected slice. Never report a partial universal install as ready.
    echo "cmux-tui prefetch: arm64 required companions verified"
    if [[ "$client_arch" == universal ]]; then
      echo "cmux-tui prefetch: x86_64 required companions verified"
    fi
    # Only publish the receipt after the installer verified the manifest and bytes. The start action
    # clears this directory, and the key binds the receipt to the exact requested tree.
    printf '%s %s\n' "$CMUX_TUI_CLIENT_KEY" "$commit" >"${scratch%/*}/exact.out.part"
    mv "${scratch%/*}/exact.out.part" "${scratch%/*}/exact.out"
    ;;
  *) echo "usage: $0 start | run | fallback | in-run" >&2; exit 2 ;;
esac
