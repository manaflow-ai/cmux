#!/usr/bin/env bash
# publish-require-computer-use-helper.sh: the nightly-next final publication gate's Computer Use helper check.
#
# Computer Use (cmux-computer-use: every display look, click and type) runs only in the helper app the nightly
# bundles at Contents/Library/<app name> Helper.app (executable cmux-screen-sharing). The app has no in-process
# fallback for it. After cmux#85807 broke that crate's macOS build, seven NIGHTLY builds (4983966561801..
# 4987665376301, f5a96d9..f0fc2b5, 2026-12-16) shipped without the helper: the build only warned "the nightly
# uses the app's in-process Screen Sharing fallback", and every display look on them failed with
# computer_use_unavailable. The helper BUILD stays non-blocking (cmux#59422: a failed part does not stop the
# build, app-bundle-chief-and-mobile-host.sh); publishing an app without the helper is what this refuses.
#
# Reads CHANNEL_APP_PATH (the signed app nightly-next-one restored) when it is a directory; else verifies the
# signer's record ($CU_HELPER_FACTS, default publish-handoff/computer-use-helper.facts) against each
# nightly-out/*.dmg; else mounts each nightly-out/*.dmg read-only (hdiutil, a Mac publisher).
#
# `attest` (the macOS signer, one-job.sh source; RFD 0217 and cmux#82466: nightly-next-one-publish publishes on a
# Linux pool runner, which has no signed app and no hdiutil) runs the same check where the bundle exists and writes
# the record into the hand-off: computer-use-helper=present|refused, build=, build_sha=, then on present one line
# "dmg <sha256> <name>" per nightly-out/*.dmg, or on refused "reason <text>". It exits 0 once the record is written
# either way (the publisher refuses a refused record); a record it cannot write exits nonzero and leaves none, which
# the publisher also refuses. The gate passes only when every DMG it publishes hashes to a "dmg" line of a present
# record for this build: no record, a refused one, another build's, or other bytes refuse.
#   exit 0  every app carries the helper (prints what it checked)
#   exit 3  refuse (prints the reason): an app lacks the helper, or nothing here could be checked (no app and no
#           DMG, no hdiutil, a DMG that does not mount). The check fails closed: what it cannot read, it does
#           not publish. The gate refuses on any status but 0.
# The reason blames the helper build step only when this job recorded that the build failed (a cmux-screen-sharing
# row in $RUNNER_TEMP/nightly-stale-parts, or a nonzero screen-sharing-helper.status); otherwise it names what is
# known instead: the build exited 0 (so bundling dropped it), the app was recovered from another run, or no build
# ran in this job.
# Inputs: CHANNEL_APP_PATH, NIGHTLY_OUT (default nightly-out), GITHUB_REPOSITORY, GITHUB_RUN_ID (RECOVERED_RUN_ID
# for SOURCE=recovered), GH_TOKEN (read-only: finds the job and step that built the helper), RUNNER_TEMP.
set -euo pipefail

BUILD_STEP="Bundle the OptChat Chief and the iPhone host"
HELPER_EXE=cmux-screen-sharing
STATE="${RUNNER_TEMP:-}/nightly-helper-builds"
FACTS="${CU_HELPER_FACTS:-publish-handoff/computer-use-helper.facts}"

has_helper() {
  local helper
  for helper in "$1/Contents/Library/"*" Helper.app"; do
    [ -x "$helper/Contents/MacOS/$HELPER_EXE" ] && return 0
  done
  return 1
}

refuse() {
  echo "$1"
  exit 3
}

build_run() {
  if [ "${SOURCE:-}" = recovered ] && [ -n "${RECOVERED_RUN_ID:-}" ]; then echo "$RECOVERED_RUN_ID"; else echo "${GITHUB_RUN_ID:-}"; fi
}

# The job step(s) that ran the helper build in the build's run.
step_links() {
  local run links=""
  run="$(build_run)"
  if [ -n "$run" ] && [ -n "${GITHUB_REPOSITORY:-}" ] && command -v gh >/dev/null 2>&1; then
    links="$(gh api --paginate "repos/$GITHUB_REPOSITORY/actions/runs/$run/jobs?per_page=100" --jq \
      ".jobs[] as \$j | \$j.steps[]? | select(.name == \"$BUILD_STEP\" and .conclusion != \"skipped\" and .conclusion != null) | \"\(\$j.html_url)#step:\(.number):1\"" \
      2>/dev/null | tr '\n' ' ' || true)"
    links="${links% }"
  fi
  if [ -z "$links" ] && [ -n "$run" ] && [ -n "${GITHUB_REPOSITORY:-}" ]; then
    links="${GITHUB_SERVER_URL:-https://github.com}/$GITHUB_REPOSITORY/actions/runs/$run"
  fi
  echo "${links:-the build job log}"
}

