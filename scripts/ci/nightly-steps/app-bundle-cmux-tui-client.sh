#!/usr/bin/env bash
# nightly.yml build-nightly-app: "Bundle the cmux-tui client". Moved out of the workflow to keep nightly.yml under
# its size budget (tests/test_workflow_file_size.py); the step's env: still sets every input.
#
# The step's notes, moved from nightly.yml:
# One attested commit manifest for every variant, also on a reused app: the
# resolved commit, or while the tree publishes the one await-tree-client.sh finds.
# install-cmux-tui-client.sh verifies the manifest's build-provenance
# attestation with gh before trusting it.
set -euo pipefail
# RC preparation (CMUX_TUI_RC_PREPARE, the pinned RC commit) reads an exact tree or builds it locally: one bounded
# probe per lookup, no wait on a publisher, no fallback tree. A failure names the tree and the pin; no publisher
# was requested.
if [[ -n "${CMUX_TUI_RC_PREPARE:-}" ]]; then
  export CMUX_TUI_TREE_SELF_REQUEST_WAIT_SECONDS=0 CMUX_TUI_TREE_BUNDLE_WAIT_BUDGET_SECONDS=0
  export CMUX_TUI_TREE_LIVE_PRODUCER_BUDGET_SECONDS=0 CMUX_TUI_TREE_BUNDLE_FALLBACK_SEARCH_SECONDS=0
  export CMUX_TUI_TREE_CLIENT_FALLBACK=off
  trap 'rc=$?; (( rc == 0 )) || echo "::error::Cannot bundle cmux-tui tree ${CMUX_TUI_CLIENT_KEY:-} for pinned RC $CMUX_TUI_RC_PREPARE. Check the exact tree and local client build above, then retry preparation. No publisher was requested." >&2' EXIT
fi
if [[ -n "${NIGHTLY_ACPMUX_FETCH:-}" ]]; then
  [[ "$GITHUB_JOB" == nightly-next-build && "$TRACK" == nightly-next &&
     "$NIGHTLY_COMPILE_ARCHS" == arm64 && "$TREE_PENDING" != true && "${CMUX_PREBUILT_APP:-}" != 1 &&
     "$NIGHTLY_ACPMUX_FETCH" == "$CMUX_TUI_CLIENT_KEY:$CMUX_TUI_CLIENT_COMMIT" ]] ||
    { echo "::error::resolved acpmux fetch no longer matches the build"; exit 1; }
  python3 scripts/ci/background_build.py join --state "$RUNNER_TEMP/nightly-helper-builds" tree-acpmux --cancel-on-failure
fi
# nightly-next compiles arm64 only (NIGHTLY_COMPILE_ARCHS); thin-app-bundle.sh drops any x86_64 slice
# before signing, so fetch only the slices the variants ship. Run 42675465011 failed on an x86_64 slice
# files.cmux.com trickled at 6 KB/s, a slice that build would have thrown away.
# nightly-next-prebuild already bundled the client into the app (nightly_prebuild.py take sets CMUX_PREBUILT_APP=1):
# re-emit what the later steps read from the app's own version file.
if [[ "${CMUX_PREBUILT_APP:-}" == 1 ]]; then
  version="build-universal/Build/Products/Release/cmux.app/Contents/Resources/bin/cmux-tui.version"
  [[ -f "$version" ]] || { echo "::error::the prebuilt app has no $version" >&2; exit 1; }
  prebuilt_commit="$(sed -n 's/^commit=//p' "$version" | head -n 1)"
  prebuilt_key="$(sed -n 's/^key=//p' "$version" | head -n 1)"
  [[ -n "$prebuilt_commit" ]] || { echo "::error::$version names no commit" >&2; exit 1; }
  echo "cmux-tui client: kept the prebuilt app's tree ${prebuilt_key:-none} from $prebuilt_commit"
  {
    echo "commit=$prebuilt_commit"
    echo "key=$prebuilt_key"
    echo "tree=exact"
  } >> "$GITHUB_OUTPUT"
  exit 0
fi
client_arch=universal
[[ "${NIGHTLY_COMPILE_ARCHS:-}" == arm64 ]] && client_arch=arm64
if [[ "${TRACK:-}" == rc || " ${NIGHTLY_COMPILE_ARCHS:-} " == *" x86_64 "* ]]; then
  export CMUX_TUI_TREE_REQUIRE_X86_64=1
