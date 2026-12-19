#!/usr/bin/env bash
# cmux-next.yml crash gate verdict (note-77).
set -euo pipefail

off_push="${OFF_PUSH:-}"
if [[ -z "$off_push" ]]; then
  off_push="$(python3 - <<'PY'
import json
import os

try:
    with open(os.environ["GITHUB_EVENT_PATH"], encoding="utf-8") as stream:
        event = json.load(stream)
except (KeyError, OSError, ValueError):
    event = {}
pull = event.get("pull_request") or {}
labels = {item.get("name") for item in pull.get("labels") or []}
name = os.environ.get("GITHUB_EVENT_NAME", "")
action = event.get("action", "")
label = (event.get("label") or {}).get("name", "")
base = (pull.get("base") or {}).get("ref", "")
head_repo = (pull.get("head") or {}).get("repo", {}).get("full_name", "")
repository = os.environ.get("GITHUB_REPOSITORY", "")
one_shot = os.environ.get("FULL_CI", "1")
off = (
    name != "pull_request"
    or action == "labeled" and label == "ready-to-land"
    or "ready-to-land" in labels
    or (
        "full-ci" in labels
        and (
            base != "feat-cmux-next"
            or action == "labeled" and label == "full-ci"
            or one_shot == "0"
        )
    )
)
if name == "pull_request" and head_repo != repository:
    off = False
print("true" if off else "false")
PY
  )"
fi

superseded_push() {  # scripts/ci/needs_verdict.py SUPERSEDED_RULE, copied verbatim (tests/test_needs_verdict.py)
  local what=$1 head bound=()
  [[ "${GITHUB_EVENT_NAME:-}" == push && -n "${GITHUB_SHA:-}" && -n "${GITHUB_REF:-}" ]] || return 1
  if command -v timeout >/dev/null; then bound=(timeout 20); fi  # a Mac runner may have none
  head="$(${bound[@]+"${bound[@]}"} git -c http.lowSpeedLimit=1 -c http.lowSpeedTime=15 ls-remote \
    "${GITHUB_SERVER_URL:-https://github.com}/${GITHUB_REPOSITORY:-}.git" "$GITHUB_REF" 2>/dev/null \
    | awk 'NR==1{print $1}')" || head=""
  [[ -n "$head" && "$head" != "$GITHUB_SHA" ]] || return 1
  echo "::notice title=$what: superseded::not judged at $GITHUB_SHA: a newer push ($head) replaced its waiting job, and that push's run carries the verdict"
}

case "$OUTCOME" in
  success) echo "crash gate: every deliberate crash ended the app in time" ;;
  failure) echo "::error::crash gate: red; the cause (a crash froze the app, no app to test, or infra/display: no console) is in step Crash ends the app above"; exit 1 ;;
  *)
    if [[ "$COMPILE" == success && "$off_push" == false ]]; then
      echo "crash gate: not run on this push: a display suite runs after the merge, on full-ci and on ready-to-land (RFD 0013)"; exit 0
    fi
    if [[ "$COMPILE" == success ]]; then
      echo "::error::crash gate: the scheme compile succeeded but the gate step did not run (outcome '${OUTCOME:-none}'; the compile's Pack/Hand the app steps say why)"; exit 1
    fi
    if [[ $COMPILE == cancelled ]] && superseded_push "crash gate"; then exit 0; fi
    [[ $COMPILE == failure ]] || { echo "::error::no verdict: crash gate: compile ${COMPILE:-none}"; exit 3; }
    echo "crash gate: not run, the scheme compile ended $COMPILE before it" ;;
esac
