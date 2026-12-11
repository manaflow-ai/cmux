#!/usr/bin/env bash
# notary_wait_recover <output file> <timeout>: after `notarytool submit --wait`
# exited nonzero, finish the wait on the submission it already made.
#
# notarytool uploads, then polls Apple; a transport error while polling (run
# 41801811362: "A TLS error caused the secure connection to fail", NSURLErrorDomain
# -1200) ends it nonzero with no JSON, so the build failed although Apple had the
# submission. The error still names it (.../notary/v2/submissions/<id>), so this
# waits on that id with `notarytool wait`, up to NOTARY_RECOVER_ATTEMPTS times,
# and appends each wait's JSON to the output file, where extract_notary_value
# reads the newest id and status. It returns the last wait's exit, or 1 when the
# output names no submission or already holds one (a real failure or timeout,
# which the caller handles as before). Needs XCRUN_TOOL and NOTARY_AUTH_ARGS.
notary_wait_recover() {
  local output="$1" timeout="$2" id attempt rc=1
  if grep -Eq '"id"[[:space:]]*:' "$output"; then
    return 1
  fi
  id="$(grep -Eo 'notary/v2/submissions/[A-Za-z0-9-]+' "$output" | tail -n 1 | sed 's|.*/||')"
  if [ -z "$id" ]; then
    return 1
  fi
  for attempt in $(seq 1 "${NOTARY_RECOVER_ATTEMPTS:-3}"); do
    echo "notarytool lost its connection to Apple after submitting $id; waiting on that submission (try $attempt)" >&2
    set +e
    "$XCRUN_TOOL" notarytool wait "$id" ${NOTARY_AUTH_ARGS[@]+"${NOTARY_AUTH_ARGS[@]}"} \
      --output-format json --timeout "$timeout" >>"$output" 2>&1
    rc=$?
    set -e
    if [ "$rc" -eq 0 ] || grep -Eiq 'timeout|timed out' "$output"; then
      break
    fi
    sleep "${NOTARY_RECOVER_SLEEP_SECONDS:-20}"
  done
  return "$rc"
}

# notary_submit_retry <output file> <submit command...>: after a submit exited
# nonzero, run it again when it never reached Apple.
#
# Run 42289209031 failed the NEXT nightly 11 s into its DMG submit on
# "Error: HTTPClientError.connectTimeout": notarytool never connected, so Apple had
# no submission and nothing was left to wait on. When the output names no
# submission (no "id" and no .../submissions/<id>) and shows a connect-phase
# failure, this runs the same command up to NOTARY_SUBMIT_RETRIES more times. Each
# run replaces the output file, so the caller and the next check read only the
# newest attempt (an earlier attempt's connectTimeout would read as a wait
# timeout); earlier attempts go to stderr, the job log. It returns the last run's exit,
# or 1 when there was nothing to retry (a named submission, Apple's answer or a
# refused upload, which the caller handles as before).
notary_submit_retry() {
  local output="$1" attempt rc=1
  shift
  for attempt in $(seq 1 "${NOTARY_SUBMIT_RETRIES:-2}"); do
    if grep -Eq '"id"[[:space:]]*:|notary/v2/submissions/[A-Za-z0-9-]+' "$output" \
      || ! grep -Eiq 'connectTimeout|cannotConnectToHost|Could not connect|network connection was lost|NSURLErrorDomain Code=-10(01|03|04|05|09)([^0-9]|$)' "$output"; then
      return "$rc"
    fi
    sleep "${NOTARY_SUBMIT_RETRY_SLEEP_SECONDS:-30}"
    {
      echo "notarytool did not reach Apple; submitting again (try $attempt). The attempt before it said:"
      cat "$output"
    } >&2
    set +e
    "$@" >"$output" 2>&1
    rc=$?
    set -e
    if [ "$rc" -eq 0 ]; then
      return 0
    fi
  done
  return "$rc"
}

# notary_log_retry <submission id> <output file>: `notarytool log` with a bounded
# retry. The log is a JSON file notarytool downloads from Apple's S3 after the
# submission is Accepted; nightly-next run 47269332043 (2026-12-04) lost its live
# code variant to one such download timing out ("NSURLErrorDomain Code=-1001 The
# request timed out", notary-artifacts-prod.s3.amazonaws.com) after Apple had
# accepted the DMG. Each try writes to a temporary file that replaces the output
# only on success, so a partial download never reaches the caller. It tries up to
# NOTARY_LOG_ATTEMPTS times (default 4), NOTARY_LOG_RETRY_SLEEP_SECONDS apart
# (default 20), and returns the last try's exit. Needs XCRUN_TOOL and NOTARY_AUTH_ARGS.
notary_log_retry() {
  local id="$1" output="$2" attempt rc=1 partial="$2.partial"
  for attempt in $(seq 1 "${NOTARY_LOG_ATTEMPTS:-4}"); do
    set +e
    "$XCRUN_TOOL" notarytool log "$id" ${NOTARY_AUTH_ARGS[@]+"${NOTARY_AUTH_ARGS[@]}"} >"$partial"
    rc=$?
    set -e
    if [ "$rc" -eq 0 ] && [ -s "$partial" ]; then
      mv -f "$partial" "$output"
      return 0
    fi
    [ "$rc" -ne 0 ] || rc=1
    echo "notarytool log for $id failed (try $attempt, exit $rc)" >&2
    if [ "$attempt" -lt "${NOTARY_LOG_ATTEMPTS:-4}" ]; then
      sleep "${NOTARY_LOG_RETRY_SLEEP_SECONDS:-20}"
    fi
  done
  rm -f "$partial"
  return "$rc"
}
