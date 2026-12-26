#!/usr/bin/env bash
# The base autofix window (base-autofix-window.sh): at most one run repairs per window; every other push run is
# held, and anything the gate can't judge runs as before. gh is a stub that serves a fixed runs list.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
script="$here/../base-autofix-window.sh"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

mkdir -p "$tmp/bin"
cat > "$tmp/bin/gh" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$GH_STUB_LOG"
[[ -n "${GH_STUB_FAIL:-}" ]] && { echo "HTTP 403: API rate limit exceeded" >&2; exit 1; }
for t in ${GH_STUB_FAIL_TOKENS:-}; do [[ "$t" == "${GH_TOKEN:-}" ]] && { echo "HTTP 403: rate limit" >&2; exit 1; }; done
# A run's jobs: $GH_STUB_JOBS/ID.json through the caller's own --jq; without that file, a main push that finished.
if [[ "$2" =~ /actions/runs/([0-9]+)/jobs ]]; then
  [[ -n "${GH_STUB_FAIL_JOBS:-}" ]] && { echo "HTTP 502" >&2; exit 1; }
  jobs="$GH_STUB_JOBS/${BASH_REMATCH[1]}.json"
  [[ -f "$jobs" ]] || { echo success; exit 0; }
  [[ "$3" == --jq ]] || { echo "no --jq" >&2; exit 1; }
  exec jq -r "$4" "$jobs"
fi
# The caller's --jq turns the runs into id, status, conclusion, title rows; the stub serves them as such.
cat "$GH_STUB_ROWS"
EOF
chmod +x "$tmp/bin/gh"
export PATH="$tmp/bin:$PATH" GH_STUB_LOG="$tmp/gh.log" GH_STUB_ROWS="$tmp/rows" GH_STUB_JOBS="$tmp/jobs"
mkdir -p "$GH_STUB_JOBS"
export GITHUB_REPOSITORY=o/r GITHUB_EVENT_NAME=push GITHUB_RUN_ATTEMPT=1 BASE_AUTOFIX_WINDOW_NOW=1800000000
unset NEXT_BASE_AUTOFIX_WINDOW_MINUTES NEXT_BASE_AUTOFIX_STUCK_MAX_MINUTES BASE_AUTOFIX_CARGO_CHANGED GH_STUB_FAIL GH_STUB_FAIL_TOKENS GH_STUB_FAIL_JOBS BASE_AUTOFIX_POOL_TOKENS
export GH_TOKEN=job

rows() { printf '%s\n' "$@" | tr '|' '\037' > "$tmp/rows"; }
decide() { : > "$tmp/gh.log"; bash "$script" 500 feat-cmux-next; }
expect() { # expect RUN WHY_SUBSTRING
  local out; out="$(decide)"
  grep -qx "run=$1" < <(printf '%s\n' "$out") || fail "want run=$1 ($2): $out"
  grep -q "^why=.*$2" < <(printf '%s\n' "$out") || fail "want why naming '$2': $out"
}

# 1. No run in the window: this one repairs; the read asks for push runs on the branch since now - 120 min.
rows
expect true "no run repaired within the last 120 min"
grep -q 'actions/workflows/cmux-next-base-autofix.yml/runs?branch=feat-cmux-next&event=push&created=%3E%3D2027-01-15T06:00:00Z' "$tmp/gh.log" \
  || fail "the read names the wrong window: $(cat "$tmp/gh.log")"

# 2. An older run that repaired (green or red: a repair commit was pushed after it) holds this one; so does one
#    still in flight.
rows "510|completed|success|chore(next): base autofix at 0123456789ab" "499|completed|success|fix: a thing"
expect false "run 499 ended success"
rows "510|completed|success|chore(next): base autofix at 0123456789ab" "480|completed|failure|fix: a thing"
expect false "run 480 ended failure"
rows "499|in_progress||fix: b"
expect false "run 499 is in flight"
rows "499|queued||fix: b"
expect false "run 499 is in flight"

