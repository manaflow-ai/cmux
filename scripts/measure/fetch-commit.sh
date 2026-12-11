# shellcheck shell=bash
# Sourced, not run. measure_fetch_commit ROOT SHA [DEPTH]: makes SHA's commit (and DEPTH-1 parents) present in ROOT's
# checkout, for a measure script that runs a before/after pair.
#
# A fleet step's source is a shallow tree of the step's own ref with no `origin` remote (step-source-shallow-v1), so a
# plain `git fetch origin SHA` there fails with "'origin' does not appear to be a git repository" and the before arm
# never runs: scripts/measure/hang-collector-note-stall.sh died that way on an exclusive Mac after 4 h in the queue
# (cmux#58752's bench, 2026-11-26). So origin first, then the public repository (step-source-public-v1), as
# app-at-commit.sh already did. A depth flag only in a checkout that is already shallow: never turn a full clone
# shallow (tests/test_ci_no_shallow_dev_fetch.py).
# measure_fetch_remotes ROOT: the remotes a measure fetch tries, in order, one per line: origin when ROOT has one, the
# public repository (CMUX_MEASURE_FETCH_URL), then the controller's git proxy when the fleet worker names it
# (CMUX_CI_GIT_PROXY, hq worker github_proxy.go withStepGitProxyBase). A step's shallow source has no history of its own and
# its promisor bundle omits it too, so a GitHub that stalls left the look nowhere to go: steps 89f83cfe (cmuxs-Mac-mini)
# and 61c58ce4 (a fleet host) died deepening from GitHub, "curl 28 Operation too slow", on 2026-12-01.
# A fleet Mac also keeps a local mirror of this repository (CMUX_CI_STEP_GLAEDA_MIRROR_DIR, as
# scripts/ci/ios-sim-fetch-commit.sh already uses): tried right after origin, so a warm slot with no origin fetches
# from local disk instead of GitHub. cargo-test-macos.sh died on a warm slot with "'origin' does not appear to be a git
# repository" for want of it (2026-12-10).
measure_fetch_remotes() {
  local mirror="${CMUX_CI_STEP_GLAEDA_MIRROR_DIR:-/Users/Shared/cmux-build-fleet/git}/cmux.git"
  git -C "$1" remote get-url origin >/dev/null 2>&1 && echo origin
  [[ -d "$mirror" ]] && echo "$mirror"
  echo "${CMUX_MEASURE_FETCH_URL:-https://github.com/manaflow-ai/cmux.git}"
  [[ -z "${CMUX_CI_GIT_PROXY:-}" ]] || echo "${CMUX_CI_GIT_PROXY%/}/manaflow-ai/cmux.git"
}

# measure_git_fetch ROOT ARGS...: one bounded fetch. A transfer that moves no byte for CMUX_MEASURE_FETCH_STALL_S
# (default 60 s, not the worker's 300) ends, so the next remote gets its turn while the step still has time.
measure_git_fetch() {
  local root="$1"; shift
  GIT_HTTP_LOW_SPEED_LIMIT=1 GIT_HTTP_LOW_SPEED_TIME="${CMUX_MEASURE_FETCH_STALL_S:-60}" \
    git -C "$root" -c gc.auto=0 -c maintenance.auto=false fetch -q --no-tags --no-recurse-submodules "$@"
}

