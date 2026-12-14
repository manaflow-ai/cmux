#!/usr/bin/env bash
# request-tree-publish.sh: a nightly whose tree has no publisher requests one (tree-request first, then an
# artifacts dispatch on feat-cmux-next when nothing starts); a published or actively published tree dispatches
# nothing. No network: gh and the pin script are stubs. Also checks the bundle step is wired to it.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/../../.." && pwd)
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/bin"
cat > "$TMP/bin/gh" <<'EOF2'
#!/usr/bin/env bash
if [[ "$1 $2" == "workflow run" ]]; then
  echo "$*" >> "$STUB/dispatched"
  # a successful tree-request starts a publisher when the stub says so
  [[ "$3" == cmux-tui-tree-request.yml && -f "$STUB/request-starts-run" ]] && touch "$STUB/active"
  # The token named in $STUB/spent answers what a spent rate limit does (NIGHTLY 46565402781).
  if [[ -f "$STUB/spent" && "${GH_TOKEN:-}" == "$(cat "$STUB/spent")" ]]; then echo "HTTP 403: API rate limit exceeded" >&2; exit 1; fi
  echo "token=${GH_TOKEN:-}" >> "$STUB/tokens"
  [[ ! -f "$STUB/refuse" ]]; exit
fi
if [[ "$1 $2" == "run list" ]]; then
  # gh applies --jq itself: print what the filter yields (a live RC Intel artifacts run's id, or nothing).
  [[ -f "$STUB/rc-live" ]] && echo 4242; exit 0