fi
app="build-universal/Build/Products/Release/cmux.app"
cmux_tui_commit="$CMUX_TUI_CLIENT_COMMIT"
client_key="$CMUX_TUI_CLIENT_KEY"
tree_used=exact
# While the tip's tree publishes (TREE_PENDING), the app installs that tree's client when it is
# published within CMUX_TUI_TREE_CLIENT_FALLBACK_WAIT_SECONDS (default 240). Otherwise it installs
# the newest published tree's client (TREE_FALLBACK, from resolve-tree-pending.sh), and never fails:
# waiting up to 45 min for the tip's tree, failing, and waiting again on the retry cost 23.8 h
# of 48.6 h (RFD 0021 row 1, 2026-11-19 to 21). The bounded wait only lasts while a same-key
# cmux-tui artifacts run is making progress: await-tree-client.sh stops after two idle checks,
# about 5 min, when nothing will publish the tree, and lasts up to CMUX_TUI_TREE_CLIENT_REBUILD_GRACE_SECONDS
# (default 1200) longer while that run rebuilds a primary macOS leg a runner shutdown killed. A single look (the old behavior, still set by
# ..._FALLBACK_WAIT_SECONDS=0) shipped a client 75 commits behind its app. Run 45825165164
# (tip cec1e3c, 2026-11-26) looked at 13:16:42Z, but tree 2460ebd1 was published at 13:40:41Z by
# artifacts run 45825165044, which the same push had started. So every nightly whose tip changed
# the tree shipped the previous tree, and a merged Rust change missed that NIGHTLY. With no
# fallback tree, or CMUX_TUI_TREE_CLIENT_FALLBACK=off, it waits for the tip's tree as before.
# 240 s, not 25 min (#58743): this wait holds the one signing Mac after its compile, and a tree run takes
# 27 to 109 min (cmux-tui artifacts on feat-cmux-next, 2026-11-27), so 25 min rarely caught the tree and
# cost each nightly 19 to 26 min of its 45 (runs 46065369073, 46057516701, 46081075392; 46065369073 waited
# the full 25 min on a tree run still compiling, then shipped the fallback). Leo, 2026-11-25: "Just keep the train going like 24/7,
# constantly." The next nightly, about 15 to 20 min later, ships the tree once it publishes; 240 s still
# catches a tree whose builds are done and whose manifest is uploading (publish to R2 takes about 2 min).
fallback_wait="${CMUX_TUI_TREE_CLIENT_FALLBACK_WAIT_SECONDS:-240}"
[[ "$fallback_wait" =~ ^[0-9]+$ ]] || { echo "error: CMUX_TUI_TREE_CLIENT_FALLBACK_WAIT_SECONDS must be whole seconds" >&2; exit 2; }
# The bound counts from the prefetch's start (app-prefetch-pending-cmux-tui.sh writes started_epoch), not from
# here: this step runs after the compile on the one signing Mac, inside the nightly-next-one-push slot, and
# the prefetch has polled for the same tree the whole compile. NIGHTLY 46210843601 (2026-11-29) compiled for
# 560 s, then this step waited 230 s more for tree 0ab4ebe2 and still bundled the fallback tree, so the slot
# held 4 min for nothing. Leo, 2026-11-25: "the publishing notarizing step, like that doesn't need to take
# over the entire machine ... Just keep the train going like 24/7". After a compile longer than the bound
# this is one look (wait 0), which still takes a tree published during the compile; the next nightly
# ships a later one. Patch for the slot time; the root fix is a tree published before the compile ends.
wait_now="$fallback_wait"
started_file="$RUNNER_TEMP/cmux-tui-prefetch/started_epoch"
if [[ -f "$RUNNER_TEMP/nightly-helper-builds/cmux-tui-client.pid" && -f "$started_file" ]]; then
  started="$(head -c 20 "$started_file" | tr -dc 0-9)"
  if [[ -n "$started" ]]; then
    elapsed=$(( $(date +%s) - started ))
    (( elapsed < 0 )) && elapsed=0
    wait_now=$(( fallback_wait > elapsed ? fallback_wait - elapsed : 0 ))
    echo "the prefetch has waited ${elapsed} s for the tree beside the compile; ${wait_now} s of the ${fallback_wait} s bound remain"
  fi
