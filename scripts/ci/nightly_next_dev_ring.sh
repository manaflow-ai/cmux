#!/usr/bin/env bash
# The release-ring switch NIGHTLY_NEXT_DEV_RING read live, for the nightly-next publish path.
#
# `vars.*` is fixed when a run starts and a re-run keeps that snapshot: on 2026-10-27 run
# 40454745365 (created 05:20Z with the ring on) published at 08:39Z on attempt 2, after the ring
# was turned off at 08:28Z, and tagged both feeds cmux-next-dev again, so the shipped cmux NIGHTLY
# app was offered nothing new. Every publish step that tags items reads the switch here instead.
#
# RING_TOKEN is a release App token (the App has Variables: read; GITHUB_TOKEN cannot read
# variables). Prints `on` only when the variable reads exactly `on`; unset (404) is off, as the
# vars expression treated it. A missing token or a refused or failed read is off, said loudly:
# off is every item on cmux-next, what every build followed before rings.
#
# usage: RING_TOKEN=... GITHUB_REPOSITORY=o/r nightly_next_dev_ring.sh [--github-output FILE]
set -uo pipefail
out=""
if [ "${1:-}" = --github-output ]; then out="${2:?--github-output needs a file}"; fi
emit() {
  echo "DEV ring: $2"
  [ -z "$out" ] || echo "mode=$1" >> "$out"
  [ -n "$out" ] || echo "$1"
}
if [ -n "${NIGHTLY_NEXT_SWITCH_READER:-}" ] && [ -x "$NIGHTLY_NEXT_SWITCH_READER" ]; then
  hook_err="$(mktemp)"
  hook_status=0
  hook_value="$("$NIGHTLY_NEXT_SWITCH_READER" read dev_ring 2>"$hook_err")" || hook_status=$?
  if [ "$hook_status" = 0 ]; then
    rm -f "$hook_err"
    hook_value="$(tr -d '[:space:]' < <(printf '%s\n' "$hook_value"))"
    if [ "$hook_value" = on ]; then
      emit on "switch reader dev_ring read live is 'on'"
    else
      emit off "switch reader dev_ring read live is '${hook_value}'; off"
    fi
    exit 0
  elif [ "$hook_status" != 3 ]; then
    hook_reason="$(head -c 300 "$hook_err" | tr '\r\n' '  ')"
    echo "::warning title=DEV ring::switch reader failed (${hook_reason:-unknown error}); falling back to repository variable"
  fi
  rm -f "$hook_err"
fi
if [ -z "${RING_TOKEN:-}" ]; then
  echo "::warning title=DEV ring::DEV ring: live read refused (no release App token), using off"
  emit off "no token; off"
  exit 0
fi
err="$(mktemp)"
trap 'rm -f "$err"' EXIT
# A transient network error is read again, bounded, as publish-final-gate.sh's var() does: a TLS
# handshake timeout there (run 46222275131, 2026-11-29) refused a good build, and here one would
# tag a build cmux-next while the ring is on. An answer GitHub gave on purpose (401/403/404) is not.
read -r -a backoff < <(printf '%s\n' "${DEV_RING_READ_BACKOFF_SECONDS:-5 15 30}")
ok=1
for delay in "${backoff[@]}" ""; do
  if value="$(GH_TOKEN="$RING_TOKEN" gh api "repos/${GITHUB_REPOSITORY:?}/actions/variables/NIGHTLY_NEXT_DEV_RING" --jq .value 2>"$err")"; then
    ok=0; break
  fi
  if [ -z "$delay" ] || grep -qE "HTTP (401|403|404)" "$err"; then break; fi
  echo "::warning title=DEV ring::reading NIGHTLY_NEXT_DEV_RING failed ($(head -c 300 "$err" | tr '\r\n' '  ')); again in ${delay}s"
  sleep "$delay"
done
if [ "$ok" = 0 ]; then
  value="$(tr -d '[:space:]' < <(printf '%s\n' "$value"))"
  if [ "$value" = on ]; then
    emit on "NIGHTLY_NEXT_DEV_RING read live is 'on'"
  else
    emit off "NIGHTLY_NEXT_DEV_RING read live is '${value}'; off"
  fi
elif grep -q "HTTP 404" "$err"; then
  emit off "NIGHTLY_NEXT_DEV_RING is unset; off"
else
  reason="$(head -c 300 "$err" | tr '\r\n' '  ')"
  echo "::warning title=DEV ring::DEV ring: live read refused (${reason:-gh api failed}), using off"
  emit off "refused; off"
fi
exit 0