fi
if [[ "$1" == api && "$2" == repos/*/compare/* ]]; then
  [[ -f "$STUB/compare-fails" ]] && { echo "HTTP 403: API rate limit exceeded" >&2; exit 1; }
  if [[ -f "$STUB/off-branch" ]]; then echo diverged; else echo behind; fi; exit 0
fi
echo "unexpected gh $*" >&2; exit 2
EOF2
cat > "$TMP/pin.sh" <<'EOF2'
#!/usr/bin/env bash
case "$1" in
  verify-key) [[ -f "$STUB/published" ]] ;;
  active-publisher) [[ -f "$STUB/active" ]] && echo 0123456789abcdef0123456789abcdef01234567; exit 0 ;;
esac
EOF2
chmod +x "$TMP/bin/gh" "$TMP/pin.sh"
key=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa commit=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
run_case() { # <name> [flag files...]
  local stub="$TMP/$1"; mkdir -p "$stub"; shift
  local f; for f in "$@"; do touch "$stub/$f"; done
  status=0
  # The job token the nightly step passes (GH_TOKEN: github.token), set here so the runner's own environment
  # (a checks job has no GH_TOKEN; request-tree-publish.sh skips an empty token) never decides a case.
  out=$(PATH="$TMP/bin:$PATH" STUB="$stub" GITHUB_REPOSITORY=o/r CMUX_TUI_PIN_SCRIPT="$TMP/pin.sh" GH_TOKEN=job GH_TOKEN_SPARES= \
    CMUX_TUI_TREE_REQUEST_GRACE_SECONDS=1 CMUX_TUI_TREE_REQUEST_POLL_SECONDS=1 CMUX_TUI_TREE_REQUIRE_X86_64="${X86:-}" \
    bash "$ROOT/scripts/cmux-next/request-tree-publish.sh" "$key" "$commit" 2>&1) || status=$?
  dispatched=$(cat "$stub/dispatched" 2>/dev/null || true)
}
fail() { printf '%s (exit %s):\n%s\ndispatched: %s\n' "$1" "$status" "$out" "$dispatched" >&2; exit 1; }

run_case published published
[[ "$status" == 0 && -z "$dispatched" ]] || fail "a published tree dispatches nothing"
run_case active active
[[ "$status" == 0 && -z "$dispatched" ]] || fail "an active publisher dispatches nothing"
run_case requested request-starts-run
[[ "$status" == 0 && "$dispatched" == "workflow run cmux-tui-tree-request.yml --repo o/r --ref feat-cmux-next -f commit=$commit" ]] \
  || fail "a missing tree with no publisher requests it through cmux-tui-tree-request.yml only"
run_case never-ran
[[ "$status" == 0 ]] && grep -q "^workflow run cmux-tui-artifacts.yml --repo o/r --ref feat-cmux-next$" < <(printf '%s\n' "$dispatched") \
  && grep -q "^workflow run cmux-tui-tree-request.yml" < <(printf '%s\n' "$dispatched") \
  || fail "no publisher after the request: one artifacts dispatch on feat-cmux-next"
# A commit off feat-cmux-next (a proof build's merge commit, run 47108407086) never reaches the tree-request
# workflow, whose refusal is a red run on the branch: only the branch's artifacts dispatch.
run_case off-branch off-branch
[[ "$status" == 0 && "$dispatched" == "workflow run cmux-tui-artifacts.yml --repo o/r --ref feat-cmux-next" ]] \
  || fail "a commit off feat-cmux-next dispatches no tree-request, only the artifacts run"
# An unanswered compare keeps the request (the workflow still checks the commit).
run_case compare-fails compare-fails request-starts-run
[[ "$status" == 0 && "$dispatched" == "workflow run cmux-tui-tree-request.yml --repo o/r --ref feat-cmux-next -f commit=$commit" ]] \
  || fail "an unanswered compare still requests the tree"
run_case refused refuse
[[ "$status" == 1 ]] || fail "both dispatches refused: exit 1"
# A spent GH_TOKEN falls over to the pool's spare and prints gh's real error, not a guess about permissions.
stub="$TMP/spent"; mkdir -p "$stub"; echo first > "$stub/spent"; touch "$stub/request-starts-run"; status=0
out=$(PATH="$TMP/bin:$PATH" STUB="$stub" GITHUB_REPOSITORY=o/r CMUX_TUI_PIN_SCRIPT="$TMP/pin.sh" GH_TOKEN=first \
  GH_TOKEN_SPARES="second third" CMUX_TUI_TREE_REQUEST_GRACE_SECONDS=1 CMUX_TUI_TREE_REQUEST_POLL_SECONDS=1 \
  bash "$ROOT/scripts/cmux-next/request-tree-publish.sh" "$key" "$commit" 2>&1) || status=$?
dispatched=$(cat "$stub/dispatched" 2>/dev/null || true)
[[ "$status" == 0 ]] && grep -qx "token=second" "$stub/tokens" && grep -q "API rate limit exceeded" < <(printf '%s\n' "$out") \
  && ! grep -q "needs actions: write" < <(printf '%s\n' "$out") || fail "a spent GH_TOKEN must fall over to GH_TOKEN_SPARES and say why"
# An RC build (CMUX_TUI_TREE_REQUIRE_X86_64=1) needs the universal client, which only an rc_dry=intel dispatch builds
# on feat-cmux-next. RC Intel dry run 49240190172 (2026-12-14) re-ran the commit's arm64 run and dispatched a plain
# arm64 artifacts run, waited 1500 s on them, and failed "Bundle the cmux-tui client".
X86=1 run_case rc-universal
[[ "$status" == 0 && "$dispatched" == "workflow run cmux-tui-artifacts.yml --repo o/r --ref feat-cmux-next -f rc_dry=intel" ]] \
  || fail "an RC build with no universal tree dispatches one rc_dry=intel artifacts run, and no tree-request"
# An active publisher of the key is a plain arm64 run: it never brings the x86_64 client.
X86=1 run_case rc-arm64-active active
[[ "$status" == 0 && "$dispatched" == "workflow run cmux-tui-artifacts.yml --repo o/r --ref feat-cmux-next -f rc_dry=intel" ]] \
  || fail "an RC build still asks for the universal tree while an arm64 run of the key is active"
X86=1 run_case rc-live rc-live
[[ "$status" == 0 && -z "$dispatched" ]] || fail "a queued or running RC Intel artifacts run is the publisher: no second dispatch"
X86=1 run_case rc-published published
[[ "$status" == 0 && -z "$dispatched" ]] || fail "a published universal tree dispatches nothing"
X86=1 run_case rc-refused refuse
[[ "$status" == 1 ]] || fail "the rc_dry=intel dispatch refused: exit 1"
run_case bad-args
status=0; bash "$ROOT/scripts/cmux-next/request-tree-publish.sh" nope nope >/dev/null 2>&1 || status=$?
[[ "$status" == 2 ]] || fail "bad arguments exit 2"

python3 -I "$ROOT/scripts/cmux-next/tests/request_tree_publish_wiring.py" || fail "the bundle step wiring (above)"
echo "request-tree-publish: ok"
