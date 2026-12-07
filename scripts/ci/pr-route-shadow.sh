#!/usr/bin/env bash
# The pr-router route as a controller ci-step, in shadow (cmuxterm-hq build-fleet/cmd/controller/pr_route_shadow.go;
# RFD 0265 step 10). Kumquat: "Do not move pr-router.yml to cmux-ci. Delete it." The controller rebuilds the
# pull_request event from the webhook delivery, checks out the head, and runs this as reviewed on feat-cmux-next:
#
#   pr-route-shadow.sh route base=BASE_SHA event=BASE64_JSON
#
# It merges HEAD onto BASE with the base as first parent (the refs/pull/N/merge checkout pr-router.yml routes at,
# so pr_router.changed_files reads the same paths), runs `pr_router.py route` on that event with GITHUB_OUTPUT in a
# temp file, and prints one line the controller reads:
#
#   pr-route-shadow: land_status=S ios_status=S ui_status=S start=a.yml,b.yml
#
# It posts nothing and holds no token: the router's previous-head reads read nothing here (their disagreements name
# the reads the controller makes next). Exit 2: usage; 3: setup (no base, a merge conflict); 1: the route failed.
set -euo pipefail

usage() { echo "usage: pr-route-shadow.sh route base=BASE_SHA event=BASE64_JSON" >&2; exit 2; }
[[ "${1:-}" == route && "${2:-}" == base=* && "${3:-}" == event=* ]] || usage
base="${2#base=}"
event_b64="${3#event=}"
[[ "$base" =~ ^[0-9a-f]{40}$ ]] || usage

root="$(git rev-parse --show-toplevel)"
cd "$root"
head="$(git rev-parse HEAD)"
tmp="$(mktemp -d)"
trap 'git -C "$root" checkout -q --detach "$head" 2>/dev/null || true; rm -rf -- "$tmp"' EXIT

remote="$(git remote get-url origin 2>/dev/null || true)"
if [[ -z "$remote" ]]; then
  remote="${CMUX_CI_STEP_GIT_BASE:-https://github.com}"
  [[ "$remote" == */cmux || "$remote" == */cmux.git ]] || remote="${remote%/}/manaflow-ai/cmux.git"
fi
fetch() { git fetch --no-recurse-submodules --quiet --no-tags "$@" "$remote" || true; }
have() { git cat-file -e "$1^{commit}" 2>/dev/null; }
# A depth only bounds the download in a checkout that is already shallow; in a full clone it would truncate history
# for every worktree of it (tests/test_ci_no_shallow_dev_fetch.py), so there the fetch takes no depth.
shallow=false
near=()
far=()
if [[ "$(git rev-parse --is-shallow-repository)" == true ]]; then
  shallow=true
  near=(--depth=200)
  far=(--depth=1000)
fi
have "$base" || fetch ${near[@]+"${near[@]}"} "$base"
have "$base" || fetch ${far[@]+"${far[@]}"} refs/heads/feat-cmux-next
have "$base" || { echo "pr-route-shadow: cannot fetch base $base" >&2; exit 3; }
# merge-tree needs the merge base: deepen both sides until they meet.
for depth in 200 1000 full; do
  git merge-base "$base" "$head" >/dev/null 2>&1 && break
  if [[ "$shallow" != true ]]; then
    fetch "$head" "$base"; break
  elif [[ "$depth" == full ]]; then
    [[ "$(git rev-parse --is-shallow-repository)" == true ]] && fetch --unshallow "$head" "$base"
  else
    fetch "--deepen=$depth" "$head" "$base"
  fi
done
git merge-base "$base" "$head" >/dev/null 2>&1 || { echo "pr-route-shadow: $head and $base share no history here" >&2; exit 3; }
tree="$(git merge-tree --write-tree "$base" "$head")" || { echo "pr-route-shadow: $head does not merge onto $base (GitHub routes no merge ref)" >&2; exit 3; }
merge="$(GIT_AUTHOR_NAME=pr-route-shadow GIT_AUTHOR_EMAIL=ci@invalid GIT_COMMITTER_NAME=pr-route-shadow \
  GIT_COMMITTER_EMAIL=ci@invalid git commit-tree "${tree%%$'\n'*}" -p "$base" -p "$head" -m "shadow merge")"
git checkout -q --detach "$merge"

printf '%s' "$event_b64" | base64 -d >"$tmp/event.json"
: >"$tmp/out"
GITHUB_EVENT_PATH="$tmp/event.json" GITHUB_OUTPUT="$tmp/out" GITHUB_REPOSITORY=manaflow-ai/cmux GITHUB_STEP_SUMMARY= \
  GH_TOKEN= GITHUB_TOKEN= python3 -I scripts/ci/pr_router.py route >"$tmp/route.log" 2>&1 || {
  tail -n 40 "$tmp/route.log" >&2; echo "pr-route-shadow: pr_router.py route failed" >&2; exit 1; }
python3 -I - "$tmp/out" <<'PY'
import json, sys
out = {}
for line in open(sys.argv[1], encoding="utf-8"):
    k, _, v = line.rstrip("\n").partition("=")
    out[k] = v
start = ",".join(json.loads(out.get("start") or "[]"))
print(f"pr-route-shadow: land_status={out.get('land_status', '')} ios_status={out.get('ios_status', '')} "
      f"ui_status={out.get('ui_status', '')} start={start}")
PY
