#!/usr/bin/env bash
# nightly.yml signer-dmg-image and verify-final-dmg-nightly (signer-final-dmg-checks.sh): Apple's checks of a cmux NEXT
# app the release runner pool signed, on a Mac with no secrets.
#
#   signer-apple-checks.sh <app>
#
# codesign --verify --deep --strict, a stapled ticket (stapler validate),
# Gatekeeper's verdict (spctl: Notarized Developer ID), syspolicy_check
# distribution. Results go to the step summary.
set -euo pipefail
app="${1%/}"
[[ -d "$app/Contents" ]] || { echo "no app at $app" >&2; exit 1; }
summary="${GITHUB_STEP_SUMMARY:-/dev/null}"
notarized() {
  local out
  out="$(spctl -a -vv -t exec "$1" 2>&1)" || { echo "$out" >&2; return 1; }
  echo "$out"
  grep -qx 'source=Notarized Developer ID' < <(printf '%s\n' "$out") || { echo "$1 is not a Notarized Developer ID app" >&2; return 1; }
}
work="$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/apple-checks.XXXXXX")"
trap 'rm -rf "$work"' EXIT

run_check() {
  local idx="$1" label="$2"
  shift 2
  (
    local rc=0
    echo "== $label"
    if ! "$@"; then
      rc=$?
    fi
    echo "$rc" > "$work/$idx.rc"
  ) > "$work/$idx.log" 2>&1 &
  pids+=("$!")
}

pids=()
run_check 0 "codesign --verify --deep --strict" /usr/bin/codesign --verify --deep --strict --verbose=2 "$app"
run_check 1 "stapler validate" xcrun stapler validate "$app"
run_check 2 "spctl" notarized "$app"
run_check 3 "syspolicy_check distribution" syspolicy_check distribution "$app"

for p in ${pids[@]+"${pids[@]}"}; do
  wait "$p" || true
done

failed=0
{
  for idx in 0 1 2 3; do
    [ -f "$work/$idx.log" ] && cat "$work/$idx.log"
    rc="$(cat "$work/$idx.rc" 2>/dev/null || echo 1)"
    if [[ "$rc" != 0 ]]; then
      failed=1
    fi
  done
} | tee "${RUNNER_TEMP:?}/apple-checks.txt"

if [[ "$failed" != 0 ]]; then
  exit 1
fi
{ echo "### Apple's checks: ${app##*/}"; echo '```'; cat "$RUNNER_TEMP/apple-checks.txt"; echo '```'; } >> "$summary"
