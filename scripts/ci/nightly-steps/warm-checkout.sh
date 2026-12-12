#!/usr/bin/env bash
# nightly.yml build-nightly-app, nightly-next-one, nightly-next-prebuild, nightly-next-hedge:
# "Checkout build ref (warm nightly-next builder)" and "Checkout build ref (compile guest)". Moved out of the
# workflow to keep nightly.yml under its size budget (tests/test_ci_workflow_file_size.py); the step's env:
# still sets every input (BUILD_SHA, REPO_URL, WORKFLOW_SHA, FETCH_TOKEN). It runs from .publish-tooling,
# the workflow commit's scripts, since the workspace is not checked out yet.
set -euo pipefail
[[ "$BUILD_SHA" =~ ^[0-9a-f]{40}$ ]] || { echo "bad build sha: $BUILD_SHA" >&2; exit 1; }
fetch_auth=$(printf 'x-access-token:%s' "${FETCH_TOKEN:-}" | base64 | tr -d '\n')
echo "::add-mask::$fetch_auth"
export GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0="http.$GITHUB_SERVER_URL/.extraheader" \
  GIT_CONFIG_VALUE_0="AUTHORIZATION: basic $fetch_auth"
cd "$GITHUB_WORKSPACE"
[ -d .git ] || git init -q .
git config gc.auto 0
if git remote get-url origin >/dev/null 2>&1; then git remote set-url origin "$REPO_URL"; else git remote add origin "$REPO_URL"; fi
mirror="${GLAEDA_GIT_MIRROR_DIR:-/Users/Shared/cmux-build-fleet/git}/cmux.git"
trace_dir="$RUNNER_TEMP/checkout-git-trace2"
rm -rf "$trace_dir"
mkdir -p "$trace_dir"
export GIT_TRACE2_EVENT="$trace_dir"
source=""
report() {
  n=$(cat "$trace_dir"/* 2>/dev/null | grep '"event":"child_start"' | grep '"child_class":"remote-https"' | grep -c 'github\.com' || true)
  echo "checkout-git-fetches: github.com=${n:-0} commit=$BUILD_SHA source=${source:-none}"
  echo "::notice title=checkout git fetches::github.com git fetches in this checkout: ${n:-0}; commit from ${source:-none}"
  printf '### Checkout build ref\n\ngithub.com git fetches: %s; commit %s from %s\n' "${n:-0}" "$BUILD_SHA" "${source:-none}" >> "${GITHUB_STEP_SUMMARY:-/dev/null}"
}
trap report EXIT
slot_mib=$(( $(du -sk .git/objects/pack 2>/dev/null | cut -f1 || echo 0) / 1024 ))
mirror_ok=""
if [ -d "$mirror/objects" ] && [ ! -L "$mirror/objects" ] && [ ! -L "$mirror" ] && [ -f "$mirror/HEAD" ] \
    && [ -f "$mirror/glaeda-verified" ] && [ ! -e "$mirror/glaeda-repair-pending" ] && [ ! -e "$mirror/shallow" ]; then
  mirror_ok=1
fi
if [ -n "$mirror_ok" ] \
    && ! grep -qxF "$mirror/objects" .git/objects/info/alternates 2>/dev/null \
    && ids=$(stat -c '%d %i' "$mirror/objects" 2>/dev/null || stat -f '%d %i' "$mirror/objects") \
    && [[ "$ids" =~ ^[0-9]+\ [0-9]+$ ]]; then
  printf '{"objects": "%s", "dev": %s, "ino": %s}\n' "$mirror/objects" "${ids% *}" "${ids#* }" > .git/.glaeda-mirror-borrow.json.tmp
  mv -f .git/.glaeda-mirror-borrow.json.tmp .git/glaeda-mirror-borrow.json
  mkdir -p .git/objects/info
  echo "$mirror/objects" >> .git/objects/info/alternates
  echo "cold slot: borrowing $mirror/objects (slot packs before the fetch: $slot_mib MiB)"
else
  echo "slot packs before the fetch: $slot_mib MiB; alternates: $(tr '\n' ' ' < .git/objects/info/alternates 2>/dev/null || echo none)"
fi
if git rev-parse -q --verify HEAD >/dev/null; then
  git update-ref refs/remotes/origin/nightly-warm-base HEAD
fi
in_mirror() { [ -n "$mirror_ok" ] && git --git-dir="$mirror" cat-file -e "$1^{commit}" 2>/dev/null; }
from_mirror() {
  git -c protocol.version=2 -c http.lowSpeedLimit=1 -c http.lowSpeedTime=60 fetch -q --no-tags --no-recurse-submodules "$mirror" "$BUILD_SHA" \
    && git cat-file -e "$BUILD_SHA^{commit}" && source=mirror
}
mirror_tool="${GLAEDA_GIT_MIRROR_TOOL:-$HOME/.local/bin/glaeda-git-mirror}"
wait_for_mirror() {
  local until=$((SECONDS + $1)) kick=""
  while ! in_mirror "$BUILD_SHA"; do
    [ -n "$mirror_ok" ] && (( SECONDS < until )) || return 1
    if [ -z "$kick" ] && [ -x "$mirror_tool" ]; then
      echo "the mirror lacks $BUILD_SHA: asking the host's mirror fetcher for a pass"
      env -u GIT_TRACE2_EVENT "$mirror_tool" --apply --wait > "$RUNNER_TEMP/git-mirror-pass.log" 2>&1 &
      kick=$!
    elif [ -n "$kick" ] && ! kill -0 "$kick" 2>/dev/null; then
      in_mirror "$BUILD_SHA" && break
      echo "the mirror's pass ended without $BUILD_SHA: $(tail -c 400 "$RUNNER_TEMP/git-mirror-pass.log" 2>/dev/null)"
      kick=""
      sleep 15
      continue
    fi
    sleep 5
  done
}
# The fleet mirror is an optimization only. A commit it already holds is read from it; a commit it lacks is
# fetched from origin at once, and the mirror's pass is started in the background for the next job, never waited
# on. Run 48480828322 (2026-12-10) waited 300 s here, then 90 s more in glaeda's git shim, while every mirror
# fetch on the host failed. Leo: "stop having all these processes that need so many things to go right".
# CHECKOUT_MIRROR_WAIT_SECONDS > 0 brings the old wait back.
started=$SECONDS
if in_mirror "$BUILD_SHA" && from_mirror; then
  echo "$BUILD_SHA is in the fleet mirror: read in $((SECONDS - started)) s, no fetch from origin"
elif [ "${CHECKOUT_MIRROR_WAIT_SECONDS:-0}" -gt 0 ] && wait_for_mirror "$CHECKOUT_MIRROR_WAIT_SECONDS" && from_mirror; then
  echo "$BUILD_SHA is in the fleet mirror after a wait: read in $((SECONDS - started)) s, no fetch from origin"
elif [ -n "$mirror_ok" ] && [ -x "$mirror_tool" ]; then
  echo "the mirror lacks $BUILD_SHA: fetching from origin now; a mirror pass starts in the background for later jobs"
  ( env -u GIT_TRACE2_EVENT "$mirror_tool" --apply > "$RUNNER_TEMP/git-mirror-pass.log" 2>&1 & )
fi
fetch_retry="$RUNNER_TEMP/git_fetch_retry.py"
rm -f "$fetch_retry"
# git_fetch_retry.py imports ci_process_tree from beside itself (the ci-infra overlay's copy does), so the helper
# goes to the same folder first, from the same commit when it can.
git show "$WORKFLOW_SHA:scripts/ci/ci_process_tree.py" > "$RUNNER_TEMP/ci_process_tree.py" 2>/dev/null \
  || cp scripts/ci/ci_process_tree.py "$RUNNER_TEMP/" 2>/dev/null \
  || rm -f "$RUNNER_TEMP/ci_process_tree.py"
git show "$WORKFLOW_SHA:scripts/ci/git_fetch_retry.py" > "$fetch_retry" 2>/dev/null \
  || { [ -n "$mirror_ok" ] && git --git-dir="$mirror" show "$WORKFLOW_SHA:scripts/ci/git_fetch_retry.py" > "$fetch_retry" 2>/dev/null; } \
  || git show "$BUILD_SHA:scripts/ci/git_fetch_retry.py" > "$fetch_retry" 2>/dev/null \
  || cp scripts/ci/git_fetch_retry.py scripts/ci/ci_process_tree.py "$RUNNER_TEMP/" 2>/dev/null \
  || rm -f "$fetch_retry"
retry() {
  if [ -s "$fetch_retry" ]; then python3 "$fetch_retry" --tries 3 --timeout 600 --repo "$GITHUB_WORKSPACE" -- "$@"
  else
    echo "::warning title=warm checkout::git_fetch_retry.py unavailable; running git up to 3 times with the low-speed abort"
    local try
    for try in 1 2 3; do
      "$1" -c http.lowSpeedLimit=1 -c http.lowSpeedTime=60 "${@:2}" && return 0
      [ "$try" -lt 3 ] && sleep $((try * 30))
    done
    return 1
  fi
}
once() {
  if [ -s "$fetch_retry" ]; then python3 "$fetch_retry" --tries 1 --timeout 600 --repo "$GITHUB_WORKSPACE" -- "$@"
  else "$1" -c http.lowSpeedLimit=1 -c http.lowSpeedTime=60 "${@:2}"; fi
}
if [ -z "$source" ] && [ -z "${FETCH_TOKEN:-}" ]; then
  echo "::error title=warm checkout::the mirror lacks $BUILD_SHA and this job has no token; refusing an anonymous fetch from GitHub"
  exit 1
fi
if [ -z "$source" ]; then
  echo "::notice title=warm checkout::the mirror lacks $BUILD_SHA; fetching only that commit from GitHub"
  for delay in ${CHECKOUT_FETCH_BACKOFF_SECONDS:-0 30 60 120 240}; do
    if [ "$delay" -gt 0 ]; then echo "backing off $delay s, then the mirror first"; sleep "$delay"; fi
    if in_mirror "$BUILD_SHA" && from_mirror; then break; fi
    if once git -c protocol.version=2 fetch --no-tags --no-recurse-submodules origin "$BUILD_SHA"; then
      source=github
      break
    fi
  done
  [ -n "$source" ] || { echo "::error title=warm checkout::$BUILD_SHA is in neither the mirror nor GitHub's answer after 5 tries"; exit 1; }
fi
echo "fetched $BUILD_SHA from $source in $((SECONDS - started)) s"
git_dir="${GITHUB_WORKSPACE:?}/.git"
for key in core.sparseCheckout core.sparseCheckoutCone index.sparse; do
  git config --local --unset-all "$key" || true
  if [ -f "$git_dir/config.worktree" ]; then git config --file "$git_dir/config.worktree" --unset-all "$key" || true; fi
done
rm -f "${git_dir:?}/info/sparse-checkout"
hidden=$(git ls-files -t | grep -c '^S ' || true)
if [ "$hidden" -gt 0 ]; then
  echo "the kept clone was sparse ($hidden files out of the tree): checking out the whole tree"
  git ls-files -z | git update-index -z --no-skip-worktree --stdin
fi
git -c core.hooksPath=/dev/null checkout -q --force --detach "$BUILD_SHA"
git update-ref refs/remotes/origin/nightly-warm-base "$BUILD_SHA"
chmod -R u+w .build/go-path 2>/dev/null || true
git clean -ffdxq -e /cmux-tui/target/ -e /Native/OptChat/optchat-chief/target/ -e /cmux-next-ios/rust/target/ -e /.publish-tooling/
git reset -q --hard "$BUILD_SHA"
git submodule sync -q --recursive
sm_root=${mirror%/*}/submodules
normurl() { printf '%s' "$1" | sed -E 's#/+$##; s#\.git$##' | tr '[:upper:]' '[:lower:]'; }
sm_for() {  # URL COMMIT: the kept submodule mirror for URL that holds COMMIT
  local d u
  for d in "$sm_root"/*.git; do
    [ -d "$d/objects" ] && [ ! -L "$d/objects" ] && [ ! -L "$d" ] && [ -f "$d/HEAD" ] || continue
    u=$(git --git-dir="$d" config --get glaeda.url 2>/dev/null) || continue
    [ "$(normurl "$u")" = "$(normurl "$1")" ] || continue
    git --git-dir="$d" cat-file -e "$2^{commit}" 2>/dev/null && { printf '%s' "$d"; return 0; }
  done
  return 1
}
map_submodules() {  # GIT_DIR COMMIT
  local key sub url gitlink m
  { git --git-dir="$1" config --blob "$2:.gitmodules" --get-regexp '^submodule\..*\.path$' 2>/dev/null || true; } \
    | while read -r key sub; do
      url=$(git --git-dir="$1" config --blob "$2:.gitmodules" --get "${key%.path}.url" 2>/dev/null) || continue
      [[ "$url" == https://github.com/* ]] || continue
      gitlink=$(git --git-dir="$1" rev-parse -q --verify "$2:$sub" 2>/dev/null) || continue
      m=$(sm_for "$url" "$gitlink") || continue
      printf '%s\t%s\n' "$m" "$url"
      map_submodules "$m" "$gitlink" || true
    done
}
n=$GIT_CONFIG_COUNT sm_unmapped=$GIT_CONFIG_COUNT
while IFS=$'\t' read -r m url; do
  [ -n "$m" ] || continue
  echo "submodule $url: from the fleet mirror $m"
  export "GIT_CONFIG_KEY_$n=url.file://$m.insteadOf" "GIT_CONFIG_VALUE_$n=$url"
  n=$((n + 1))
done < <(map_submodules "$GITHUB_WORKSPACE/.git" "$BUILD_SHA" | sort -u)
if [ "$n" -gt "$GIT_CONFIG_COUNT" ]; then
  export "GIT_CONFIG_KEY_$n=protocol.file.allow" "GIT_CONFIG_VALUE_$n=always"
  export GIT_CONFIG_COUNT=$((n + 1))
fi
started=$SECONDS
if GIT_CONFIG_COUNT=$sm_unmapped git -c protocol.https.allow=never -c core.hooksPath=/dev/null submodule update --init --force --no-fetch --recursive \
    > "$RUNNER_TEMP/submodule-local.log" 2>&1; then
  echo "updated submodules from local objects in $((SECONDS - started)) s"
elif [ -n "${FETCH_TOKEN:-}" ]; then
  retry git -c protocol.version=2 -c core.hooksPath=/dev/null submodule update --init --force --depth=1 --recursive
  echo "updated submodules from GitHub with the release App token in $((SECONDS - started)) s"
else
  echo "::error title=warm checkout::the submodules need a GitHub fetch and this job minted no release App token; refusing an anonymous fetch: $(tail -c 400 "$RUNNER_TEMP/submodule-local.log")"
  exit 1
fi
git submodule foreach -q --recursive 'git clean -ffdxq && git reset -q --hard'
git submodule foreach -q --recursive git config --local gc.auto 0
packs=$(find .git/objects/pack -name '*.pack' | wc -l | tr -d ' ')
if [ "$packs" -gt 40 ]; then
  echo "$packs packs: repacking"
  git repack -a -d -l -q
fi
test "$(git rev-parse HEAD)" = "$BUILD_SHA"
git status --short | head -20
# The checkout put the build sha's pinned scripts/ci back over cmux-infra's (run 48388771012): lay it again.
relay="$(dirname "${BASH_SOURCE[0]}")/relay-infra-overlay.sh"
if [ -f "$relay" ]; then bash "$relay"; else echo "::warning title=infra overlay lost::relay-infra-overlay.sh is missing beside the warm checkout"; fi