# Why the helper is missing, from what this job recorded. Blames the build step only on evidence it failed.
cause() {
  local note="" status=""
  if [ -n "${RUNNER_TEMP:-}" ] && [ -f "$RUNNER_TEMP/nightly-stale-parts" ]; then
    note="$(awk -F'\t' '$1 == "cmux-screen-sharing" { print $2; exit }' "$RUNNER_TEMP/nightly-stale-parts")"
  fi
  if [ -n "${RUNNER_TEMP:-}" ] && [ -f "$STATE/screen-sharing-helper.status" ]; then
    status="$(tr -d '[:space:]' < "$STATE/screen-sharing-helper.status")"
  fi
  if [ -n "$note" ] || { [ -n "$status" ] && [ "$status" != 0 ]; }; then
    printf "the helper build failed in step '%s' (background build screen-sharing-helper, scripts/cmux-next/build-screen-sharing-helper.sh%s%s); its log: %s, file \$RUNNER_TEMP/nightly-helper-builds/screen-sharing-helper.log on that runner" \
      "$BUILD_STEP" "${status:+, exit status $status}" "${note:+; it said: $note}" "$(step_links)"
  elif [ "$status" = 0 ]; then
    printf "the helper build succeeded (screen-sharing-helper exited 0), so the helper was dropped after it built: scripts/cmux-next/bundle-screen-sharing-helper.sh in step '%s', or a later step that rebuilt or re-signed the app; see %s" \
      "$BUILD_STEP" "$(step_links)"
  elif [ "${SOURCE:-}" = recovered ]; then
    printf "the app was recovered from run %s, which this job has no helper build record for; see that run's step '%s': %s" \
      "${RECOVERED_RUN_ID:-<unknown>}" "$BUILD_STEP" "$(step_links)"
  else
    printf "no helper build ran in this job (no screen-sharing-helper status and no cmux-screen-sharing stale part in \$RUNNER_TEMP), so the app was assembled without starting it; see %s" \
      "$(step_links)"
  fi
}

refuse_missing() {
  refuse "the Computer Use helper is missing: $1 has no Contents/Library/<app> Helper.app/Contents/MacOS/$HELPER_EXE, and Computer Use has no in-process fallback, so every display look on this build fails with computer_use_unavailable; $(cause)"
}

sha256_of() {
  if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | awk '{ print $1 }'
  else shasum -a 256 "$1" | awk '{ print $1 }'
  fi
}

