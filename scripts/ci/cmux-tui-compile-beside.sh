#!/usr/bin/env bash
# scripts/ci/cmux-tui-compile-beside.sh: cmux-tui-artifacts.yml's compile-check-fleet job, the fast compile verdict that
# runs beside the slow build legs, never before them.
#
#   cmux-tui-compile-beside.sh SHA PROFILE
#
# Runs the warm fleet check of the shipped musl packages. A source error
# prevents publication. Transport exit codes alone cannot establish one.
# Always exits 0: the verdict is the output. Leo, 2026-12-01: "why dont we run fast compile checks in PARALLEL to
# compiles?"
# Env: CMUX_CI_CLIENT (default ~/.local/bin/cmux-ci), GITHUB_OUTPUT, RUNNER_TEMP.
set -uo pipefail
sha="${1:?usage: cmux-tui-compile-beside.sh SHA PROFILE}"
profile="${2:?usage: cmux-tui-compile-beside.sh SHA PROFILE}"
client="${CMUX_CI_CLIENT:-$HOME/.local/bin/cmux-ci}"
log="${RUNNER_TEMP:-${TMPDIR:-/tmp}}/cmux-tui-compile-beside.$$.log"
started=$SECONDS
status=0
"$client" run --class light --os linux --script scripts/ci/feat-parity-check.sh --ref "$sha" \
  --arg tui-artifact-check --arg "$profile" --timeout 900 --queue-timeout 300 \
  --reason "warm TUI artifact check ${sha:0:12}" > "$log" 2>&1 || status=$?
tail -n 200 "$log"
took=$(( SECONDS - started ))
red=false
if [[ "$status" -eq 0 ]]; then
  echo "::notice title=cmux-tui artifact check passed::${sha:0:12} passed in ${took} s beside the build legs"
elif [[ "$status" -eq 1 ]] && source_error="$(grep -m 1 -E '^cmux-tui artifact source error \((x86_64|aarch64)-unknown-linux-musl\): error\[E[0-9]{4}\]' "$log")"; then
  red=true
  echo "::error title=cmux-tui does not compile::${sha:0:12}: $source_error (found in ${took} s)"
else
  echo "::notice title=no fast compile verdict::the warm artifact check of ${sha:0:12} gave no verdict (exit ${status}, ${took} s); the build legs go on"
fi
rm -f "$log"
[[ -z "${GITHUB_OUTPUT:-}" ]] || echo "red=$red" >> "$GITHUB_OUTPUT"
exit 0
