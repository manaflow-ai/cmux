#!/usr/bin/env bash
# Warmup run 46431623530 held its runner until the job's 240-minute timeout
# cancelled it; its live log had stopped two minutes in, so nothing on GitHub
# named the holder. The keepalive now ends a hold at a cap below the job
# timeout and writes the last holder to the step summary. Here an SSH peer
# never leaves, and the keepalive must still end on its own, cleanly.
# The clock is injected: `sleep` advances a fake clock and `date +%s` reads it,
# so the test never waits on wall-clock time. `sync` is stubbed: on a loaded
# runner a real one outlasted the 60 s bound (cmux run 48254382977, 206 s).
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/bin" "$work/state" "$work/home" "$work/checkout"

cat >"$work/bin/curl" <<'SH'
#!/usr/bin/env bash
exit 0
SH
cat >"$work/bin/ss" <<'SH'
#!/usr/bin/env bash
echo "ESTAB 0 0 10.0.0.1:2222 10.0.0.9:5555 users:((\"sshd\",pid=1,fd=3))"
SH
real_date="$(command -v date)"
printf '1000000\n' >"$work/clock"
cat >"$work/bin/sleep" <<SH
#!/usr/bin/env bash
n=\$(<"$work/clock"); echo \$(( n + \${1%%.*} )) >"$work/clock"
SH
cat >"$work/bin/date" <<SH
#!/usr/bin/env bash
if [[ "\$*" == "+%s" ]]; then cat "$work/clock"; else exec "$real_date" "\$@"; fi
SH
cat >"$work/bin/sync" <<'SH'
#!/usr/bin/env bash
exit 0
SH
chmod +x "$work/bin/curl" "$work/bin/ss" "$work/bin/sleep" "$work/bin/date" "$work/bin/sync"

# Detector: the release path never runs an unbounded sync.
if grep -nE '^[[:space:]]*sync([[:space:]]|$)' "$root/scripts/blacksmith-testbox-keepalive.sh"; then
  echo "FAIL: blacksmith-testbox-keepalive.sh runs sync with no timeout" >&2
  exit 1
fi

printf 'tbx_test01\n' >"$work/state/testbox_id"
printf '42\n' >"$work/state/installation_model_id"
printf 'token\n' >"$work/state/auth_token"
printf 'http://127.0.0.1:9\n' >"$work/state/api_url"
printf '10.0.0.1\n' >"$work/state/runner_host"
printf '2222\n' >"$work/state/runner_ssh_port"
printf '1\n' >"$work/state/adopted_run_id"
printf '%s\n' "$work/checkout" >"$work/state/working_directory"
printf '10\n' >"$work/state/idle_timeout"
: >"$work/summary.md"

start=$SECONDS
if ! out="$(PATH="$work/bin:$PATH" HOME="$work/home" RUNNER_TEMP="$work" \
  GITHUB_WORKSPACE="$work/checkout" GITHUB_STEP_SUMMARY="$work/summary.md" \
  TESTBOX_STATE_DIR="$work/state" TESTBOX_POLL_SECONDS=30 TESTBOX_MAX_HOLD_SECONDS=7200 \
  JOB_STATUS=success timeout 60 bash "$root/scripts/blacksmith-testbox-keepalive.sh" 2>&1)"; then
  echo "FAIL: the keepalive did not exit cleanly at its hold cap" >&2
  printf '%s\n' "$out" >&2
  exit 1
fi
(( SECONDS - start < 30 )) || { echo "FAIL: the hold cap did not end the hold" >&2; exit 1; }
grep -q 'keepalive: active by ssh: 10.0.0.9:5555' <<<"$out" \
  || { echo "FAIL: the holder was not logged" >&2; printf '%s\n' "$out" >&2; exit 1; }
grep -q 'the cap is 120 min; releasing the Testbox runner' <<<"$out" \
  || { echo "FAIL: the release did not name the cap" >&2; printf '%s\n' "$out" >&2; exit 1; }
grep -q 'Testbox tbx_test01 held .* last holder: ssh: 10.0.0.9:5555' "$work/summary.md" \
  || { echo "FAIL: the step summary did not name the holder" >&2; cat "$work/summary.md" >&2; exit 1; }
echo "PASS: the keepalive ends a long hold itself and names the holder in the step summary"
