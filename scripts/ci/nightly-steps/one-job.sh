#!/usr/bin/env bash
# nightly.yml nightly-next-one: the hand-offs between the split jobs' steps, in one workspace (no artifacts).
#   one-job.sh paths     before the build: the app path, mktemp under $RUNNER_TEMP, and no keychain an ended
#                        job left (its lease's holder is gone, or no lease and older than any signing job)
#   one-job.sh inputs    after the build: the build number, the Ghostty helper and license trees for prepare
#   one-job.sh signed    after notarization: the verify steps read the signed app restored from its tarball
#   one-job.sh deltas-start   before notarization, with no key and no token: in the background, the keyless
#                        nearest deltas (appcast-with-nearest-deltas.sh prebuild) and the git fetch of the span
#                        the release notes cover, beside the verify steps, the launch smoke and the size budget
# (Why the grace: docs/ci/nightly-workflow-notes/2026-11-28-nightly-next-one-deltas-with-the-feed.md)
#   one-job.sh deltas-join    after them: waits for both; a failed or late one only leaves its work to the
#                        steps that did it before (the keyed appcast step, the release notes step). With
#                        NIGHTLY_NEXT_DELTAS_AFTER_FEED=true it gives an unfinished prebuild a bounded grace
#                        (NIGHTLY_NEXT_PREBUILD_GRACE_SECONDS, 150) so the feed's first item carries its deltas,
#                        then stops it; the post-feed delta step then does its work itself
#   one-job.sh size-budget-join   after the feed: reports the size budget started beside the smoke; red fails it
#   one-job.sh final-dmg the final DMG where verify-final-dmg.sh, the launch smoke and the size budget read it
#   one-job.sh final-dmg-verify-start   the final DMG, attached once (final-dmg-mount.sh) for every check
#                        after it, and verify-final-dmg.sh in the background beside the matrix hand-off upload
#   one-job.sh final-dmg-verify-join    before the launch smoke: waits for that verify; a failure fails the step
#   one-job.sh final-feed after the keyed appcast step: this build's appcast and deltas beside it
#   one-job.sh source    publish-nightly's "Select the build to publish", for this job's own build only
#   one-job.sh wipe      last: this job's temp files and copies, and its hold on the kept tree; the workspace
#                        stays for the next warm build
set -euo pipefail
{ set +x; } 2>/dev/null  # signing/notary secrets: never in an xtrace (tests/test_secret_scripts_never_trace.py)
case "${1:-}" in
  paths)
    # One thin variant per job: arm64, or x86_64 for the Intel NIGHTLY NEXT that follows it (Leo, 2026-12-10:
    # "we want cmux next to build an intel nightly").
    python3 -c 'import json, sys; sys.exit(json.loads(sys.argv[1]) not in (["arm64"], ["x86_64"]))' "$VARIANTS" \
      || { echo "nightly-next-one builds one thin variant (arm64 or x86_64), not $VARIANTS" >&2; exit 1; }
    { echo "CHANNEL_APP_PATH=build-universal/Build/Products/Release/$APP_NAME.app"; echo "TMPDIR=$RUNNER_TEMP"; } >> "$GITHUB_ENV"
    # The keyless prebuild's deltas outlive this job for nightly-next-deltas, the job after the feed that signs them
    # when it lands on this Mac (its `done` names the build and the DMG's digest; anything else is rebuilt there).
    echo "NIGHTLY_NEXT_PREBUILT=$HOME/.cmux-nightly-next-prebuilt" >> "$GITHUB_ENV"
    # Only a keychain whose job ended (its lease's holder is gone, or no lease and older than any signing job): a
    # packed sibling signing job's keychain is live (run 48218940652 lost its keychain this way). KEYCHAIN_LEASE.
    # shellcheck source=../lib/signing-runtime-guard.sh
    source "$(dirname "${BASH_SOURCE[0]}")/../lib/signing-runtime-guard.sh"
    cmux_signing_keychain_sweep "${CMUX_KEYCHAIN_DIR:-$HOME/Library/Keychains}" "${CMUX_SECURITY_TOOL:-security}"
    ;;
  inputs)
    [[ "$BUILD" =~ ^[0-9]+$ ]] || { echo "no daemon build: $BUILD" >&2; exit 1; }
    { echo "NIGHTLY_BUILD=$BUILD"; echo "NIGHTLY_MARKETING_VERSION=$VERSION"; } >> "$GITHUB_ENV"
    mkdir -p nightly-inputs/ghostty nightly-inputs/license-trees
    install -m 755 nightly-helper/ghostty nightly-inputs/ghostty/ghostty
    cp -R "$RUNNER_TEMP"/source-archive/*-licenses nightly-inputs/license-trees/
    ;;
  signed)
    { echo "CHANNEL_APP_PATH=signed/$APP_NAME.app"; echo "STAPLED_APP_FALLBACK_ID=$FALLBACK"; } >> "$GITHUB_ENV"
    ;;
  bases-start)
    # Before the notary wait: the earlier builds' DMGs and the notes span need neither the notarized DMG nor a key.
    state="$RUNNER_TEMP/nightly-helper-builds"
    [ -z "${SPARKLE_PRIVATE_KEY:-}${NEXT_SPARKLE_PRIVATE_KEY:-}${GH_TOKEN:-}${GITHUB_TOKEN:-}" ] \
      || { echo "error: the background work beside the notary wait gets no key and no token" >&2; exit 1; }
    if [ "$TRACK" = nightly-next ] && grep -q '"${1:-}" = bases' scripts/ci/nightly-steps/appcast-with-nearest-deltas.sh 2>/dev/null; then
      python3 "$PUBLISH_TOOLING/ci/background_build.py" start --state "$state" nearest-bases -- \
        bash scripts/ci/nightly-steps/appcast-with-nearest-deltas.sh bases
    fi
    if [ "$SHOULD_PUBLISH" = true ] && [[ "$NOTES_HEAD" =~ ^[0-9a-f]{40}$ ]] && [ -f scripts/cmux-next/fetch-release-notes-span.sh ]; then
      python3 "$PUBLISH_TOOLING/ci/background_build.py" start --state "$state" notes-span -- \
        bash "$PUBLISH_TOOLING/ci/nightly-steps/publish-prepare-release-notes.sh" prefetch
    fi
    ;;
  deltas-start-early)
    # Fired from notarize-nightly-dmg.sh right after Round 1 staples $APP_PATH and Round 2 deletes its
    # signing keychain, so BinaryDelta runs during the ~5 min Round 2 Apple notarization wait instead of
    # stalling deltas-join for 150 s before the Sparkle feed write.
    state="$RUNNER_TEMP/nightly-helper-builds"
    [ -z "${SPARKLE_PRIVATE_KEY:-}${NEXT_SPARKLE_PRIVATE_KEY:-}${GH_TOKEN:-}${GITHUB_TOKEN:-}${ASC_API_KEY_P8_BASE64:-}${APPLE_CERTIFICATE_BASE64:-}" ] \
      || { echo "error: early delta prebuild must run without secrets or tokens" >&2; exit 1; }
    if [ -f "$state/nearest-deltas.pid" ]; then
      exit 0
    fi
    if [ -f "$state/nearest-bases.pid" ]; then
      python3 "$PUBLISH_TOOLING/ci/background_build.py" join --state "$state" nearest-bases --timeout 90 \
        || python3 "$PUBLISH_TOOLING/ci/background_build.py" stop --state "$state" nearest-bases || true
    fi
    if [ "$TRACK" = nightly-next ] && [ -n "${CMUX_STAPLED_APP_PATH:-}" ] && [ -f "$CMUX_STAPLED_APP_PATH/Contents/CodeResources" ] \
        && grep -q '"${1:-}" = prebuild' scripts/ci/nightly-steps/appcast-with-nearest-deltas.sh 2>/dev/null \
        && grep -q 'app-done' scripts/ci/nightly-steps/appcast-with-nearest-deltas.sh 2>/dev/null; then
      python3 "$PUBLISH_TOOLING/ci/background_build.py" start --state "$state" nearest-deltas -- \
        env SPARKLE_NEW_APP_DIR="$CMUX_STAPLED_APP_PATH" \
        bash scripts/ci/nightly-steps/appcast-with-nearest-deltas.sh prebuild
    fi
    ;;
  deltas-start)
    state="$RUNNER_TEMP/nightly-helper-builds"
    [ -z "${SPARKLE_PRIVATE_KEY:-}${NEXT_SPARKLE_PRIVATE_KEY:-}${GH_TOKEN:-}${GITHUB_TOKEN:-}" ] \
      || { echo "error: the background work beside the bundle's checks gets no key and no token" >&2; exit 1; }
    if [ -f "$state/nearest-deltas.pid" ]; then
      echo "nearest-deltas already started during stapled-app notarization"
    else
      # The bases fetch started beside the notary wait: take its bases (a failed or slow one is stopped and the
      # prebuild fetches its own).
      if [ -f "$state/nearest-bases.pid" ]; then
        python3 "$PUBLISH_TOOLING/ci/background_build.py" join --state "$state" nearest-bases --timeout 90 \
          || python3 "$PUBLISH_TOOLING/ci/background_build.py" stop --state "$state" nearest-bases || true
      fi
      # A build tree from before the keyless prebuild builds its deltas in the keyed step, as before.
      if [ "$TRACK" = nightly-next ] && grep -q '"${1:-}" = prebuild' scripts/ci/nightly-steps/appcast-with-nearest-deltas.sh 2>/dev/null; then
        python3 "$PUBLISH_TOOLING/ci/background_build.py" start --state "$state" nearest-deltas -- \
          bash scripts/ci/nightly-steps/appcast-with-nearest-deltas.sh prebuild
      fi
    fi
    if [ "$SHOULD_PUBLISH" = true ] && [[ "$NOTES_HEAD" =~ ^[0-9a-f]{40}$ ]] && [ -f scripts/cmux-next/fetch-release-notes-span.sh ] \
        && [ ! -f "$state/notes-span.pid" ]; then
      python3 "$PUBLISH_TOOLING/ci/background_build.py" start --state "$state" notes-span -- \
        bash "$PUBLISH_TOOLING/ci/nightly-steps/publish-prepare-release-notes.sh" prefetch
    fi
    ;;
  deltas-join)
    state="$RUNNER_TEMP/nightly-helper-builds"
    detach_pid=
    for name in nearest-bases nearest-deltas notes-span; do
      [ -f "$state/$name.pid" ] || continue
      if [ "$name" = nearest-deltas ] && [ "${NIGHTLY_NEXT_DELTAS_AFTER_FEED:-}" = true ] && [ ! -f "$state/$name.status" ]; then
        # Verify and smoke have finished. Only a running size report can still need the shared mount.
        # BinaryDelta uses separate copies, so overlap detach retries with the grace (job 151884094876).
        if [ -n "${CMUX_FINAL_DMG_MOUNT:-}" ] && { [ ! -f "$state/size-budget.pid" ] || [ -f "$state/size-budget.status" ]; }; then
          bash "$(dirname "$0")/final-dmg-mount.sh" detach &
          detach_pid=$!
          trap 'wait "$detach_pid" || true' EXIT
        fi
        # A bounded grace, so the pushed build carries its nearest deltas (ask-1f1e9b8ec5): stopped at once, the
        # prebuild never made the feed (job 140827486829: stopped 98 s in, about 1 min short).
        if python3 "$PUBLISH_TOOLING/ci/background_build.py" join --state "$state" "$name" \
            --timeout "${NIGHTLY_NEXT_PREBUILD_GRACE_SECONDS:-150}" 2>&1 | sed 's/^::error::/::notice::/'; then
          continue
        fi
        python3 "$PUBLISH_TOOLING/ci/background_build.py" stop --state "$state" "$name"
        echo "::notice title=nightly-next $name::the prebuild did not finish beside the checks; the deltas after the feed build it"
        # Where the window went (run 47451759537 stopped it with no line of its log shown).
        echo "::group::$name so far"; tail -n 60 "$state/$name.log" 2>/dev/null | sed 's/^::/: :/' || true; echo "::endgroup::"
        continue
      fi
      if ! python3 "$PUBLISH_TOOLING/ci/background_build.py" join --state "$state" "$name" --timeout "${DELTAS_JOIN_SECONDS:-900}"; then
        python3 "$PUBLISH_TOOLING/ci/background_build.py" stop --state "$state" "$name"
        echo "::warning title=nightly-next $name::the background $name did not finish; the step that did it before does it"
      fi
    done
    # The advisory size report must not outlive the unkeyed checks (run 48971206908). Keep any completed
    # receipt for the post-feed step, but stop this job's unfinished report before the Sparkle process fence.
    if [ -f "$state/size-budget.pid" ] && [ ! -f "$state/size-budget.status" ]; then
      python3 "$PUBLISH_TOOLING/ci/background_build.py" stop --state "$state" size-budget
      echo "::notice title=nightly bundle size::Stopped the unfinished advisory report before the Sparkle key"
    fi
    # The keyed appcast step attaches the final DMG itself, so the one mount (final-dmg-verify-start) goes before it.
    if [ -n "$detach_pid" ]; then
      trap - EXIT
      wait "$detach_pid"
    else
      bash "$(dirname "$0")/final-dmg-mount.sh" detach
    fi
    ;;
  size-budget-join)
    # After the feed ("Bundle size budget"): the size budget started beside the smoke. A red or late one fails this
    # step, never the feed. An older workflow's deltas join may have read it already (BUDGET_RESULT).
    state="$RUNNER_TEMP/nightly-helper-builds"
    if [ -f "$state/size-budget.pid" ]; then
      if ! python3 "$PUBLISH_TOOLING/ci/background_build.py" join --state "$state" size-budget \
          --timeout "${SIZE_BUDGET_JOIN_SECONDS:-240}"; then
        python3 "$PUBLISH_TOOLING/ci/background_build.py" stop --state "$state" size-budget
        echo "::error::the bundle size budget failed or did not finish (its log is above)"
        exit 1
      fi
    elif [ "${BUDGET_RESULT:-}" = failed ]; then
      echo "::error::the bundle size budget failed (its log is in the delta wait step)"
      exit 1
    fi
    ;;
  final-dmg)
    mkdir -p final-dmg
    # These are large verified images on the same workspace volume. APFS clones
    # avoid rewriting their bytes while keeping independent paths for the consumers.
    cp -c "$CHANNEL_DMG_PREFIX"-*.dmg final-dmg/ 2>/dev/null || cp "$CHANNEL_DMG_PREFIX"-*.dmg final-dmg/
    ;;
  final-dmg-verify-start)
    # One attach of the final DMG (and one hdiutil checksum pass) for the verify, the launch smoke, the acpmux soak
    # and the size budget: each attached it again, and the size budget's attach beside the smoke's was refused
    # ("attach failed - Resource busy", run 47706480801). The verify (about 1 min of codesign, spctl and notice
    # reads, no network) runs beside the matrix hand-off upload (about 1.5 min of network), not before it.
    bash "$0" final-dmg
    lines="$(bash "$(dirname "$0")/final-dmg-mount.sh" attach "final-dmg/${CHANNEL_DMG_PREFIX}-${NIGHTLY_VARIANT}.dmg")"
    while IFS= read -r line; do
      export "${line?}"
      printf '%s\n' "$line" >> "${GITHUB_ENV:-/dev/null}"
    done < <(printf '%s\n' "$lines")
    python3 "$(dirname "$0")/../background_build.py" start --state "$RUNNER_TEMP/nightly-helper-builds" verify-final-dmg \
      -- bash "$(dirname "$0")/verify-final-dmg.sh"
    ;;
  final-dmg-verify-join)
    # A resume (nom_runner --resume) past final-dmg-verify-start begins with no verify running and no mount: start
    # both again here, then join, so a resumed nightly verifies the DMG instead of failing the join.
    if [ -f "$RUNNER_TEMP/nightly-helper-builds/verify-final-dmg.pid" ]; then :
    else bash "$0" final-dmg-verify-start
    fi
    python3 "$(dirname "$0")/../background_build.py" join --state "$RUNNER_TEMP/nightly-helper-builds" verify-final-dmg \
      --timeout "${VERIFY_JOIN_SECONDS:-900}"
    ;;
  final-feed)
    cp appcast*.xml final-dmg/
    # This build's deltas (appcast-with-nearest-deltas.sh), never one a past build left in the kept workspace.
    for delta in "$CHANNEL_DMG_PREFIX"-*-"$NIGHTLY_BUILD"-*.delta; do
      if [ -f "$delta" ]; then cp "$delta" final-dmg/; fi
    done
    ;;
  source)
    [[ "$NIGHTLY_BUILD" =~ ^[0-9]+$ && "$BUILD_SHA" =~ ^[0-9a-f]{40}$ ]] || { echo "invalid build $NIGHTLY_BUILD at $BUILD_SHA" >&2; exit 1; }
    # BUILD_SHA is local to this step. Give wipe the exact SHA selected for publication.
    echo "CMUX_NIGHTLY_PRODUCT_SHA=$BUILD_SHA" >> "$GITHUB_ENV"
    # nightly-out (and cef-runtime, language-packs): what publish-nightly downloads, from this workspace.
    mkdir -p nightly-out publish-handoff
    # RFD 0217 (Leo, 2026-12-11: "signer only signs, compile anywhere"): nightly-next-one-publish publishes on a pool
    # runner from the hand-off artifact. It gets these outputs and the build's NIGHTLY_*/CHANNEL_* job environment
    # (one line each, no key, token or secret names) from here.
    env | LC_ALL=C sort | grep -E '^(NIGHTLY|CHANNEL)_[A-Z0-9_]*=' \
      | grep -vE '^[A-Z0-9_]*(KEY|TOKEN|SECRET|PASSWORD|P12)[A-Z0-9_]*=' \
      | grep -vE '^(NIGHTLY_NEXT_PREBUILT|CHANNEL_APP_PATH)=' > publish-handoff/publish.env || true
    cp -c final-dmg/* remote-daemon-assets/cmuxd-remote-* nightly-out/ 2>/dev/null || \
      cp final-dmg/* remote-daemon-assets/cmuxd-remote-* nightly-out/
    # The Computer Use helper check, where the signed bundle exists: nightly-next-one-publish (a Linux pool runner, no
    # app, no hdiutil) verifies this record against each DMG's sha256 and refuses without it. A failure here leaves
    # no record, which the publisher refuses; it does not stop this hand-off.
    bash "$(dirname "$0")/publish-require-computer-use-helper.sh" attest ||
      echo "::warning::the Computer Use helper record was not written; the publisher will refuse this build"
    if [ "$CEF" = true ]; then
      cp -c -R "$RUNNER_TEMP/cef-runtime" cef-runtime 2>/dev/null || { rm -rf cef-runtime; cp -R "$RUNNER_TEMP/cef-runtime" cef-runtime; }
    fi
    # The packs and their pin only (not the split's stage/), as the language-packs artifact carries.
    if [ "${LANGUAGE_PACKS:-false}" = true ]; then
      mkdir -p language-packs
      cp -c "$RUNNER_TEMP"/language-packs/*.tar.zst "$RUNNER_TEMP/language-packs/language-packs.json" language-packs/ 2>/dev/null || \
        cp "$RUNNER_TEMP"/language-packs/*.tar.zst "$RUNNER_TEMP/language-packs/language-packs.json" language-packs/
      # The tool packs (tool-packs.py, sign-cmux-bundle.sh 4c) sit in its tools/ when the app has them.
      if [ -f "$RUNNER_TEMP/language-packs/tools/tool-packs.json" ]; then
        mkdir -p language-packs/tools
        cp -c "$RUNNER_TEMP"/language-packs/tools/*.tar.zst "$RUNNER_TEMP/language-packs/tools/tool-packs.json" language-packs/tools/ 2>/dev/null || \
          cp "$RUNNER_TEMP"/language-packs/tools/*.tar.zst "$RUNNER_TEMP/language-packs/tools/tool-packs.json" language-packs/tools/
      fi
    fi
    printf '%s\n' source=own "build=$NIGHTLY_BUILD" "build_sha=$BUILD_SHA" "build_short_sha=${BUILD_SHA:0:7}" \
      "tip_sha=$TIP_SHA" "behind=$BEHIND" "behind_hours=$BEHIND_HOURS" "variant_pattern=cmux-nightly-variant-*" \
      "tested_pattern=cmux-nightly-tested-*" run_id= "cef=$CEF" "language_packs=${LANGUAGE_PACKS:-false}" \
      language_packs_run= "source_archive=$SOURCE_ARCHIVE" | tee -a "$GITHUB_OUTPUT" > publish-handoff/source-outputs
    ;;
  wipe)
    tmp="${RUNNER_TEMP:-}"
    if [ -n "$tmp" ] && [ -d "$tmp" ] && [ "$tmp" != / ] && [ "$tmp" != "$HOME" ]; then
      # A stopped delta prebuild can leave a DMG mounted under it; rm -rf into a read-only volume fails the job.
      real="$(cd "$tmp" && pwd -P)"  # mount prints resolved paths
      mount | sed -n "s#^/dev/[^ ]* on \($real/.*\) (.*#\1#p" | while IFS= read -r mounted; do
        hdiutil detach "$mounted" -quiet </dev/null || hdiutil detach "$mounted" -force -quiet </dev/null || true
      done
      find "$tmp" -mindepth 1 -maxdepth 1 ! -name '_*' -exec rm -rf {} +
    fi
    # The products stay on the builder for a grace period; only credentials go at once (RUNNER_TEMP, wiped above,
    # holds the keychain and the key files). Leo, 2026-12-11: "throwing away asap is not good. it needs grace
    # periods/etc. i mean, if it built successfully, we often ought to just keep that." The signed app, the final
    # DMG, nightly-out and the tested digests move (same volume: no copy) to CMUX_NIGHTLY_KEEP_DIR/RUN-ATTEMPT-JOB;
    # a confirmed full disk discards the fresh output only after expired products are reclaimed oldest-first.
    preserve_products=false
    if [ "${CMUX_NIGHTLY_KEEP:-on}" != off ] && [ -n "${GITHUB_RUN_ID:-}" ] &&
       { [ -d signed ] || [ -d final-dmg ] || [ -d nightly-out ] || [ -d tested ]; }; then
      status=0
      python3 "$(dirname "$0")/../builder_products.py" nightly || status=$?
      # Only FULL authorizes deletion. A failed move or missing receipt must leave the originals alone.
      if [ "$status" -ne 3 ]; then preserve_products=true; fi
    fi
    if [ "$preserve_products" = false ]; then
      rm -rf signed final-dmg nightly-out tested
    fi
    rm -rf signed-app-handoff nightly-deltas cef-runtime language-packs publish-handoff
    rm -f "${CHANNEL_DMG_PREFIX:-cmux-nightly-next-macos}"-*.delta
    python3 "$(dirname "$0")/../nightly_build_state.py" release || true
    ;;
  *) echo "usage: one-job.sh paths|inputs|signed|final|source|wipe" >&2; exit 2 ;;
esac