measure_fetch_commit() {
  local root="$1" sha="$2" want="${3:-1}" depth=() remote
  local tip="$sha"
  (( want > 1 )) && tip="$sha~$((want - 1))"
  git -C "$root" cat-file -e "$tip^{commit}" 2>/dev/null && return 0
  [[ "$(git -C "$root" rev-parse --is-shallow-repository)" == true ]] && depth=(--depth="$want")
  # No auto-maintenance: a fetch's detached `gc --auto` rewrites .git/shallow while the next arm's fetch reads it, and
  # that fetch dies with "fatal: shallow file has changed since we read it" (the third arm of step c84d9c7c,
  # hang-collector-note-stall.sh, 2026-11-29, after 7 h in the queue). One retry covers any other writer.
  # Each failed attempt's own git error is kept and printed with the refusal: under -q alone the look of cmux#64687
  # printed only "UPL cannot fetch <sha>" (step 0a796e7a, 2026-11-29) and nobody could say which fetch died or why.
  local try err="" why remotes=()
  while IFS= read -r remote; do remotes+=("$remote"); done < <(measure_fetch_remotes "$root") # no mapfile: macOS bash 3.2
  git -C "$root" remote get-url origin >/dev/null 2>&1 || err+="  origin: no origin remote (a fleet step's source)"$'\n'
  for try in 1 2; do
    for remote in "${remotes[@]}"; do
      why="$(measure_git_fetch "$root" ${depth[@]+"${depth[@]}"} "$remote" "$sha" 2>&1)" && return 0
      err+="  $remote (try $try): $(printf '%s' "$why" | tail -n 2 | tr '\n' ' ')"$'\n'
    done
  done
  # A partial clone whose promisor is broken (a removed step bundle, a half-written pack) fails every plain fetch with
  # "could not fetch ... from promisor remote" or "invalid index-pack output": the thin pack names delta bases this
  # checkout cannot read. --refetch ignores the local objects and takes whole ones, so it does not lean on them (the
  # look of cmux#64221 died that way twice on a fleet Mac, steps debd78f3 and e55f7d29, 2026-11-29).
  for remote in "${remotes[@]}"; do
    why="$(measure_git_fetch "$root" --refetch ${depth[@]+"${depth[@]}"} "$remote" "$sha" 2>&1)" && return 0
    err+="  $remote (refetch): $(printf '%s' "$why" | tail -n 2 | tr '\n' ' ')"$'\n'
  done
  printf 'measure_fetch_commit: cannot fetch %s from %s\n%s' "$sha" "${remotes[*]}" "$err" >&2
  return 1
}

# measure_merge_base ROOT A B: prints A and B's merge base, deepening ROOT's history first when it is shallow. Both
# commits are fetched (measure_fetch_commit), then, while there is no merge base, the history behind both is deepened
# (--deepen, 200 then 2000 commits, then --unshallow) from each of measure_fetch_remotes in turn until one answers. A
# step's shallow source has neither origin nor history, so `git fetch --unshallow origin` there failed silently and
# the look's onto-merge had no base (ui-proof-look.sh, 2026-11-29). Returns 1 with the reason on stderr.
measure_merge_base() {
  local root="$1" a="$2" b="$3" remote step why remotes=() err
  measure_fetch_commit "$root" "$a" || return 1
  measure_fetch_commit "$root" "$b" || return 1
  git -C "$root" merge-base "$a" "$b" 2>/dev/null && return 0
  while IFS= read -r remote; do remotes+=("$remote"); done < <(measure_fetch_remotes "$root") # no mapfile: macOS bash 3.2
  # Each deepen tries every remote, plainly then by --refetch, each attempt bounded by measure_git_fetch's stall limit;
  # it fails only when all of them did, naming each one's own error.
  for step in --deepen=200 --deepen=2000 --unshallow; do
    [[ "$(git -C "$root" rev-parse --is-shallow-repository)" == true ]] || break
    err=""
    for remote in "${remotes[@]}"; do
      why="$(measure_git_fetch "$root" "$step" "$remote" "$a" "$b" 2>&1)" && { err=""; break; }
      err+="  $remote: $(printf '%s' "$why" | tail -n 3 | tr '\n' ' ')"$'\n'
      why="$(measure_git_fetch "$root" --refetch "$step" "$remote" "$a" "$b" 2>&1)" && { err=""; break; }
      err+="  $remote (refetch): $(printf '%s' "$why" | tail -n 3 | tr '\n' ' ')"$'\n'
    done
    [[ -z "$err" ]] || { printf 'measure_merge_base: fetch %s failed from every remote:\n%s' "$step" "$err" >&2; return 1; }
    git -C "$root" merge-base "$a" "$b" 2>/dev/null && return 0
  done
  echo "measure_merge_base: $a and $b share no history in $root, even unshallowed" >&2
  return 1
}