# 3. Held (cancelled) and skipped runs, the bot's own repair pushes and newer runs never hold it.
rows "499|completed|cancelled|fix: a" "498|completed|skipped|fix: b" \
  "497|completed|success|chore(next): base autofix at 0123456789ab" \
  "496|in_progress||chore(next): pin GhosttyKit for ghostty 0123456789ab" \
  "501|in_progress||fix: newer" "502|completed|success|fix: newer"
expect true "no run repaired"

# 3b. A held run whose cancel was refused ends success (or failure) in seconds: it repaired nothing, so it never holds
#     this one (2026-11-27: each such run held the next and nothing repaired for 7 h). A long run still holds.
rows "499|completed|success|fix: a|95" "498|completed|failure|fix: b|11"
expect true "no run repaired"
rows "510|completed|success|chore(next): base autofix at 0123456789ab" "499|completed|success|fix: a|95" "498|completed|success|fix: b|2300"
expect false "run 498 ended success"
rows "510|completed|success|chore(next): base autofix at 0123456789ab" "499|completed|failure|fix: a|2355"
expect false "run 499 ended failure"

# 3c. A run, green or red, with no repair commit pushed after it pushed nothing, so it never holds this one
#     (2026-11-28: run 46113326457 failed having pushed nothing; 2026-12-04: run 47336402173 ended success having
#     pushed nothing; each time the window held every push run for 2 h). A repair commit pushed before it does not
#     count for it.
rows "499|completed|failure|fix: a|2355"
expect true "no run repaired"
rows "499|completed|failure|fix: a|2355" "470|completed|success|chore(next): base autofix at 0123456789ab"
expect true "no run repaired"
rows "499|completed|success|fix: a|2355"
expect true "no run repaired"
rows "499|completed|success|fix: a|2355" "470|completed|success|chore(next): base autofix at 0123456789ab"
expect true "no run repaired"
rows "510|completed|success|chore(next): base autofix at 0123456789ab" "499|completed|success|fix: a|2355"
expect false "run 499 ended success"
rows "510|completed|success|chore(next): base autofix at 0123456789ab" "499|completed|success|fix: a|95"
NEXT_BASE_AUTOFIX_HELD_MAX_SECONDS=60 expect false "run 499 ended success"
NEXT_BASE_AUTOFIX_HELD_MAX_SECONDS=junk expect true "no run repaired"
rows "499|in_progress||fix: a|"
expect false "run 499 is in flight"

# 3d. A run in flight past NEXT_BASE_AUTOFIX_STUCK_MAX_MINUTES (default 90) is stuck: it never holds this one.
rows "499|in_progress||fix: a||$((1800000000 - 91 * 60))"
expect true "no run repaired"
rows "499|queued||fix: a||$((1800000000 - 89 * 60))"
expect false "run 499 is in flight"
NEXT_BASE_AUTOFIX_STUCK_MAX_MINUTES=120 expect false "run 499 is in flight"
NEXT_BASE_AUTOFIX_STUCK_MAX_MINUTES=60 expect true "no run repaired"
NEXT_BASE_AUTOFIX_STUCK_MAX_MINUTES=junk expect false "run 499 is in flight"

# 3e. A run's three endings, each with a repair commit pushed after it started: only a main push that finished holds.
#     (2026-12-26: run 51885991602 landed the CI target graph after 8 min, and its main push nothing.)
jobs() { # jobs RUN GRAPH_PUSH MAIN_PUSH MAIN_PUSH_FINISHED: the conclusions of those steps, as the jobs API names them
  jq -n --arg g "$2" --arg p "$3" --arg f "$4" '{jobs: [
    {name: "batch window", steps: [{name: "Repair now, or hold for the window", conclusion: "success"}]},
    {name: "objc-probe"},
    {name: "CI target graph", steps: [{name: "Push the graph", conclusion: $g}]},
    {name: "autofix feat-cmux-next", steps: [{name: "Push the repairs", conclusion: $p}, {name: "The main push finished", conclusion: $f}]}
  ]}' > "$GH_STUB_JOBS/$1.json"
}
after="510|completed|success|chore(next): base autofix at 0123456789ab"
for ended in success failure; do
  rows "$after" "499|completed|$ended|fix: a|2355"
  # Everything landed (a red run too: one repair failed, the others landed).
  jobs 499 success success success
  expect false "run 499 ended $ended"
  # Only the CI target graph landed: the main push had nothing to push.
  jobs 499 success skipped skipped
  expect true "no run repaired"
  # It gave up: files left to the next run, or the push refused.
  jobs 499 success success skipped
  expect true "no run repaired"
  jobs 499 success failure skipped
  expect true "no run repaired"