fi
# This step runs on the signing Mac: with a fallback tree in hand, two unreadable runs answers in a row
# (about 5 min) bundle it rather than hold that Mac for the whole bound (await-tree-client.sh's notes).
unreadable_checks="${CMUX_TUI_TREE_CLIENT_UNREADABLE_CHECKS:-2}"
# Likewise a publisher rebuilding its failed primary macOS leg lands the tree about 30 min late: with a
# fallback tree in hand, the first such answer bundles it (NIGHTLY 46123570780 held that Mac 1869 s for one).
rebuild_ends="${CMUX_TUI_TREE_CLIENT_REBUILD_ENDS:-1}"
# And a publisher that failed (on any attempt) ends it at the first check, not a second one 5 min later
# for a retry that lands the tree long after this Mac moves on (NIGHTLY 46146914237: 254 s).
failed_ends="${CMUX_TUI_TREE_CLIENT_FAILED_ENDS:-1}"
# And a publisher still compiling (a preflight or build job unfinished) ends it at the first check: the
# tree is a build plus a publish away, past this bound, so the 240 s only waits on a publishing run
# (NIGHTLY 46207768934: 256 s on artifacts run 46207769022, compiling, later failed).
compiling_ends="${CMUX_TUI_TREE_CLIENT_COMPILING_ENDS:-1}"
# One budget for every tree wait in this step. The wait with no fallback tree and the wait after a refused
# fallback tree ran on await-tree-client.sh's own bound (2700 s plus a 1200 s rebuild grace, unreadable
# answers unbounded): NIGHTLY 46157002388 held the signing Mac in this step for 47 min (2026-11-28 15:11Z
# to 15:58Z) and failed. Every wait now goes through await_tree, which passes the smaller of its own bound
# and what is left of CMUX_TUI_TREE_BUNDLE_WAIT_BUDGET_SECONDS (default 1800, the nightly's 30 min), no
# rebuild grace and the two-unreadable-checks bound. Past the budget a wait takes one look.
wait_budget="${CMUX_TUI_TREE_BUNDLE_WAIT_BUDGET_SECONDS:-1800}"
[[ "$wait_budget" =~ ^[0-9]+$ ]] || { echo "error: CMUX_TUI_TREE_BUNDLE_WAIT_BUDGET_SECONDS must be whole seconds" >&2; exit 2; }
wait_budget=$((10#$wait_budget))
wait_started=$SECONDS
# await_tree [MAX_SECONDS]: await-tree-client.sh for the build commit's tree inside the step budget.
await_tree() {
  local left=$(( wait_budget - (SECONDS - wait_started) ))
  (( left > 0 )) || left=0
  [[ -n "${1:-}" ]] && (( $1 < left )) && left=$1
  # The wait script checks elapsed time between probes. A blocked HTTP or GitHub read must also
  # obey this caller's budget. Zero retains one look, but gives discovery at most 30 seconds.
  local hard_limit="$left" rc=0
  (( hard_limit > 0 )) || hard_limit=30
  CMUX_TUI_TREE_CLIENT_WAIT_SECONDS="$left" CMUX_TUI_TREE_CLIENT_REBUILD_GRACE_SECONDS=0 \
    CMUX_TUI_TREE_CLIENT_UNREADABLE_CHECKS="$unreadable_checks" \
    bash scripts/ci/timeout.sh --kill-after=2 "$hard_limit" \
    scripts/cmux-next/await-tree-client.sh "$CMUX_TUI_CLIENT_KEY" "${c[@]}" || rc=$?
  if (( rc == 124 || rc == 137 )); then
    echo "::warning title=cmux-tui client::tree discovery exceeded ${hard_limit}s for $CMUX_TUI_CLIENT_KEY" >&2
    return 1
  fi
  return "$rc"
}
# Leo, 2026-11-26: "cant we just accept the nightly using an older tui version". TREE_FALLBACK is
# searched once, in resolve-nightly-cmux-tui-client, about an hour before this step. A tree published
# in between never reached the bundle: nightlies 46114171177, 46116717235 and 46119598955
# (2026-11-28) read "TREE_FALLBACK: " (the newest trees within 24 h were still publishing at
# resolve time), the tip's own artifacts run then failed build-linux, and each failed here,
# though by now tree 0a91e0f1 (32 commits, 0 h behind) was published. So with no fallback in
# hand this step searches again, the same search (pin-cmux-tui.sh resolve-newest-published,
# 24 h bound), before waiting, and once more if the wait fails.
# fits APP_COMMIT CLIENT_SOURCE_COMMIT: the one fallback-tree check (scripts/ci/nightly_fallback_covers.py), the
# one older-tree-for-tip.sh (the nightly-next tick's promotion) and resolve-tree-pending.sh ask. Exit 0 fits;
# 1 the tree lacks a capability this app needs; 2 could not tell (kept, as the resolver keeps it); 3 this app
# fails check-app-capability-references.py, which check-daemon-capabilities.sh runs first, so no tree passes.
# The app-to-client contract (scripts/ci/app_client_contract.py): a tree of another commit is bundled only when
# its client serves every `cmux` subcommand this app spawns. NIGHTLY 4633054079301's older tree passed the
# capability check and lacked `cmux carrier supervise-hub`. contract_covers answers from git before a download
# (1: the client's source commit lacks a command or has no list; anything else: go on to the binary's answer);
# client_contract asks the installed binary itself (`cmux --contract`).
contract_covers() {
  [[ "$1" != HEAD && -f scripts/ci/app_client_contract.py ]] || return 0
  local rc=0
  python3 -I scripts/ci/app_client_contract.py covers --repo . --client-commit "$1" >/dev/null || rc=$?
  (( rc != 1 ))
}
client_contract() {
  [[ -f scripts/ci/app_client_contract.py ]] || { echo "::warning title=cmux-tui client::this commit has no scripts/ci/app_client_contract.py; no other commit's tree can be shown to serve it" >&2; return 1; }
  python3 -I scripts/ci/app_client_contract.py serves --repo . --binary "$app/Contents/Resources/bin/cmux-tui" >/dev/null
}
fits() {
  local out
  out="$(python3 -I scripts/ci/nightly_fallback_covers.py --repo . --app-commit "$1" --client-commit "$2" \
    --app-references . 2>&1 >/dev/null)" && { contract_covers "$2"; return $?; }
  local rc=$?
  echo "$(tail -n 1 < <(printf '%s\n' "$out"))" >&2
  return "$rc"
}
# The app itself fails check-app-capability-references.py: fail now, not after a tree wait. Run 46250330635
# (2026-11-29) refused its fallback on this check, then waited the 1800 s budget for the build commit's own
# tree, which fails the same check (the check reads this checkout, not the tree).
fail_if_no_tree_fits() {
  local rc=0
  fits HEAD HEAD 2>/dev/null || rc=$?
  (( rc == 3 )) || return 0
  echo "::error title=cmux-tui client::this app fails check-app-capability-references.py (scripts/cmux-next/check-daemon-capabilities.sh runs it first), so no cmux-tui tree passes the bundle's check, the build commit's own tree included; not waiting for one"
  python3 -I scripts/cmux-next/check-app-capability-references.py --repo . >&2 || true
  exit 1
}
rejected_keys=""
# next_fitting_tree REASON: the next installable tree after a refused one, by the tick's own answer
# (older-tree-for-tip.sh: the newest published, verified tree within 24 h with this app's
# daemon-capabilities.json that passes the shared check, never one in rejected_keys). Sets fallback_commit
# and fallback_key. Patch: a bounded skip for the one Mac this step holds; the root fix is the tick never
# promoting a commit whose tree the bundle refuses, which the shared check in older-tree-for-tip.sh is.
next_fitting_tree() {
  local out commit key
  [[ "${CMUX_TUI_TREE_CLIENT_FALLBACK:-on}" != off ]] && (( fallback_search_seconds > 0 )) || return 1
  [[ -f scripts/cmux-next/older-tree-for-tip.sh ]] || return 1
  echo "looking for the next installable cmux-tui tree ($1; refused:${rejected_keys:- none})" >&2
  out="$(CMUX_TUI_TREE_REJECTED_KEYS="$rejected_keys" bash scripts/ci/timeout.sh "$fallback_search_seconds" \
    bash scripts/cmux-next/older-tree-for-tip.sh </dev/null)" || return 1
  commit="$(sed -n 's/^commit=//p' < <(printf '%s\n' "$out") | head -1)"
  key="$(sed -n 's/^key=//p' < <(printf '%s\n' "$out") | head -1)"
  [[ "$commit" =~ ^[0-9a-f]{40}$ && "$key" =~ ^[0-9a-f]{40}$ && "$key" != "$CMUX_TUI_CLIENT_KEY" ]] || return 1
  [[ " $rejected_keys " != *" $key "* ]] || return 1
  fallback_commit="$commit" fallback_key="$key"
  echo "::notice title=cmux-tui client::next installable tree $key (published by $commit; $(sed -n 's/^tree_from=//p' < <(printf '%s\n' "$out") | head -1 | cut -c1-12) and its commits, hours behind)"
}
fallback_search_seconds="${CMUX_TUI_TREE_BUNDLE_FALLBACK_SEARCH_SECONDS:-300}"
[[ "$fallback_search_seconds" =~ ^[0-9]+$ ]] || { echo "error: CMUX_TUI_TREE_BUNDLE_FALLBACK_SEARCH_SECONDS must be whole seconds" >&2; exit 2; }
# The same search ran beside the compile (app-prefetch-pending-cmux-tui.sh fallback) since resolve no longer
# waits on it ahead of the build; its answer is taken once, the first time a fallback is needed, and checked here.
prefetched_fallback_out() {
  local f="${RUNNER_TEMP:-/nonexistent}/cmux-tui-prefetch/fallback.out"
  [[ -n "${RUNNER_TEMP:-}" && -d "$RUNNER_TEMP/nightly-helper-builds" ]] || return 1
  python3 scripts/ci/background_build.py join --state "$RUNNER_TEMP/nightly-helper-builds" cmux-tui-fallback \
    --timeout "$fallback_search_seconds" >/dev/null 2>&1 || true
  [[ -s "$f" ]] && cat "$f"
}
search_fallback_now() {
  local out="" commit key source
  # A tree miss (the wait ended without the tree) falls back even with CMUX_TUI_TREE_CLIENT_FALLBACK=off
  # (tree match on): RFD 0021 option 4. The flag only decides whether to skip waiting for an exact tree.
  [[ "${CMUX_TUI_TREE_CLIENT_FALLBACK:-on}" != off || "${tree_miss:-}" == 1 ]] && (( fallback_search_seconds > 0 )) || return 1
  if [[ -z "${prefetched_fallback_read:-}" ]]; then
    prefetched_fallback_read=1
    out="$(prefetched_fallback_out)" || out=""
    [[ -n "$out" ]] && echo "taking the newest published cmux-tui tree the search beside the compile found ($1)" >&2
  fi
  [[ -n "$out" ]] || echo "searching the newest published cmux-tui tree within 24 h now ($1)" >&2
  [[ -n "$out" ]] || out="$(CMUX_TUI_TREE_PROBE_CACHE="" CMUX_TUI_TREE_CHANNEL_LOOK=1 CMUX_TUI_TREE_TIP_WAIT_SECONDS=0 CMUX_TUI_TREE_SAME_PATHS="" CMUX_TUI_TREE_DISPATCH="" GITHUB_STEP_SUMMARY="" \
    CMUX_TUI_TREE_SEARCH_COMMITS="${CMUX_TUI_TREE_FALLBACK_SEARCH_COMMITS:-300}" \
    bash scripts/ci/timeout.sh "$fallback_search_seconds" bash scripts/cmux-next/pin-cmux-tui.sh resolve-newest-published </dev/null)" || return 1
  commit="$(sed -n 's/^commit=//p' < <(printf '%s\n' "$out") | head -1)"
  key="$(sed -n 's/^key=//p' < <(printf '%s\n' "$out") | head -1)"
  source="$(sed -n 's/^source_commit=//p' < <(printf '%s\n' "$out") | head -1)"
  [[ "$commit" =~ ^[0-9a-f]{40}$ && "$key" =~ ^[0-9a-f]{40}$ && "$key" != "$CMUX_TUI_CLIENT_KEY" ]] || return 1
  # The resolver's TREE_FALLBACK passed the shared check; a tree found here has to as well.
  local fits_rc=0
  if [[ "$source" =~ ^[0-9a-f]{40}$ ]]; then fits HEAD "$source" || fits_rc=$?; fi
  (( fits_rc == 3 )) && fail_if_no_tree_fits
  if (( fits_rc == 1 )); then
    rejected_keys+=" $key"
    echo "::warning title=cmux-tui client::tree $key of $source lacks a capability this app needs (nightly_fallback_covers.py)"
    next_fitting_tree "tree $key of ${source:0:12} does not fit" || return 1
    return 0
  fi
  fallback_commit="$commit" fallback_key="$key"
  echo "::notice title=cmux-tui client::resolve had no fallback tree; found tree $key of ${source:-?} (published by $commit) now"
}
# Nothing is published or building the tree, and the search found no older one: request the tree
# (request-tree-publish.sh: cmux-tui-tree-request.yml, then cmux-tui-artifacts.yml on the branch), wait up to
# CMUX_TUI_TREE_SELF_REQUEST_WAIT_SECONDS (default 1500, inside the nightly's 30 min bound) for the build
# commit's tree, and search for an older one again. Sets cmux_tui_commit, client_key and tree_used.
# Last-resort local universal fallback for RC builds (client_arch=universal): when remote universal
# publication stalls or fails (RC run 49401538246 threw away a 62-min build after its sibling artifacts run
# 49401538525 queued 75+ min), build this exact commit's universal client set locally instead of aborting.
in_run_universal_fallback() {
  [[ "${CMUX_TUI_TREE_IN_RUN:-on}" != off && "$client_arch" == universal ]] || return 1
  [[ -f scripts/cmux-next/build-cmux-tui-client.sh ]] || return 1
  grep -q -- '--arch' scripts/cmux-next/build-cmux-tui-client.sh || return 1
  echo "::warning title=cmux-tui client::no published universal cmux-tui tree is available; building universal client set locally (build-cmux-tui-client.sh --arch universal)" >&2
  local path=""
  path="$(CARGO_PROFILE_RELEASE_CODEGEN_UNITS="${CMUX_TUI_IN_RUN_CODEGEN_UNITS:-256}" CARGO_PROFILE_RELEASE_LTO=off \
    CARGO_PROFILE_RELEASE_INCREMENTAL=true CARGO_INCREMENTAL=1 \
    RUSTC_WRAPPER="$PWD/scripts/ci/nightly-steps/rustc-parallel-acpmux.sh" \
    CARGO_BUILD_RUSTC_WRAPPER="$PWD/scripts/ci/nightly-steps/rustc-parallel-acpmux.sh" \
    bash scripts/cmux-next/build-cmux-tui-client.sh --arch universal --print-path | tail -n 1)" || return 1
  [[ -x "$path" ]] || return 1
  if command -v lipo >/dev/null 2>&1; then
    lipo "$path" -verify_arch arm64 >/dev/null 2>&1 \
      && lipo "$path" -verify_arch x86_64 >/dev/null 2>&1 \
      || { echo "::error title=cmux-tui client::local universal fallback build $path is missing arm64 or x86_64 slice" >&2; return 1; }
  fi
  in_run_path="$path"
  cmux_tui_commit="$(git rev-parse HEAD)"
  client_key="$CMUX_TUI_CLIENT_KEY"
  tree_used=in-run
  echo "::notice title=cmux-tui client::universal tree $CMUX_TUI_CLIENT_KEY was unavailable remotely; bundling locally built universal client set from ${cmux_tui_commit:0:12} (in-run tree)"
}
request_own_tree() {
  local wait_s="${CMUX_TUI_TREE_SELF_REQUEST_WAIT_SECONDS:-1500}"
  if [[ "$wait_s" =~ ^[0-9]+$ ]] && (( wait_s > 0 )) && (( ${#c[@]} > 0 )) \
    && scripts/cmux-next/request-tree-publish.sh "$CMUX_TUI_CLIENT_KEY" "${c[${#c[@]}-1]}"; then
    if cmux_tui_commit="$(unreadable_checks=0 await_tree "$wait_s")"; then
      echo "::warning title=cmux-tui client::tree $CMUX_TUI_CLIENT_KEY was not published and had no publisher; this nightly requested one and bundles it"
      tree_used=exact
      return 0
    fi
    if search_fallback_now "the requested publisher of tree $CMUX_TUI_CLIENT_KEY ended"; then
      cmux_tui_commit="$fallback_commit" client_key="$fallback_key" tree_used=fallback
      return 0
    fi
  fi
  in_run_universal_fallback
}
# A successful prefetch already found and installed this exact tree beside the compile. The receipt
# only avoids repeating discovery: install_client still verifies the commit and all required companions.
# A malformed or other-key receipt is a miss, including after a reused runner or a changed build ref.
prefetched_exact_commit() {
  local receipt="$RUNNER_TEMP/cmux-tui-prefetch/exact.out" key commit extra
  [[ -f "$receipt" ]] && read -r key commit extra <"$receipt" || return 1
  [[ "$key" == "$CMUX_TUI_CLIENT_KEY" && "$key" =~ ^[0-9a-f]{40}$ && "$commit" =~ ^[0-9a-f]{40}$ && -z "$extra" ]] || return 1
  printf '%s\n' "$commit"
}
# The in-run tree (RFD 0021's end state). Leo, 2026-12-10: "ok in these cases i hope you're just building off
# the latest". The build commit is always the tip (resolve-tree-pending.sh); when the tip's tree is not
# published at one look, this installs the client set the run built from the tip beside the compile
# (app-prefetch-pending-cmux-tui.sh in-run, build-cmux-tui-client.sh), or builds it here when that never
# started, instead of waiting for the tree or taking an older one. Its version file names the tip and its
# own tree key, which is what require-app-cmux-tui-tree.sh and await-tree-marker.sh accept for it.
# arm64 only (the host builds its own arch); CMUX_TUI_TREE_IN_RUN=off keeps the wait below.
in_run_path=""
in_run_client() {
  [[ "${CMUX_TUI_TREE_IN_RUN:-on}" != off && "$client_arch" == arm64 ]] || return 1
  local dir="${RUNNER_TEMP:-/nonexistent}/cmux-tui-prefetch" state="${RUNNER_TEMP:-/nonexistent}/nightly-helper-builds" path=""
  if [[ -n "${RUNNER_TEMP:-}" && -f "$state/cmux-tui-in-run.pid" ]]; then
    echo "joining the in-run cmux-tui client build started beside the compile" >&2
    python3 scripts/ci/background_build.py join --state "$state" cmux-tui-in-run \
      --timeout "${CMUX_TUI_TREE_IN_RUN_JOIN_SECONDS:-2400}" 2>&1 | tail -n 40 | sed 's/^::error::/::warning::/' >&2 || true
    [[ -s "$dir/in-run.out" ]] && path="$(tail -n 1 "$dir/in-run.out")"
    [[ -f "$path" ]] || { echo "::warning title=cmux-tui client::the in-run client build beside the compile failed" >&2; return 1; }
  else
    echo "building the build commit's cmux-tui client set here (build-cmux-tui-client.sh)" >&2
    # The same warm build as app-prefetch-pending-cmux-tui.sh in-run (tree-keyed output, its in-run profile).
    path="$(CARGO_PROFILE_RELEASE_CODEGEN_UNITS="${CMUX_TUI_IN_RUN_CODEGEN_UNITS:-256}" CARGO_PROFILE_RELEASE_LTO=off \
      CARGO_PROFILE_RELEASE_INCREMENTAL=true CARGO_INCREMENTAL=1 RUSTC_WRAPPER="$PWD/scripts/ci/nightly-steps/rustc-parallel-acpmux.sh" CARGO_BUILD_RUSTC_WRAPPER="$PWD/scripts/ci/nightly-steps/rustc-parallel-acpmux.sh" \
      bash scripts/cmux-next/build-cmux-tui-client.sh --print-path | tail -n 1)" || return 1
  fi
  [[ -x "$path" ]] || return 1
  in_run_path="$path"
}
# take_exact_or_in_run: the tip's tree if one look finds it, else the in-run client set. Sets
# cmux_tui_commit, client_key and tree_used; fails (the wait below then runs) only when neither is there.
take_exact_or_in_run() {
  [[ "${CMUX_TUI_TREE_IN_RUN:-on}" != off && "$client_arch" == arm64 ]] || return 1
  read -r -a c < <(printf '%s\n' "$TREE_CANDIDATES")
  if cmux_tui_commit="$(await_tree 0)"; then
    echo "::notice title=cmux-tui client::exact tree $CMUX_TUI_CLIENT_KEY is available (${cmux_tui_commit:0:12})"
    return 0
  fi
  cmux_tui_commit=""
  in_run_client || return 1
  cmux_tui_commit="$(git rev-parse HEAD)" client_key="$CMUX_TUI_CLIENT_KEY" tree_used=in-run
  echo "::notice title=cmux-tui client::tree $CMUX_TUI_CLIENT_KEY of the build commit is not published yet; bundling the client set this run built from ${cmux_tui_commit:0:12} (in-run tree)"
}
if [[ "$TREE_PENDING" == true ]] && cmux_tui_commit="$(prefetched_exact_commit)"; then
  echo "::notice title=cmux-tui client::exact tree $CMUX_TUI_CLIENT_KEY was verified by prefetch (${cmux_tui_commit:0:12}); skipping tree discovery"
elif [[ "$TREE_PENDING" == true ]] && take_exact_or_in_run; then
  :
elif [[ "$TREE_PENDING" == true ]]; then
  read -r -a c < <(printf '%s\n' "$TREE_CANDIDATES")
  cmux_tui_commit=""
  fallback_commit="" fallback_key=""
  read -r fallback_commit fallback_key _ < <(printf '%s\n' "${TREE_FALLBACK:-}") || true
  if ! [[ "$fallback_commit" =~ ^[0-9a-f]{40}$ && "$fallback_key" =~ ^[0-9a-f]{40}$ ]]; then
    fallback_commit="" fallback_key=""
    # The exact tree may have landed during compilation. Check it before joining or starting a
    # potentially expensive search for an older tree. Preserve the normal wait on a miss.
    if cmux_tui_commit="$(await_tree 0)"; then
      echo "::notice title=cmux-tui client::exact tree $CMUX_TUI_CLIENT_KEY is now available (${cmux_tui_commit:0:12})"
    else
      search_fallback_now "TREE_FALLBACK='${TREE_FALLBACK:-}'" || true
    fi
  fi
  if [[ "$cmux_tui_commit" =~ ^[0-9a-f]{40}$ && -z "$fallback_commit" ]]; then
    : # Exact discovery succeeded; continue to the normal verified install.
  elif [[ "${CMUX_TUI_TREE_CLIENT_FALLBACK:-on}" != off && "$fallback_commit" =~ ^[0-9a-f]{40}$ && "$fallback_key" =~ ^[0-9a-f]{40}$ ]]; then
    if cmux_tui_commit="$(CMUX_TUI_TREE_CLIENT_REBUILD_ENDS="$rebuild_ends" CMUX_TUI_TREE_CLIENT_FAILED_ENDS="$failed_ends" CMUX_TUI_TREE_CLIENT_COMPILING_ENDS="$compiling_ends" await_tree "$wait_now")"; then
      echo "::notice title=cmux-tui client::exact tree $CMUX_TUI_CLIENT_KEY of the build commit, from ${cmux_tui_commit:0:12}"
    else
      cmux_tui_commit="$fallback_commit" client_key="$fallback_key" tree_used=fallback
      echo "::warning title=cmux-tui client::the build commit's tree $CMUX_TUI_CLIENT_KEY is not published within the ${fallback_wait} s bound (${wait_now} s of it here, the rest beside the compile) (or its publisher is rebuilding a failed macOS leg); bundling the newest published tree $fallback_key (published by $fallback_commit) instead"
    fi
  else
    echo "no fallback tree (TREE_FALLBACK='${TREE_FALLBACK:-}', CMUX_TUI_TREE_CLIENT_FALLBACK=${CMUX_TUI_TREE_CLIENT_FALLBACK:-on}); waiting for tree $CMUX_TUI_CLIENT_KEY" >&2
    # No fallback in hand, so an unreadable runs list (a GitHub rate limit) keeps waiting inside the step budget:
    # the two-unreadable bound above is for a wait that has a fallback tree to bundle. NIGHTLY 46565402781
    # (2026-12-01, the first build with #70609 and #70744) failed here after two 403 reads while the artifacts run
    # of its own commit was building the tree.
    # A publisher that failed or is rebuilding a failed macOS leg ends this wait at its first check: the tree
    # lands too late for this Mac, and waiting out the budget on it cost NIGHTLY 48196219702 1799 s.
    # LIVE_PRODUCER_BUDGET (NIGHTLY run 48382413235 and six runs before it, 2026-12-09): the tree's artifacts run was
    # alive and building the whole time (its builds took 33 to 45 min beside a dozen lane dispatches, tree published
    # 70 min after the push), but this wait ended at the 1800 s step budget, failed the signer, and the retry
    # waited again. With no fallback tree the signer has nothing else to do, and await-tree-client.sh already ends
    # the wait when the publisher fails, rebuilds or stops making progress, so a live publisher may take up to
    # CMUX_TUI_TREE_LIVE_PRODUCER_BUDGET_SECONDS (default 5400, inside the job's timeout) from the step's start.
    live_budget="${CMUX_TUI_TREE_LIVE_PRODUCER_BUDGET_SECONDS:-5400}"
    [[ "$live_budget" =~ ^[0-9]+$ ]] || { echo "error: CMUX_TUI_TREE_LIVE_PRODUCER_BUDGET_SECONDS must be whole seconds" >&2; exit 2; }
    live_budget=$((10#$live_budget))
    (( live_budget <= wait_budget )) || wait_budget=$live_budget
    if ! cmux_tui_commit="$(CMUX_TUI_TREE_CLIENT_REBUILD_ENDS="$rebuild_ends" CMUX_TUI_TREE_CLIENT_FAILED_ENDS="$failed_ends" unreadable_checks=0 await_tree)"; then
      tree_miss=1
      if search_fallback_now "the wait for tree $CMUX_TUI_CLIENT_KEY failed"; then
        cmux_tui_commit="$fallback_commit" client_key="$fallback_key" tree_used=fallback
        echo "::warning title=cmux-tui client::the build commit's tree $CMUX_TUI_CLIENT_KEY will not be published; bundling the newest published tree $fallback_key (published by $fallback_commit) instead"
      else
        # No tree, no fallback and no publisher: ask for one and wait for it inside the nightly's bound
        # (NIGHTLY 46157002388 and every nightly after it failed here for 100+ min until a person dispatched).
        request_own_tree || exit 1
      fi
    fi
  fi
fi
[[ "$cmux_tui_commit" =~ ^[0-9a-f]{40}$ ]] || { echo "resolve-nightly-cmux-tui-client produced no commit" >&2; exit 1; }
# The prefetch "Fetch the resolved cmux-tui tree companions" (app-fetch-tree-companions.sh), or while the
# tree publishes "Prefetch the cmux-tui client while the tree publishes" (app-prefetch-pending-cmux-tui.sh),
# started beside the compile. A failed or unfinished one is ended and its cache dropped, so the install
# below downloads everything itself, as it did without it. A pending tree's prefetch waits for the tree as
# await-tree-client.sh above did, so by now it is at most one 20 s poll behind: 60 s more for it.
state="$RUNNER_TEMP/nightly-helper-builds"
join_timeout=120
[[ "$TREE_PENDING" == true ]] && join_timeout=180
if [[ "$tree_used" == fallback || "$tree_used" == in-run ]] && [[ -f "$state/cmux-tui-client.pid" ]]; then
  # The pending prefetch waits for the tip's tree, which this build no longer installs. Only it:
  # other helpers (webview-checks) are joined later.
  python3 scripts/ci/background_build.py stop --state "$state" cmux-tui-client
  rm -rf "${CMUX_TUI_CLIENT_CACHE:?}"
elif [[ -f "$state/cmux-tui-client.pid" ]]; then
  set +e
  python3 scripts/ci/background_build.py join --state "$state" cmux-tui-client --timeout "$join_timeout" 2>&1 \
    | sed 's/^::error::/::warning::/'
  joined=${PIPESTATUS[0]}
  set -e
  if [[ "$joined" -ne 0 ]]; then
    python3 scripts/ci/background_build.py stop --state "$state"
    rm -rf "${CMUX_TUI_CLIENT_CACHE:?}"
  fi
fi
install_client() {
  if [[ "$tree_used" == in-run ]]; then
    CMUX_TUI_CLIENT_LOCAL="$in_run_path" ./scripts/install-cmux-tui-client.sh "$app" \
      --arch "$client_arch" --require-capability wireguard-hub --require-acpmux || return 1
    # The local install takes the companions staged beside the binary (or folds them into it), but does
    # not enforce them the way --require-companions does for a manifest: check the set here.
    local companion
    for companion in cmux-tui-host cmux-cloud-plugin cmux-holder; do
      [[ -e "$app/Contents/Resources/bin/$companion" ]] || { echo "::error title=cmux-tui client::the in-run client set installed no bin/$companion" >&2; return 1; }
    done
    return 0
  fi
  CMUX_TUI_CLIENT_LOCAL="" ./scripts/install-cmux-tui-client.sh \
    "$app" \
    --arch "$client_arch" \
    --manifest-url "https://files.cmux.com/cmux-tui/${cmux_tui_commit}/manifest.json" \
    --expected-commit "$cmux_tui_commit" \
    --require-capability wireguard-hub \
    --require-acpmux \
    --require-companions
}
static_capabilities() {
  ./scripts/cmux-next/check-daemon-capabilities.sh --static-only --binary "$app/Contents/Resources/bin/cmux-tui"
}
# A fallback tree also has to serve every capability this app's tree needs: run 44975559258 bundled
# a tree from before language-packs-v1 (#45928), and the static check below failed the nightly
# instead of taking the tip's tree.
# A refused fallback used to wait the rest of the 1800 s budget for the build commit's tree (run
# 46250330635, 2026-11-29: refused on check-app-capability-references.py, which no tree fixes). Now: this
# app failing that check fails at once; else the next installable tree (next_fitting_tree, the tick's own
# answer, once); else the build commit's tree within CMUX_TUI_TREE_REJECTED_FALLBACK_WAIT_SECONDS (default
# 240, the bound the first wait has). Patch for the signing Mac's time; the root fix is the shared check
# the tick, the resolver and this step ask, so a promoted commit's fallback passes here.
rejected_wait="${CMUX_TUI_TREE_REJECTED_FALLBACK_WAIT_SECONDS:-240}"
[[ "$rejected_wait" =~ ^[0-9]+$ ]] || { echo "error: CMUX_TUI_TREE_REJECTED_FALLBACK_WAIT_SECONDS must be whole seconds" >&2; exit 2; }
if [[ "$tree_used" == fallback ]] && ! { install_client && static_capabilities && client_contract; }; then
  # A fallback tree the installer refuses (an older tree without a required capability), or one
  # missing a capability this app needs.
  rejected_keys+=" $client_key"
  fail_if_no_tree_fits
  echo "::warning title=cmux-tui client::the fallback tree $client_key did not install or lacks a needed capability; taking the next installable tree, else the build commit's tree $CMUX_TUI_CLIENT_KEY within ${rejected_wait} s"
  if next_fitting_tree "the fallback tree $client_key was refused" \
    && cmux_tui_commit="$fallback_commit" client_key="$fallback_key" && install_client && static_capabilities && client_contract; then
    echo "::warning title=cmux-tui client::bundling the next installable tree $client_key (published by $cmux_tui_commit) instead"
  else
    cmux_tui_commit="$(unreadable_checks=0 await_tree "$rejected_wait")" || { echo "::error title=cmux-tui client::no installable cmux-tui tree: the fallback was refused, no other tree fits, and the build commit's tree $CMUX_TUI_CLIENT_KEY was not published within ${rejected_wait} s" >&2; exit 1; }
    client_key="$CMUX_TUI_CLIENT_KEY" tree_used=exact
    [[ "$cmux_tui_commit" =~ ^[0-9a-f]{40}$ ]] || { echo "await-tree-client.sh produced no commit" >&2; exit 1; }
    install_client
  fi
elif [[ "$tree_used" != fallback ]]; then
  install_client
fi
# The client and its SSH payloads arrive after the strip above, so
# strip again; already-stripped binaries are unchanged. bin/cmux-tui and
# bin/acpmux are symlinks to bin/cmux.
./scripts/strip-release-bundle.sh "$app"
./scripts/cmux-next/write-cmux-tui-version.sh "$app" "$cmux_tui_commit" "$client_key"
static_capabilities
contract_note=""
if [[ "$tree_used" == fallback ]]; then
  # The proof require-app-cmux-tui-tree.sh reads at publish: this binary answered --contract with every
  # command of this commit's list (the digest names the list it was held to).
  client_contract
  contract_digest="$(python3 -I scripts/ci/app_client_contract.py digest --repo .)"
  [[ "$contract_digest" =~ ^[0-9a-f]{64}$ ]] || { echo "::error title=cmux-tui client::app_client_contract.py digest printed no digest" >&2; exit 1; }
  # No bin folder: nothing was installed (a stubbed install); the publish gate then finds no proof and refuses.
  [[ ! -d "$app/Contents/Resources/bin" ]] || printf 'contract_serves=%s\n' "$contract_digest" >> "$app/Contents/Resources/bin/cmux-tui.version"
  contract_note="an older tree, bundled because its client serves every cmux subcommand this app spawns (cmux --contract, list ${contract_digest:0:12})"
  echo "::notice title=cmux-tui client::$contract_note"
fi
# Which tree shipped: the marker gate (await-tree-marker.sh) reads key= to accept a fallback tree.
echo "cmux-tui client: $tree_used tree $client_key from $cmux_tui_commit (build commit's tree: ${CMUX_TUI_CLIENT_KEY:-none})"
{
  echo "### cmux-tui client bundled"
  echo "- $tree_used tree \`$client_key\`, client of \`$cmux_tui_commit\`"
  [[ "$tree_used" != fallback ]] || echo "- the build commit's tree \`$CMUX_TUI_CLIENT_KEY\` was not published yet"
  [[ -z "$contract_note" ]] || echo "- $contract_note"
} >> "${GITHUB_STEP_SUMMARY:-/dev/null}"
{
  echo "commit=$cmux_tui_commit"
  echo "key=$client_key"
  echo "tree=$tree_used"
} >> "$GITHUB_OUTPUT"
