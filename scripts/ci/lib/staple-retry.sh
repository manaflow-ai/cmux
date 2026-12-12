# shellcheck shell=bash
# staple_with_retry <xcrun> <path>: `stapler staple` with a bounded retry.
#
# Apple can report a submission Accepted before its ticket is readable: stapler then
# fails ("The staple and validate action failed! Error 73." or 65, "Record not found")
# although the ticket exists a minute later. Nightly run 47269332043
# (sign-live-code-variant, 2026-12-04) lost a build that way right after notarytool
# printed "accepted ticket covers arm64 CDHash ...". This tries
# CMUX_STAPLE_ATTEMPTS times (default 6), CMUX_STAPLE_RETRY_SECONDS apart (default 20),
# so about 100 s at most, and returns stapler's last exit status when every try fails.
# A rejected submission never reaches this (the callers check Apple's status first).
# bash 3.2 safe (macOS /bin/bash).
staple_with_retry() {
  local xcrun="$1" target="$2"
  local attempts="${CMUX_STAPLE_ATTEMPTS:-6}" delay="${CMUX_STAPLE_RETRY_SECONDS:-20}"
  local n=1 status=0
  case "$attempts" in ''|*[!0-9]*|0) attempts=6 ;; esac
  case "$delay" in ''|*[!0-9]*) delay=20 ;; esac
  while :; do
    status=0
    "$xcrun" stapler staple "$target" || status=$?
    if [ "$status" -eq 0 ]; then
      [ "$n" -eq 1 ] || echo "stapled ${target##*/} on attempt $n"
      return 0
    fi
    if [ "$n" -ge "$attempts" ]; then
      echo "stapler staple failed $n times for ${target##*/} (last exit $status)" >&2
      return "$status"
    fi
    echo "stapler staple exit $status for ${target##*/} (attempt $n of $attempts); the ticket may not be readable yet, retrying in ${delay}s" >&2
    sleep "$delay"
    n=$((n + 1))
  done
}
