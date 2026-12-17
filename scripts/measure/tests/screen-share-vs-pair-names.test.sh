#!/usr/bin/env bash
# screen-share-vs-pair.sh and its launcher take a fleet worker name as cmux-ci lists it, a .local suffix and
# capitals included, and refuse anything else with exit 2 before a half is queued or a tool runs.
set -euo pipefail

dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

says() {
  local want="$1" err status
  shift
  set +e
  err="$(env -u CMUX_CI_STEP_KEY bash "$@" 2>&1 >/dev/null)"
  status=$?
  set -e
  [[ "$status" == 2 ]] || { echo "$*: exit $status, want 2 ($err)" >&2; exit 1; }
  [[ "$err" == *"$want"* ]] || { echo "$*: said '$err', want '$want'" >&2; exit 1; }
}

pair="$dir/screen-share-vs-pair.sh"
# A good name passes the name check and stops at the next one (a bad partner-ip=).
for name in cmux17 cmux14.local cmuxs-Mac-mini.local; do
  says "partner-ip= is 1 to 4 comma-separated IPv4 addresses" "$pair" mode=probe "partner=$name" partner-ip=nope
done
# partner=self (host and viewer on this Mac) passes too.
says "partner-ip= is 1 to 4 comma-separated IPv4 addresses" "$pair" mode=probe partner=self partner-ip=nope
for name in "" .local "bad_name" "a b" "x;y"; do
  says "partner= is a fleet Mac name" "$pair" mode=probe "partner=$name"
done

launch="$dir/screen-share-vs-pair-launch.sh"
# Good names pass and stop at argument parsing, before cmux-ci is called.
says "unknown argument: bogus" "$launch" cmux14.local cmuxs-Mac-mini.local bogus
for bad in "bad_name cmux17" "cmux17 .local" "cmux17 cmux17"; do
  # shellcheck disable=SC2086
  says "two different fleet Mac names" "$launch" $bad
done
echo "ok: screen-share-vs-pair takes .local worker names and refuses bad ones before queueing"