if [ "${1:-}" = attest ]; then
  # A record left by an earlier run never stands in for this check: drop it, and check the bundle itself.
  rm -f "$FACTS"
  status=0
  note="$(CU_HELPER_FACTS=/nonexistent/computer-use-helper.facts bash "${BASH_SOURCE[0]}")" || status=$?
  note="${note//[$'\r\n']/ }"
  out="${NIGHTLY_OUT:-nightly-out}"
  mkdir -p "$(dirname "$FACTS")"
  tmp="$FACTS.tmp.$$"
  {
    if [ "$status" = 0 ]; then echo "computer-use-helper=present"; else echo "computer-use-helper=refused"; fi
    echo "build=${NIGHTLY_BUILD:-}"
    echo "build_sha=${BUILD_SHA:-}"
    if [ "$status" = 0 ]; then
      shopt -s nullglob
      for dmg in "$out"/*.dmg; do echo "dmg $(sha256_of "$dmg") $(basename "$dmg")"; done
      shopt -u nullglob
    else
      echo "reason ${note:-the Computer Use helper check exited $status without a reason}"
    fi
  } > "$tmp"
  mv -f "$tmp" "$FACTS"
  echo "Computer Use helper record for the publisher ($FACTS): $(head -n1 "$FACTS"); $note"
  exit 0
fi

# The signer's record, checked against the bytes this job is about to publish.
verify_facts() {
  local state build build_sha dmgs=() dmg digest checked=0
  state="$(sed -n 's/^computer-use-helper=//p' "$FACTS" | head -n1)"
  build="$(sed -n 's/^build=//p' "$FACTS" | head -n1)"
  build_sha="$(sed -n 's/^build_sha=//p' "$FACTS" | head -n1)"
  case "$state" in
    present) ;;
    refused) refuse "the signer refused this build's Computer Use helper check: $(sed -n 's/^reason //p' "$FACTS" | head -n1)" ;;
    *) refuse "could not check for the Computer Use helper: the signer's record $FACTS says '${state:-<nothing>}', not present or refused; an app this gate cannot read is not published" ;;
  esac
  if [ -n "${NIGHTLY_BUILD:-}" ] && [ "$build" != "$NIGHTLY_BUILD" ]; then
    refuse "could not check for the Computer Use helper: the signer's record $FACTS is for build ${build:-<none>}, not $NIGHTLY_BUILD; an app this gate cannot read is not published"
  fi
  if [ -n "${BUILD_SHA:-}" ] && [ -n "$build_sha" ] && [ "$build_sha" != "$BUILD_SHA" ]; then
    refuse "could not check for the Computer Use helper: the signer's record $FACTS is for $build_sha, not $BUILD_SHA; an app this gate cannot read is not published"
  fi
  shopt -s nullglob
  dmgs=("$out"/*.dmg)
  shopt -u nullglob
  [ "${#dmgs[@]}" != 0 ] || refuse "could not check for the Computer Use helper: no DMG in $out to match against the signer's record; an app this gate cannot read is not published"
  for dmg in "${dmgs[@]}"; do
    digest="$(sha256_of "$dmg")"
    [[ "$digest" =~ ^[0-9a-f]{64}$ ]] || refuse "could not check for the Computer Use helper: $(basename "$dmg") could not be hashed; a DMG this gate cannot read is not published"
    grep -q "^dmg $digest " "$FACTS" || refuse "the Computer Use helper is unverified: $(basename "$dmg") (sha256 $digest) matches no DMG the signer checked in $FACTS, so this is not the app the signer found the helper in"
    checked=$((checked + 1))
  done
  echo "Computer Use helper: the signer checked the app in each of $checked DMG(s) (sha256 matched its record $FACTS)"
  exit 0
}

if [ -n "${CHANNEL_APP_PATH:-}" ] && [ -d "$CHANNEL_APP_PATH" ]; then
  has_helper "$CHANNEL_APP_PATH" || refuse_missing "$(basename "$CHANNEL_APP_PATH")"
  echo "Computer Use helper: $(basename "$CHANNEL_APP_PATH") carries it"
  exit 0
fi

out="${NIGHTLY_OUT:-nightly-out}"
[ ! -f "$FACTS" ] || verify_facts
shopt -s nullglob
dmgs=("$out"/*.dmg)
shopt -u nullglob
if [ "${#dmgs[@]}" = 0 ]; then
  refuse "could not check for the Computer Use helper: no signed app (CHANNEL_APP_PATH=${CHANNEL_APP_PATH:-<unset>}) and no DMG in $out to read; an app this gate cannot read is not published"
fi
# CU_HELPER_NO_HDIUTIL=1 (the tests, on a Mac) takes the non-Mac path: it can only refuse, never pass.
if [ "${CU_HELPER_NO_HDIUTIL:-}" = 1 ] || ! command -v hdiutil >/dev/null 2>&1; then
  refuse "could not check for the Computer Use helper: no signed app here, no record from the signer ($FACTS, written by one-job.sh source on the macOS signer) and no hdiutil to read the DMGs in $out (a non-Mac publisher); an app this gate cannot read is not published"
fi
missing=""
checked=0
for dmg in "${dmgs[@]}"; do
  mnt="$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/cu-helper.XXXXXX")"
  if ! err="$(hdiutil attach -nobrowse -readonly -noautoopen -mountpoint "$mnt" "$dmg" 2>&1 >/dev/null)"; then
    rmdir "$mnt" 2>/dev/null || true
    err="${err//[$'\r\n']/ }"
    refuse "could not check for the Computer Use helper: $(basename "$dmg") did not mount (hdiutil attach: ${err:-no message}); a DMG this gate cannot read is not published"
  fi
  app=""
  for candidate in "$mnt"/*.app; do [ -d "$candidate" ] && { app="$candidate"; break; }; done
  ok=1
  if [ -z "$app" ] || ! has_helper "$app"; then ok=0; fi
  hdiutil detach "$mnt" -force >/dev/null 2>&1 || true
  rmdir "$mnt" 2>/dev/null || true
  checked=$((checked + 1))
  [ "$ok" = 1 ] || missing="${missing:+$missing, }$(basename "$dmg")"
done
[ -z "$missing" ] || refuse_missing "the app in $missing"
echo "Computer Use helper: the app in each of $checked DMG(s) carries it"
