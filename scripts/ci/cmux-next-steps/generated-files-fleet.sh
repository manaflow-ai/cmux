#!/usr/bin/env bash
# cmux-next.yml generated-files-fleet ("cmux-next generated files (Mac fallback)" as a thin waiter): the Mac
# fallback's build, judges, packs, regenerate and verdict run as one cmux-ci step on a fleet Mac the capacity
# ledger admits, beside other work, instead of a runner job that holds a whole mini for 13-24 minutes.
# Leo, 2026-11-29: a runner is "a slot that routes steps to machines granted by capacity" (CI v2, RFD 0030).
#
#   submit  (the mac-gateway runner): submit the step, wait, and copy back the step's outputs, summary, patch
#           and export packs, so the job's upload steps and downstream readers see what the Mac job gave them.
#           No client, fleet unavailable (69) or a queue timeout (75): ran stays empty and the Mac job runs.
#   step    (the fleet Mac): what generated-files did, in its checkout; everything it returns goes into one
#           tarball (--artifact), since a fleet step has no GITHUB_OUTPUT.
# Why: docs/ci/cmux-next-workflow-notes/2026-11-29-generated-files-fleet.md
set -uo pipefail
mode="${1:?usage: generated-files-fleet.sh submit|step [ARGS]}"
shift
ARTIFACT=.build/generated-files-fleet/out.tgz

