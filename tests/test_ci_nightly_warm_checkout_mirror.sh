#!/usr/bin/env bash
# The warm nightly-next builder's checkout (nightly.yml, "Checkout build ref (warm nightly-next
# builder)") takes a commit the fleet mirror holds from the mirror, never from github.com.
# Run 45744507889 (11-26 03:09Z) borrowed the mirror and still fetched from origin: 429 x4, then 403.
# The step's own script is extracted from the workflow and run against a fake mirror and an origin
# that refuses every request.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMP="$(mktemp -d)"
bg_pids=()
cleanup() {
  for p in "${bg_pids[@]:-}"; do [ -n "$p" ] && kill "$p" 2>/dev/null || true; done
  rm -rf "$TMP"
}
trap cleanup EXIT

python3 - "$ROOT/.github/workflows/nightly.yml" "$TMP/step.sh" "$ROOT/tests" <<'PY'
import sys, yaml
sys.path.insert(0, sys.argv[3])
from nightly_workflow_text import nightly_text
loader = getattr(yaml, "CSafeLoader", yaml.SafeLoader)
wf = yaml.load(nightly_text(), Loader=loader)
for job in wf["jobs"].values():
    for step in job.get("steps", []):
        if step.get("name") == "Checkout build ref (warm nightly-next builder)":
            open(sys.argv[2], "w").write(step["run"])
            sys.exit(0)
sys.exit("warm builder checkout step not found")
PY

git_q() { git -c user.email=t@t -c user.name=t -c commit.gpgsign=false "$@"; }
git init -q "$TMP/src"
echo one > "$TMP/src/a"; git_q -C "$TMP/src" add a; git_q -C "$TMP/src" commit -qm one
echo two > "$TMP/src/a"; git_q -C "$TMP/src" commit -qam two
SHA="$(git -C "$TMP/src" rev-parse HEAD)"
mkdir -p "$TMP/git"
git clone -q --bare "$TMP/src" "$TMP/git/cmux.git"
touch "$TMP/git/cmux.git/glaeda-verified"
echo three > "$TMP/src/a"; git_q -C "$TMP/src" commit -qam three
NEW="$(git -C "$TMP/src" rev-parse HEAD)"

# A curl that fails (no raw.githubusercontent.com download of git_fetch_retry.py), and a capped
# sleep stub so wait_for_mirror's 5 s poll tick finishes the 1 s mirror wait promptly.
mkdir -p "$TMP/bin"
printf '#!/bin/sh\nexit 22\n' > "$TMP/bin/curl"; chmod +x "$TMP/bin/curl"
REAL_SLEEP="$(command -v sleep)"
printf '#!/bin/sh\nexec "%s" 0.2\n' "$REAL_SLEEP" > "$TMP/bin/sleep"; chmod +x "$TMP/bin/sleep"

run_step() {
  local ws="$1" sha="$2" runner="$3" out_file="$4"
  mkdir -p "$ws" "$runner"
  ( cd "$ws" && PATH="$TMP/bin:$PATH" GITHUB_WORKSPACE="$ws" RUNNER_TEMP="$runner" \
      BUILD_SHA="$sha" REPO_URL="file://$TMP/refuses-like-a-403" WORKFLOW_SHA="$sha" \
      GITHUB_REPOSITORY=none/none GITHUB_SERVER_URL=https://github.com GLAEDA_GIT_MIRROR_DIR="$TMP/git" FETCH_TOKEN=test-token \
      CHECKOUT_MIRROR_WAIT_SECONDS=1 CHECKOUT_FETCH_BACKOFF_SECONDS=0 GLAEDA_GIT_MIRROR_TOOL="$TMP/no-mirror-tool" \
      bash -e "$TMP/step.sh" ) >"$out_file" 2>&1
}

