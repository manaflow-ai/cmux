#!/usr/bin/env bash
# nightly.yml publish-nightly: "Final publication gate".
# Moved out of the workflow verbatim to keep nightly.yml under GitHub's
# workflow file size limit; the step's env: still sets every input.
set -euo pipefail
refuse() {
  # Not silent: the error annotation shows on the run, and
  # report-nightly-failure opens or updates the failure issue.
  echo "::error title=Publication refused::$SOURCE build $NIGHTLY_BUILD ($BUILD_SHA): $1; nothing published"
  echo "- refused: $1" >> "$GITHUB_STEP_SUMMARY"
  { echo "refused=true"; echo "refusal_reason=${1//[$'\r\n']/ }"; } >> "$GITHUB_OUTPUT"
  exit 0
}
# A deliberate stop (an operator made linux or none the writer while this
# run built): publish nothing, and open no
# failure issue, since the next Mac publication may never come.
stand_down() {
  echo "::notice title=Publication stood down::$SOURCE build $NIGHTLY_BUILD ($BUILD_SHA): $1; nothing published"
  echo "- stood down: $1" >> "$GITHUB_STEP_SUMMARY"
  echo "refused=true" >> "$GITHUB_OUTPUT"
  exit 0
}
# var NAME: the live value without whitespace (status 0), nothing when the
# variable does not exist (404, status 3), or the error (status 1). The status,
# not the value, says unset, so no value can pass for a missing variable.
var() {
  local out delay
  local -a backoff
  read -r -a backoff < <(printf '%s\n' "${WRITER_READ_BACKOFF_SECONDS:-5 15 30}")
  for delay in "${backoff[@]}" ""; do
    if out="$(GH_TOKEN="$WRITER_TOKEN" gh api "repos/$GITHUB_REPOSITORY/actions/variables/$1" --jq .value 2>"$RUNNER_TEMP/var.err")"; then
      tr -d '[:space:]' < <(printf '%s\n' "$out"); return 0
    fi
    if grep -q "HTTP 404" "$RUNNER_TEMP/var.err"; then return 3; fi
    # A transient network error (a TLS handshake timeout on run 46222275131, 2026-11-29, refused a good build and
    # left nightly-next stuck) is read again, bounded; an answer GitHub gave on purpose (401/403) is not.
    if [ -z "$delay" ] || grep -qE "HTTP (401|403)" "$RUNNER_TEMP/var.err"; then break; fi
    echo "::warning::reading $1 failed ($(tr '\n' ' ' < "$RUNNER_TEMP/var.err")); again in ${delay}s" >&2
    sleep "$delay"
  done
  tr '\n' ' ' < "$RUNNER_TEMP/var.err"; return 1
}
if [ "$TRACK" = nightly-next ]; then
  status=3
  writer=""
  hook_err=""
  if [ -n "${NIGHTLY_NEXT_SWITCH_READER:-}" ] && [ -x "$NIGHTLY_NEXT_SWITCH_READER" ]; then
    hook_err_file="$(mktemp)"
    status=0
    writer="$("$NIGHTLY_NEXT_SWITCH_READER" read writer 2>"$hook_err_file")" || status=$?
    if [ "$status" = 0 ]; then
      writer="$(tr -d '[:space:]' < <(printf '%s\n' "$writer"))"
      echo "NIGHTLY_NEXT_WRITER read live from switch reader: ${writer:-<empty>}"
    elif [ "$status" != 3 ]; then
      hook_err="$(tr '\n' ' ' < "$hook_err_file")"
      echo "::warning::switch reader writer check failed (${hook_err:-unknown error}); falling back to repository variable"
    fi
    rm -f "$hook_err_file"
  fi
  if [ "$status" != 0 ]; then
    if [ -z "${WRITER_TOKEN:-}" ]; then
      if [ -n "$hook_err" ]; then
        refuse "NIGHTLY_NEXT_WRITER read live is unreadable (switch reader: $hook_err; no release App token)"
      fi
      refuse "the release App token could not be minted, so NIGHTLY_NEXT_WRITER is unreadable"
    fi
    # A missing variable means the Mac (the default since the transition-week
    # NIGHTLY_NEXT_HOLD was retired); a present but empty value still refuses.
    status=0
    writer="$(var NIGHTLY_NEXT_WRITER)" || status=$?
    case "$status" in
      0) ;;
      3) writer=mac; echo "NIGHTLY_NEXT_WRITER is unset, which means mac" ;;
      *) refuse "NIGHTLY_NEXT_WRITER read live is unreadable: $writer" ;;
    esac
  fi
  case "$writer" in
    mac) ;;
    linux|none) stand_down "NIGHTLY_NEXT_WRITER read live is '$writer', not mac" ;;
    *) refuse "NIGHTLY_NEXT_WRITER read live is '${writer:-<empty>}', not mac" ;;
  esac
  echo "NIGHTLY_NEXT_WRITER read live: mac; this pipeline publishes nightly-next"
  # No nightly without the Computer Use helper app: Computer Use has no in-process fallback, and seven builds
  # (4983966561801..4987665376301, f5a96d9..f0fc2b5, 2026-12-16) shipped without it after cmux#85807, so every
  # display look on them failed with computer_use_unavailable. The helper build itself stays a stale part (cmux#59422);
  # the refusal names its build step and log (publish-require-computer-use-helper.sh), and report-nightly-failure files it.
  status=0
  # The check ships beside this script in the same overlay, so it is read there first; $PUBLISH_TOOLING is the
  # fallback for a run with no script path (a test that inlines this body). A check found nowhere refuses naming both
  # paths, not an unexplained exit 127.
  cu_check="$(dirname "${BASH_SOURCE[0]:-.}")/publish-require-computer-use-helper.sh"
  [ -f "$cu_check" ] || cu_check="${PUBLISH_TOOLING:-}/ci/nightly-steps/publish-require-computer-use-helper.sh"
  if [ -f "$cu_check" ]; then
    cu_note="$(bash "$cu_check")" || status=$?
  else
    status=127
    cu_note="could not check for the Computer Use helper: publish-require-computer-use-helper.sh is neither beside publish-final-gate.sh nor at $cu_check"
  fi
  # Fails closed: any status but 0 (a missing helper, a DMG that does not mount, nothing to read, the check itself
  # crashing) refuses; publishing an app nobody checked is how seven builds shipped without the helper.
  case "$status" in
    0) echo "$cu_note" ;;
    *) refuse "${cu_note:-the Computer Use helper check exited $status without a reason}" ;;
  esac
  # No nightly from a tree whose webview checks are red (check-nightly-webviews, beside the build): #32056's
  # TS2448 broke every agent pane and was published on 2026-11-02. A refusal publishes nothing; a later green tip does.
  # publish-nightly no longer needs check-nightly-webviews, so it reads the job in this run (source run). Under
  # NIGHTLY_COMPONENT_GATES=block it waits for the job; otherwise it reads it once, only to note a red as a stale part.
  # The one-Mac publisher passes its own WEBVIEW_CHECK.
  status=0
  web_source="$SOURCE" web_run="${RECOVERED_RUN_ID:-}" web_wait=0
  if [ -z "${WEBVIEW_CHECK:-}" ] && [ "$SOURCE" = own ]; then web_source=run web_run="${WEBVIEW_RUN_ID:-}"; fi
  if [ "${NIGHTLY_COMPONENT_GATES:-}" = block ]; then web_wait="${WEBVIEW_WAIT_SECONDS:-1800}"; fi
  verdict="$(python3 "$PUBLISH_TOOLING/ci/nightly_publish_guard.py" webview-verdict --source "$web_source" \
    --result "${WEBVIEW_CHECK:-}" --checked-sha "${WEBVIEW_CHECK_SHA:-}" --build-sha "$BUILD_SHA" \
    --run-id "$web_run" --wait-seconds "$web_wait" --repo "$GITHUB_REPOSITORY")" || status=$?
  # Leo, 2026-11-25: "are we able to decouple". A red webview check no longer holds the publish: the build
  # ships with a "Nightly stale part" warning NOW shows. NIGHTLY_COMPONENT_GATES=block restores the hold.
  if [ "$status" != 0 ] && [ "${NIGHTLY_COMPONENT_GATES:-}" != block ]; then
    note="${verdict:-the webview check verdict is unreadable}"
    note="${note//[$'\r\n']/ }"
    case "$note" in
      *"still running"*) echo "webview-checks: $note; the publish does not wait for it" ;;
      *)
        echo "::warning title=Nightly stale part::webview-checks: $note; published anyway (NIGHTLY_COMPONENT_GATES is not block)"
        echo "- stale part, webview-checks: $note" >> "$GITHUB_STEP_SUMMARY"
        ;;
    esac
    status=0
  fi
  [ "$status" = 0 ] || refuse "${verdict:-the webview check verdict is unreadable}"
  echo "$verdict"
  # The App Store shelf (check-nightly-app-store-shelf) no longer holds a publish (Leo, 2026-11-25: "some of these checks
  # are they too frivolous to block nightly on?"): it runs beside the build and report-nightly-shelf-red files its red.
  # A listed bad commit without its fix (.github/nightly-known-bad.json, read live): held, not a failure.
  python3 "$PUBLISH_TOOLING/ci/nightly_publish_guard.py" known-bad --repo "$GITHUB_REPOSITORY" --sha "$BUILD_SHA" \
    --github-output "$RUNNER_TEMP/known-bad.out" || true
  if grep -qx "skip=true" "$RUNNER_TEMP/known-bad.out" 2>/dev/null; then
    stand_down "$(sed -n 's/^reason=//p' "$RUNNER_TEMP/known-bad.out")"
  fi
fi
if [ "$SOURCE" = recovered ]; then
  status=0
  verdict="$(bash "$PUBLISH_TOOLING/ci/nightly-next-recovery-lineage.sh" "$GITHUB_REPOSITORY" "$CHANNEL_RELEASE_TAG" "$BUILD_SHA" </dev/null)" || status=$?
  if [ "$status" = 3 ]; then
    echo "::error title=Publication refused::recovered build $NIGHTLY_BUILD ($BUILD_SHA): $verdict"
    { echo "refused=true"; echo "refusal_reason=recovered build ${verdict//[$'\r\n']/ }"; } >> "$GITHUB_OUTPUT"
    exit 0
  elif [ "$status" != 0 ]; then
    # The check could not run: publish nothing, and say so in red.
    echo "::error title=Recovered build not checked::recovered build $NIGHTLY_BUILD ($BUILD_SHA): $verdict; nothing published"
    exit 1
  fi
  echo "$verdict"
fi