done
# An older run whose main push finished still holds behind one that landed only the graph.
rows "$after" "499|completed|success|fix: a|2355" "470|completed|success|fix: b|2355"
jobs 499 success skipped skipped
jobs 470 success success success
expect false "run 470 ended success"
# A run from before the step, and jobs that can't be read, hold nothing.
rows "$after" "499|completed|success|fix: a|2355"
printf '{"jobs":[{"name":"autofix feat-cmux-next","steps":[{"name":"Push the repairs","conclusion":"success"}]}]}\n' > "$GH_STUB_JOBS/499.json"
expect true "no run repaired"
rm -f "$GH_STUB_JOBS"/*.json
GH_STUB_FAIL_JOBS=1 expect true "no run repaired"

# 4. Fail open: an unreadable list, a window of 0 or garbage, a dispatch and a re-run all run.
rows "510|completed|success|chore(next): base autofix at 0123456789ab" "499|completed|success|fix: a"
GH_STUB_FAIL=1 expect true "runs unreadable"
GH_STUB_FAIL=1 GH_TOKEN="" expect true "no token"

# 4b. A refused job token falls through to the CI pool tokens, in order; the first that reads decides.
rows "510|completed|success|chore(next): base autofix at 0123456789ab" "499|completed|success|fix: a"
GH_TOKEN=job BASE_AUTOFIX_POOL_TOKENS="pool1 pool2" GH_STUB_FAIL_TOKENS="job pool1" expect false "run 499 ended success"
[[ "$(grep -c . "$tmp/gh.log")" == 4 ]] || fail "want three reads (job, pool1, pool2), then run 499's jobs with pool2: $(cat "$tmp/gh.log")"
GH_TOKEN=job BASE_AUTOFIX_POOL_TOKENS="pool1 pool2" GH_STUB_FAIL_TOKENS="job pool1 pool2" expect true "runs unreadable"
GH_TOKEN=job BASE_AUTOFIX_POOL_TOKENS="pool1" expect false "run 499 ended success"
[[ "$(grep -c . "$tmp/gh.log")" == 2 ]] || fail "a job token that reads asks no pool token: $(cat "$tmp/gh.log")"
NEXT_BASE_AUTOFIX_WINDOW_MINUTES=0 expect true "window off"
NEXT_BASE_AUTOFIX_WINDOW_MINUTES=abc expect true "window off"
GITHUB_EVENT_NAME=workflow_dispatch expect true "event workflow_dispatch"
GITHUB_RUN_ATTEMPT=2 expect true "re-run"
[[ ! -s "$tmp/gh.log" ]] || fail "a re-run read GitHub: $(cat "$tmp/gh.log")"

# 5. The window is the variable's: 30 minutes asks from now - 30 min.
rows
NEXT_BASE_AUTOFIX_WINDOW_MINUTES=30 expect true "within the last 30 min"
grep -q 'created=%3E%3D2027-01-15T07:30:00Z' "$tmp/gh.log" || fail "30-minute window read: $(cat "$tmp/gh.log")"

# 6. A push that changes a Cargo file repairs now, whatever repaired within the window (cmux#57132: one lock of five
#    updated, every --locked build red until the window let a repair run). Anything but "true" is held as before.
rows "510|completed|success|chore(next): base autofix at 0123456789ab" "499|completed|success|fix: a" "498|in_progress||fix: b"
BASE_AUTOFIX_CARGO_CHANGED=true expect true "changes a Cargo.toml or Cargo.lock"
[[ ! -s "$tmp/gh.log" ]] || fail "a Cargo push read GitHub: $(cat "$tmp/gh.log")"
BASE_AUTOFIX_CARGO_CHANGED=false expect false "run 499 ended success"
BASE_AUTOFIX_CARGO_CHANGED="" expect false "run 499 ended success"

echo "base-autofix-window: ok"