case "$mode" in
  submit)
    client="${CMUX_CI_CLIENT:-$HOME/.local/bin/cmux-ci}"
    out="${RUNNER_TEMP:?}"
    if ! [[ -x "$client" ]]; then
      echo "::warning title=cmux-next generated files::$client is not installed on runner ${RUNNER_NAME:-?}; the Mac job decides"
      exit 0
    fi
    log="$out/generated-files-fleet.log"
    status=0
    "$client" run --class light --script scripts/ci/cmux-next-steps/generated-files-fleet.sh --ref "${REF:?}" \
      --repo "$GITHUB_REPOSITORY" --timeout "${STEP_TIMEOUT:-3600}" --queue-timeout "${QUEUE_TIMEOUT:-1200}" \
      --artifact "$ARTIFACT" --arg step --arg "event=$GITHUB_EVENT_NAME" --arg "base_pack=${BASE_PACK:-}" \
      --arg "pr_pack=${PR_PACK:-}" --arg "autofixed_ok=${AUTOFIXED_OK:-}" \
      --env "CMUX_CI_XCODE_APP=${CMUX_CI_XCODE_APP:-}" \
      --env "CMUX_CI_REQUIRED_MACOS_SDK_MAJOR=$(case "${CMUX_CI_XCODE_APP:-}" in *Xcode_27*) echo 27 ;; *) echo 26 ;; esac)" 2>&1 | tee "$log" || status=${PIPESTATUS[0]}
    step="$(grep -o -E '\b[0-9a-f]{24}\b' "$log" | head -1 || true)"
    if [[ "$status" == 75 && -n "$step" ]]; then
      "$client" cancel "$step" --reason "generated files: no fleet Mac within the queue timeout" || true
    fi
    # No step id: the controller never took the step (a refusal, no route). 69/75: nothing ran. The Mac job decides.
    if [[ -z "$step" || "$status" == 69 || "$status" == 75 ]]; then
      echo "::warning title=cmux-next generated files::the fleet did not run the step (exit $status, step ${step:-none}); the Mac job decides"
      exit 0
    fi
    echo "ran=true" >> "$GITHUB_OUTPUT"
    back="$out/generated-files-fleet"
    rm -rf "$back" && mkdir -p "$back"
    if "$client" artifact "$step" "$back.tgz" || "$client" artifact --failed "$step" "$back.tgz"; then
      tar -xzf "$back.tgz" -C "$back" || true
    fi
    [[ ! -f "$back/outputs" ]] || cat "$back/outputs" >> "$GITHUB_OUTPUT"
    [[ ! -f "$back/summary.md" ]] || cat "$back/summary.md" >> "$GITHUB_STEP_SUMMARY"
    for dir in generated base-exports pr-exports cmux-next-build-metrics; do
      [[ ! -d "$back/$dir" ]] || { rm -rf "${out:?}/$dir"; mv "$back/$dir" "$out/$dir"; }
    done
    case "$status" in
      124) echo "::error title=cmux-next generated files::the fleet step timed out (step $step)" ;;
    esac
    echo "fleet step $step exited $status"
    exit "$status"
    ;;

  step)
    for kv in "$@"; do
      case "$kv" in
        event=*) GITHUB_EVENT_NAME="${kv#event=}" ;;
        base_pack=*) base_pack="${kv#base_pack=}" ;;
        pr_pack=*) pr_pack="${kv#pr_pack=}" ;;
        autofixed_ok=*) export AUTOFIXED_OK="${kv#autofixed_ok=}" ;;
      esac
    done
    export GITHUB_EVENT_NAME="${GITHUB_EVENT_NAME:-}"
    root="$PWD"
    back="$root/.build/generated-files-fleet"
    rm -rf "$back" && mkdir -p "$back"
    work="$(mktemp -d "${TMPDIR:-/tmp}/generated-files-fleet.XXXXXX")"
    export RUNNER_TEMP="$work" GITHUB_OUTPUT="$back/outputs" GITHUB_STEP_SUMMARY="$back/summary.md"
    : > "$GITHUB_OUTPUT"; : > "$GITHUB_STEP_SUMMARY"
    export PATH="$PATH:/opt/homebrew/bin:/usr/local/bin:$HOME/.cargo/bin" CMUX_NEXT_JOB_BUILT=plain
    pack_back() {
      for dir in generated base-exports pr-exports cmux-next-build-metrics; do
        [[ ! -d "$work/$dir" ]] || cp -R "$work/$dir" "$back/$dir"
      done
      tar -czf "$root/$ARTIFACT.tmp" -C "$back" . && mv "$root/$ARTIFACT.tmp" "$root/$ARTIFACT"
    }
    trap pack_back EXIT

    # The workflow's Select Xcode step exported DEVELOPER_DIR; a fleet step selects without the host default.
    env_file="$work/xcode.env"
    : > "$env_file"
    GITHUB_ENV="$env_file" CMUX_CI_SKIP_XCODE_SELECT=1 ./scripts/select-ci-xcode.sh || exit
    DEVELOPER_DIR="$(sed -n 's/^DEVELOPER_DIR=//p' "$env_file" | tail -n 1)"
    [[ -n "$DEVELOPER_DIR" ]] || { echo "::error::select-ci-xcode.sh chose no Xcode"; exit 1; }
    export DEVELOPER_DIR
    SDKROOT="$(env -u SDKROOT DEVELOPER_DIR="$DEVELOPER_DIR" xcrun --sdk macosx --show-sdk-path 2>/dev/null || true)"
    export SDKROOT

    echo "::group::cmux-next web bundles"
    bash scripts/ci/ensure-web-bundles.sh || exit
    echo "::endgroup::"

    echo "::group::Build package and tests"
    (cd Packages/macOS/CmuxNext && bash ../../../scripts/ci/github-egress-run.sh python3 ../../../scripts/ci/swiftpm_build_metrics.py \
      --role generated-files --output-dir "$work/cmux-next-build-metrics" -- swift build --build-tests) || exit
    echo "::endgroup::"

    actions=success
    (cd Packages/macOS/CmuxNext && CMUX_ACTION_SURFACES_SKIP_BUILD=1 ../../../scripts/cmux-next/judge-action-exports.sh "$PWD") || actions=failure
    catalog="$(sed -n 's/^catalog=//p' "$GITHUB_OUTPUT" | tail -n 1)"
    settings=success
    scripts/cmux-next/check-settings-exports.sh || settings=failure

    if [[ "$base_pack" == true ]]; then
      # The gateway already read the dispatch's base_tier input (this Mac has no event payload).
      GITHUB_EVENT_NAME=push CMUX_STRINGS_BEST_EFFORT=1 bash scripts/ci/cmux-next-steps/generated-files-linux.sh base-pack \
        | sed 's/^name=/base_exports_name=/' >> "$GITHUB_OUTPUT" || true
    fi
    if [[ "$pr_pack" == true ]]; then
      CMUX_STRINGS_BEST_EFFORT=1 bash scripts/ci/cmux-next-steps/generated-files-linux.sh pr-pack \
        | sed 's/^name=/pr_exports_name=/' >> "$GITHUB_OUTPUT" || true
    fi
    # The packs tee name= into GITHUB_OUTPUT too; only the prefixed copies above name the uploads.
    sed -i.bak '/^name=/d' "$GITHUB_OUTPUT" && rm -f "$GITHUB_OUTPUT.bak"

    if [[ "$actions" == failure || "$settings" == failure ]]; then
      ACTIONS="$actions" bash scripts/ci/cmux-next-steps/generated-files-linux.sh regenerate || exit
    fi
    ACTIONS="$actions" CATALOG="$catalog" SETTINGS="$settings" bash scripts/ci/cmux-next-steps/generated-files-linux.sh verdict
    ;;

  *)
    echo "generated-files-fleet.sh: unknown mode '$mode'" >&2
    exit 2
    ;;
esac
