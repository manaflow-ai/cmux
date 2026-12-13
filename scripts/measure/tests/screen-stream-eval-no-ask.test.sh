#!/usr/bin/env bash
# screen-stream-eval.sh never asks macOS for a grant on a screen nobody watches. `launcher --request` calls
# CGRequestScreenCaptureAccess and AXIsProcessTrustedWithOptions(prompt: true): on a Mac whose launcher holds no grant
# (one where seed-grants=1 could not write it) every run asked again, and "CmuxScreenEvalLauncher would like to
# control this Mac" / "... record this computer's screen" stayed up for days (2026-12-01..02). Unattended
# (unattended_capture.py's rule: a fleet step or CI job), the harness reads the grants with `launcher --status`, which
# asks nothing, and a missing grant is UNVERIFIED with the reason; a run a person watches still asks.
set -euo pipefail
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
harness="$root/scripts/measure/screen-stream-eval.sh"
fail=0

# The mode function, run as the harness defines it, under each environment.
fn=$(sed -n '/^launcher_grants_mode() {$/,/^}$/p' "$harness")
[[ -n "$fn" ]] || { echo "FAIL: screen-stream-eval.sh defines no launcher_grants_mode"; exit 1; }
mode() { env -i PATH="$PATH" "$@" bash -c "root='$root'; $fn"$'\n'"launcher_grants_mode"; }
for unattended in GITHUB_ACTIONS=true CI=1 CMUX_CI_JOB_ID=abc; do
  got=$(mode "$unattended")
  [[ "$got" == --status ]] || { echo "FAIL: $unattended reads the grants with $got, not --status"; fail=1; }
done
got=$(mode)
[[ "$got" == --request ]] || { echo "FAIL: a run a person watches asks with $got, not --request"; fail=1; }
got=$(mode GITHUB_ACTIONS=true CMUX_CAPTURE_ATTENDED=1)
[[ "$got" == --request ]] || { echo "FAIL: CMUX_CAPTURE_ATTENDED=1 asks with $got, not --request"; fail=1; }
# A gate that cannot be read never asks: only its own "a person watches" answer does.
for env in "" CI=1; do
  got=$(env -i PATH="$PATH" $env bash -c "root=/nonexistent; $fn"$'\n'"launcher_grants_mode" 2>/dev/null)
  [[ "$got" == --status ]] || { echo "FAIL: with no readable gate (${env:-no CI env}) it asks with $got, not --status"; fail=1; }
done

# The launcher is opened with that mode, and --request appears nowhere else in the harness.
grep -q -- '--args "\$launcher_mode"' "$harness" ||
  { echo "FAIL: the launcher's grant read is not opened with \$launcher_mode"; fail=1; }
# (The blocked message names the command a person runs at the console; that line asks nothing.)
asks=$(grep -n -- '--request' "$harness" | grep -v '^[0-9]*:#' | grep -v 'echo --request' |
  grep -v 'finish "UNVERIFIED: ' || true)
[[ -z "$asks" ]] || { echo "FAIL: screen-stream-eval.sh asks with --request outside launcher_grants_mode: $asks"; fail=1; }
grep -q 'UNVERIFIED: .*not asked.*at the console, run open -n -a .* --args --request' "$harness" ||
  { echo "FAIL: an unattended run with no grant does not say UNVERIFIED, that it did not ask, and what to run at the console"; fail=1; }

[[ "$fail" == 0 ]] && echo "PASS: screen-stream-eval asks for no grant unattended"
exit "$fail"
