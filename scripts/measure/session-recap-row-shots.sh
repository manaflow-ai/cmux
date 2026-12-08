#!/usr/bin/env bash
# Screenshots of the chat menu's Session Recap row (cmux#69706) and of the recap it turns off, on a fresh build of a
# commit, on a fleet Mac with a display. Driver: scripts/measure/session_recap_row_shots.py (its module text says the
# flow). Leo: "i feel like i shuold be able to disable session recaps" / "while im in the chat itself im not sure how
# the cli does it".
#   cmux-ci run --class exclusive --display --label measure --script scripts/measure/session-recap-row-shots.sh \
#     --ref <sha> --arg=base_url=http://100.120.48.119:4016 [--arg=build=SHA] [--arg=model=claude-haiku-5-5] \
#     [--arg=claude=2.1.325] --artifact .build/session-recap-row-shots/report.tgz --timeout 3600
# base_url= is a Claude route that needs no credential (a router that signs requests itself, SR2), as
# local-chat-first-reply.sh: Claude Code gets only that base URL and a placeholder key.
# The recap pair waits for real: the daemon's away threshold (acpmux hub/away_recap.rs AWAY, 5 minutes) is a constant
# with no setting or environment override, so the two chats stay hidden for AWAY plus a margin.
# Output: SRR PASS|FAIL lines, SESSION-RECAP-ROW-SHOTS {json}, and report.tgz (the four PNGs, result.json, logs).
set -uo pipefail
cd "$(git rev-parse --show-toplevel)" || exit 3
root="$PWD"
. scripts/measure/app-at-commit.sh
base_url="" build="" model="claude-haiku-5-5" claude_version="2.1.325"
for arg in "$@"; do
  case "$arg" in
    base_url=*) base_url="${arg#base_url=}" ;;
    build=*) build="${arg#build=}" ;;
    model=*) model="${arg#model=}" ;;
    claude=*) claude_version="${arg#claude=}" ;;
    *) echo "session-recap-row-shots.sh: unknown argument $arg" >&2; exit 2 ;;
  esac
done
[[ "$base_url" =~ ^https?://[A-Za-z0-9.-]+(:[0-9]{1,5})?$ ]] || { echo "session-recap-row-shots.sh: base_url=http://HOST[:PORT] is required" >&2; exit 2; }
[[ -z "$build" || "$build" =~ ^[0-9a-f]{7,40}$ ]] || { echo "session-recap-row-shots.sh: build=SHA" >&2; exit 2; }
[[ "$model" =~ ^[A-Za-z0-9._/-]{1,80}$ ]] || { echo "session-recap-row-shots.sh: model=NAME" >&2; exit 2; }
[[ "$claude_version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "session-recap-row-shots.sh: claude=X.Y.Z" >&2; exit 2; }
[[ "$(uname -s)" == Darwin ]] || { echo "session-recap-row-shots.sh: runs on a Mac" >&2; exit 2; }
tmp="$(mktemp -d)"
report="$root/.build/session-recap-row-shots"  # finish reads it: set in the block mktemp-trap.test.py runs alone
finish() {
  # ${report:-}: the trap may run before report is set (mktemp-trap.test.py runs this block alone, under set -u).
  [[ -z "${report:-}" ]] || tar -czf "$report/report.tgz" -C "$report" --exclude report.tgz . 2>/dev/null || true
  measure_remove_scratch "$tmp"
}
trap finish EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
mkdir -p "$report/shots"
echo "SRR host=$(scutil --get ComputerName 2>/dev/null || hostname) macos=$(sw_vers -productVersion) harness_rev=$(git rev-parse HEAD) build=${build:-harness} model=$model"
curl -fsS -m 10 -o /dev/null "$base_url/_subrouter/ready" || { echo "SRR FAIL rig: the route $base_url is not reachable" >&2; exit 3; }

dl="https://downloads.claude.ai/claude-code-releases/$claude_version"
curl -fsSL --proto '=https' -m 60 "$dl/manifest.json" -o "$tmp/claude-manifest.json" || exit 3
want="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["platforms"]["darwin-arm64"]["checksum"])' "$tmp/claude-manifest.json")"
curl -fsSL --proto '=https' -m 600 "$dl/darwin-arm64/claude" -o "$tmp/claude" || exit 3
[[ "$(shasum -a 256 "$tmp/claude" | awk '{print $1}')" == "$want" ]] || { echo "SRR FAIL rig: claude $claude_version sha256 mismatch"; exit 3; }
chmod 755 "$tmp/claude"

tag="recapshots"
git submodule update --init --depth 1 ghostty ghostty-next >/dev/null
if [[ -n "$build" ]]; then
  app="$(measure_app_at_commit "$build" "$tag" "$tmp/at" --config bench)"
  ref="$build"
else
  CMUX_DEV_BACKEND_MODE=local ./scripts/reload.sh --tag "$tag" --config bench >"$report/reload.log" 2>&1
  app="$(sed -n '/^App path:/{n;s/^ *//;p;}' "$report/reload.log" | tail -n 1)"
  ref="$(git rev-parse HEAD)"
fi
[[ -n "$app" && -d "$app" ]] || { echo "SRR FAIL rig: the build printed no app path"; tail -n 40 "$report/reload.log" 2>/dev/null; exit 3; }
echo "SRR build ref=$ref app=$app"
CMUX_BENCH_LAUNCH=direct python3 scripts/measure/session_recap_row_shots.py --app "$app" --base-url "$base_url" \
  --claude "$tmp/claude" --model "$model" --ref "$ref" --out "$report"