# Run all 3 independent checkout scenarios concurrently in isolated workspaces.
# 1. Cold slot, commit in the mirror, origin refuses: checks out from the mirror.
(
  set -euo pipefail
  if ! run_step "$TMP/ws1" "$SHA" "$TMP/runner1" "$TMP/out1"; then cat "$TMP/out1"; echo "FAIL: cold slot did not check out from the mirror"; exit 1; fi
  [ "$(git -C "$TMP/ws1" rev-parse HEAD)" = "$SHA" ] || { echo "FAIL: wrong HEAD"; exit 1; }
  [ "$(cat "$TMP/ws1/a")" = two ] || { echo "FAIL: wrong tree"; exit 1; }
  grep -q "is in the fleet mirror" "$TMP/out1" || { cat "$TMP/out1"; echo "FAIL: did not say it used the mirror"; exit 1; }
) >"$TMP/case1.log" 2>&1 &
bg1=$!; bg_pids+=("$bg1")

# 2. Commit the mirror lacks: still asks origin (and fails here, since origin refuses), and atomic staging leaves
#    no partial .git behind in the workspace.
(
  set -euo pipefail
  if run_step "$TMP/ws2" "$NEW" "$TMP/runner2" "$TMP/out2"; then echo "FAIL: a commit missing from the mirror skipped origin"; exit 1; fi
  grep -q "is in the fleet mirror" "$TMP/out2" && { echo "FAIL: claimed the mirror held a missing commit"; exit 1; }
  [ ! -e "$TMP/ws2/.git" ] || { echo "FAIL: failed cold checkout left a partial .git behind"; exit 1; }
) >"$TMP/case2.log" 2>&1 &
bg2=$!; bg_pids+=("$bg2")

# 3. Corrupt/partial .git (only .git with glaeda-mirror-borrow.json, config, empty objects/pack, no .git/index,
#    no working tree — the exact cmux.broken-guard-* state): warm-checkout clears it and recovers cleanly from
#    the local mirror with zero network fetches.
mkdir -p "$TMP/ws3/.git/objects/pack" "$TMP/ws3/.git/objects/info"
printf '{"objects": "%s/git/cmux.git/objects", "dev": 1, "ino": 1}\n' "$TMP" > "$TMP/ws3/.git/glaeda-mirror-borrow.json"
printf 'ref: refs/heads/main\n' > "$TMP/ws3/.git/HEAD"
printf '[core]\n\trepositoryformatversion = 0\n' > "$TMP/ws3/.git/config"
(
  set -euo pipefail
  if ! run_step "$TMP/ws3" "$SHA" "$TMP/runner3" "$TMP/out3"; then cat "$TMP/out3"; echo "FAIL: warm checkout did not recover from corrupt .git"; exit 1; fi
  [ "$(git -C "$TMP/ws3" rev-parse HEAD)" = "$SHA" ] || { echo "FAIL: recovered checkout has wrong HEAD"; exit 1; }
  [ -f "$TMP/ws3/.git/index" ] || { echo "FAIL: recovered checkout missing .git/index"; exit 1; }
  [ "$(cat "$TMP/ws3/a")" = two ] || { echo "FAIL: recovered checkout has wrong working tree"; exit 1; }
  grep -q "is in the fleet mirror" "$TMP/out3" || { cat "$TMP/out3"; echo "FAIL: recovered checkout did not use the mirror"; exit 1; }
) >"$TMP/case3.log" 2>&1 &
bg3=$!; bg_pids+=("$bg3")

bg_fail=0
for spec in "case1:$bg1:$TMP/case1.log" "case2:$bg2:$TMP/case2.log" "case3:$bg3:$TMP/case3.log"; do
  IFS=: read -r label pid log_path <<<"$spec"
  if ! wait "$pid"; then
    bg_fail=1
    echo "FAIL: $label failed:" >&2
    cat "$log_path" >&2
  fi
done
[ "$bg_fail" -eq 0 ] || exit 1

echo "PASS: warm nightly checkout takes mirror commits from the mirror, recovers corrupt .git, and stays atomic"
