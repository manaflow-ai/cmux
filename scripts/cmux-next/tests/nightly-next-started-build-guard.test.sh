#!/usr/bin/env bash
# Tests for scripts/cmux-next/nightly-next-started-build-guard.sh with a fake gh and a fake
# supersede script that prints the mode it was given.
set -euo pipefail
root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)
guard="$root/scripts/nightly-next-no-cancel.sh"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/bin"
cat > "$tmp/bin/gh" <<'EOF'
#!/usr/bin/env bash
# $FAKE_RUNS: run ids, or "fail"; $FAKE_JOBS: "status conclusion" of run 2's nightly-next-build, or
# "fail". The guard's own --jq filter runs over the fake JSON with jq, so the filter is under test.
filter=""; prev=""
for a in "$@"; do [ "$prev" = --jq ] && filter=$a; prev=$a; done
case "$2" in
  */workflows/*)
    [ "$FAKE_RUNS" = fail ] && exit 1
    ids=$(printf '%s\n' $FAKE_RUNS | jq -R 'tonumber | {id: .}' | jq -s -c .)
    echo "{\"workflow_runs\": $ids}" | jq -r "$filter" ;;
  */runs/2/jobs*)
    [ "$FAKE_JOBS" = fail ] && exit 1
    set -- $FAKE_JOBS
    jq -n -r --arg s "$1" --arg c "${2:-}" \
      '{jobs: [{id: 99, name: "nightly-next-build", status: $s, conclusion: (if $c == "" then null else $c end)}, {id: 7, name: "decide", status: "completed", conclusion: "success"}]}' |
      jq -r "$filter" ;;
  *) ;;
esac
EOF
printf '#!/usr/bin/env bash\necho "mode=${NIGHTLY_NEXT_SUPERSEDE_QUEUED:-unset}"\n' > "$tmp/supersede.sh"
chmod +x "$tmp/bin/gh"

fail=0
check() { # name, want mode, runs, jobs
  local got
  got=$(PATH="$tmp/bin:$PATH" GITHUB_REPOSITORY=o/r GITHUB_RUN_ID=1 FAKE_RUNS="$3" FAKE_JOBS="$4" \
    NIGHTLY_NEXT_SUPERSEDE_QUEUED=on NIGHTLY_NEXT_SUPERSEDE_SCRIPT="$tmp/supersede.sh" bash "$guard" | tail -1)
  if [ "$got" = "mode=$2" ]; then echo "ok: $1"; else echo "FAIL: $1: got $got, want mode=$2"; fail=1; fi
}
check "no other run supersedes" on "1" ""
check "queued build supersedes" on "1 2" "queued"
check "in-progress build keeps" dry "1 2" "in_progress"
check "finished build keeps" dry "1 2" "completed success"
check "failed build keeps" dry "1 2" "completed failure"
check "skipped build supersedes" on "1 2" "completed skipped"
check "cancelled build supersedes" on "1 2" "completed cancelled"
check "run list error keeps" dry "fail" ""
check "jobs read error keeps" dry "1 2" "fail"
exit "$fail"
