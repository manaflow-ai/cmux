#!/usr/bin/env bash
# base-autofix-since.sh prints the head of the newest run on the branch that wrote the
# base-autofix-own-exports marker, however many runs were superseded since. Superseded runs end
# completed/cancelled, and on 2026-11-29 they filled the whole page of 30 completed runs the script read,
# so it printed nothing and every run repaired all areas cold (run 46301641807).
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
script="$here/../base-autofix-since.sh"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

# A fake gh: `gh api PATH --jq FILTER` runs FILTER over the fixture for PATH, the way gh does.
mkdir -p "$tmp/bin"
cat > "$tmp/bin/gh" <<'GH'
#!/usr/bin/env bash
[[ "$1" == api ]] || exit 2
path="$2"; filter="${4:-.}"
# Like the real gh on a refused call (run 48434772571, rate limit): the error body goes to stdout, untouched
# by --jq, and gh exits 1.
[[ -n "${GH_FAIL:-}" ]] && { printf '{\n\t"message": "API rate limit exceeded for installation.",\n\t"status": "403"\n}'; echo "gh: API rate limit exceeded (HTTP 403)" >&2; exit 1; }
case "$path" in
  */workflows/*/runs*) file="$FIXTURES/runs.json" ;;
  */artifacts*) file="$FIXTURES/artifacts.json" ;;
  *) exit 2 ;;
esac
jq -r "$filter" "$file"
GH
chmod +x "$tmp/bin/gh"
export PATH="$tmp/bin:$PATH" FIXTURES="$tmp"

# 30 newest completed runs: 29 superseded pendings and 1 failure, none with a marker (as on 2026-11-29).
python3 - "$tmp" <<'PY'
import json, sys
d = sys.argv[1]
runs = [{"id": 1000 + i, "head_sha": f"pending{i}", "conclusion": "cancelled"} for i in range(29)]
runs.append({"id": 900, "head_sha": "failed900", "conclusion": "failure"})
json.dump({"workflow_runs": runs}, open(f"{d}/runs.json", "w"))
arts = [
    {"workflow_run": {"id": 777, "head_branch": "lane/x", "head_sha": "otherbranch"}, "expired": False},
    {"workflow_run": {"id": 500, "head_branch": "feat-cmux-next", "head_sha": "marked500"}, "expired": False},
    {"workflow_run": {"id": 400, "head_branch": "feat-cmux-next", "head_sha": "marked400"}, "expired": True},
]
json.dump({"artifacts": arts}, open(f"{d}/artifacts.json", "w"))
PY

# 1. The marker run is past every superseded run: its head is the start, not "nothing" (all repairs).
out="$(bash "$script" feat-cmux-next)"
[[ "$out" == marked500 ]] || fail "expected marked500 (the newest marker run on the branch), got '$out'"

# 2. Another branch's marker never counts.
out="$(bash "$script" lane/none)"
[[ -z "$out" ]] || fail "a branch with no marker printed '$out'"

# 3. An expired marker still names its run.
python3 - "$tmp" <<'PY'
import json, sys
d = sys.argv[1]
a = json.load(open(f"{d}/artifacts.json"))
a["artifacts"] = [x for x in a["artifacts"] if x["workflow_run"]["id"] != 500]
json.dump(a, open(f"{d}/artifacts.json", "w"))
PY
out="$(bash "$script" feat-cmux-next)"
[[ "$out" == marked400 ]] || fail "an expired marker was passed over: '$out'"

# 4. GitHub refuses: nothing printed, exit 0 (the caller runs every repair). The refusal's JSON body
# must not reach stdout: the workflow handed it to git as a commit ("fatal: invalid refspec '{'", run 48434772571).
out="$(GH_FAIL=1 bash "$script" feat-cmux-next)" || fail "a refused read failed the step"
[[ -z "$out" ]] || fail "a refused read printed '$out'"

echo "PASS base-autofix-since"
