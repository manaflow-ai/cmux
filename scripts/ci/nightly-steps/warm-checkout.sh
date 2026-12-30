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
mirror="${GLAEDA_GIT_MIRROR_DIR:-/Users/Shared/cmux-build-fleet/git}/cmux.git"
trace_dir="$RUNNER_TEMP/checkout-git-trace2"
rm -rf "$trace_dir"
mkdir -p "$trace_dir"
export GIT_TRACE2_EVENT="$trace_dir"
source=""
stage=""
report() {
  if [ -n "${stage:-}" ] && [ -d "$stage" ]; then rm -rf -- "$stage" || true; fi
  n=$(cat "$trace_dir"/* 2>/dev/null | grep '"event":"child_start"' | grep '"child_class":"remote-https"' | grep -c 'github\.com' || true)
  echo "checkout-git-fetches: github.com=${n:-0} commit=$BUILD_SHA source=${source:-none}"
  echo "::notice title=checkout git fetches::github.com git fetches in this checkout: ${n:-0}; commit from ${source:-none}"
  printf '### Checkout build ref\n\ngithub.com git fetches: %s; commit %s from %s\n' "${n:-0}" "$BUILD_SHA" "${source:-none}" >> "${GITHUB_STEP_SUMMARY:-/dev/null}"
}
trap report EXIT
# Pre-reuse integrity check: a partial/corrupt .git (e.g. aborted borrow with no .git/index, missing HEAD tree,
# or dead alternates) is cleared so the atomic cold-clone path below rebuilds it cleanly instead of failing.
if [ -d .git ]; then
  corrupt_why=""
  if ! git rev-parse -q --verify 'HEAD^{commit}' >/dev/null 2>&1; then
    corrupt_why="no readable HEAD commit"
  elif ! git cat-file -e 'HEAD^{tree}' 2>/dev/null; then
    corrupt_why="HEAD tree unreadable (missing objects/packs)"
  elif [ ! -f .git/index ]; then
    corrupt_why="no .git/index"
  elif [ -f .git/objects/info/alternates ]; then
    while IFS= read -r alt; do
      [ -n "$alt" ] || continue
      [ -d "$alt" ] || { corrupt_why="dead alternate $alt"; break; }
    done < .git/objects/info/alternates
  fi
  if [ -n "$corrupt_why" ]; then
    echo "::warning title=warm checkout::workspace .git is corrupt or partial (${corrupt_why}); clearing .git for a fresh atomic clone"
    rm -rf -- .git
  fi
fi
cold=0
git_work="$GITHUB_WORKSPACE"
if [ ! -d .git ]; then
  # Atomic cold clone/borrow: build and verify .git (borrow record, alternates, objects, HEAD^{tree}, .git/index)
  # in a sibling temp dir and move .git into place only once verified complete.
  cold=1
  stage="${GITHUB_WORKSPACE}.warm-init.$$"
  rm -rf -- "$stage"
  git init -q "$stage"
  git_work="$stage"
fi
git -C "$git_work" config gc.auto 0
if git -C "$git_work" remote get-url origin >/dev/null 2>&1; then
  git -C "$git_work" remote set-url origin "$REPO_URL"
else
  git -C "$git_work" remote add origin "$REPO_URL"
fi
slot_mib=$(( $(du -sk "$git_work/.git/objects/pack" 2>/dev/null | cut -f1 || echo 0) / 1024 ))
mirror_ok=""
if [ -d "$mirror/objects" ] && [ ! -L "$mirror/objects" ] && [ ! -L "$mirror" ] && [ -f "$mirror/HEAD" ] \
    && [ -f "$mirror/glaeda-verified" ] && [ ! -e "$mirror/glaeda-repair-pending" ] && [ ! -e "$mirror/shallow" ]; then
  mirror_ok=1
fi
write_borrow_record() {
  local dest_git="$1" ids dev ino birth=""
  if ids=$(stat -f '%d %i %B' "$mirror/objects" 2>/dev/null) && [[ "$ids" =~ ^[0-9]+\ [0-9]+\ [0-9]+(\.[0-9]+)?$ ]]; then
    read -r dev ino birth < <(printf '%s\n' "$ids")
    printf '{"objects": "%s", "dev": %s, "ino": %s, "birth": %s}\n' "$mirror/objects" "$dev" "$ino" "$birth" > "$dest_git/.glaeda-mirror-borrow.json.tmp"
  elif ids=$(stat -c '%d %i' "$mirror/objects" 2>/dev/null || stat -f '%d %i' "$mirror/objects" 2>/dev/null) && [[ "$ids" =~ ^[0-9]+\ [0-9]+$ ]]; then
    printf '{"objects": "%s", "dev": %s, "ino": %s}\n' "$mirror/objects" "${ids% *}" "${ids#* }" > "$dest_git/.glaeda-mirror-borrow.json.tmp"
  else
    return 1
  fi
  mv -f "$dest_git/.glaeda-mirror-borrow.json.tmp" "$dest_git/glaeda-mirror-borrow.json"
}
if [ -n "$mirror_ok" ] \
    && ! grep -qxF "$mirror/objects" "$git_work/.git/objects/info/alternates" 2>/dev/null \
    && write_borrow_record "$git_work/.git"; then
  mkdir -p "$git_work/.git/objects/info"
  echo "$mirror/objects" >> "$git_work/.git/objects/info/alternates"
  echo "cold slot: borrowing $mirror/objects (slot packs before the fetch: $slot_mib MiB)"
else
  echo "slot packs before the fetch: $slot_mib MiB; alternates: $(tr '\n' ' ' < "$git_work/.git/objects/info/alternates" 2>/dev/null || echo none)"
fi
if git -C "$git_work" rev-parse -q --verify HEAD >/dev/null 2>&1; then
  git -C "$git_work" update-ref refs/remotes/origin/nightly-warm-base HEAD
fi
in_mirror() { [ -n "$mirror_ok" ] && git --git-dir="$mirror" cat-file -e "$1^{commit}" 2>/dev/null; }
borrowed_mirror_has_build() {
  # The verified full mirror is already the slot's object store via alternates.
  # Do not start upload-pack just to negotiate objects we can read locally.
  # A checkout still materializes the requested tree and validates HEAD below.
  [ -n "$mirror_ok" ] && [ -f "$git_work/.git/glaeda-mirror-borrow.json" ] \
    && grep -qxF "$mirror/objects" "$git_work/.git/objects/info/alternates" 2>/dev/null \
    && GIT_NO_LAZY_FETCH=1 git -C "$git_work" cat-file -e "$BUILD_SHA^{commit}" 2>/dev/null \
    && GIT_NO_LAZY_FETCH=1 git -C "$git_work" cat-file -e "$BUILD_SHA^{tree}" 2>/dev/null
}
from_mirror() {
  local try
  if borrowed_mirror_has_build; then
    source=mirror
    echo "using borrowed mirror objects without a fetch"
    return 0
  fi
  for try in 1 2; do
    if git -C "$git_work" -c protocol.version=2 -c http.lowSpeedLimit=1 -c http.lowSpeedTime=60 fetch -q --no-tags --no-recurse-submodules "$mirror" "$BUILD_SHA" \
        && git -C "$git_work" cat-file -e "$BUILD_SHA^{commit}" 2>/dev/null \
        && git -C "$git_work" cat-file -e "$BUILD_SHA^{tree}" 2>/dev/null; then
      source=mirror
      return 0
    fi
    # If the mirror is already borrowed via alternates and holds the full commit+tree locally, a transient
    # mirror repack/lock race during local fetch still needs no network fetch.
    if grep -qxF "$mirror/objects" "$git_work/.git/objects/info/alternates" 2>/dev/null \
        && git -C "$git_work" cat-file -e "$BUILD_SHA^{commit}" 2>/dev/null \
        && git -C "$git_work" cat-file -e "$BUILD_SHA^{tree}" 2>/dev/null; then
      source=mirror
      return 0
    fi
    [ "$try" -lt 2 ] && sleep 2
  done
  return 1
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
# git_fetch_retry.py imports ci_process_tree from beside itself, so the helper goes to the same folder first.
git -C "$git_work" show "$WORKFLOW_SHA:scripts/ci/ci_process_tree.py" > "$RUNNER_TEMP/ci_process_tree.py" 2>/dev/null \
  || cp scripts/ci/ci_process_tree.py "$RUNNER_TEMP/" 2>/dev/null \
  || rm -f "$RUNNER_TEMP/ci_process_tree.py"
git -C "$git_work" show "$WORKFLOW_SHA:scripts/ci/git_fetch_retry.py" > "$fetch_retry" 2>/dev/null \
  || { [ -n "$mirror_ok" ] && git --git-dir="$mirror" show "$WORKFLOW_SHA:scripts/ci/git_fetch_retry.py" > "$fetch_retry" 2>/dev/null; } \
  || git -C "$git_work" show "$BUILD_SHA:scripts/ci/git_fetch_retry.py" > "$fetch_retry" 2>/dev/null \
  || cp scripts/ci/git_fetch_retry.py scripts/ci/ci_process_tree.py "$RUNNER_TEMP/" 2>/dev/null \
  || rm -f "$fetch_retry"
retry() {
  if [ -s "$fetch_retry" ]; then (cd "$git_work" && python3 "$fetch_retry" --tries 3 --timeout 600 --repo "$git_work" -- "$@")
  else
    echo "::warning title=warm checkout::git_fetch_retry.py unavailable; running git up to 3 times with the low-speed abort"
    local try
    for try in 1 2 3; do
      "$1" -C "$git_work" -c http.lowSpeedLimit=1 -c http.lowSpeedTime=60 "${@:2}" && return 0
      [ "$try" -lt 3 ] && sleep $((try * 30))
    done
    return 1
  fi
}
once() {
  if [ -s "$fetch_retry" ]; then (cd "$git_work" && python3 "$fetch_retry" --tries 1 --timeout 600 --repo "$git_work" -- "$@")
  else "$1" -C "$git_work" -c http.lowSpeedLimit=1 -c http.lowSpeedTime=60 "${@:2}"; fi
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
git -C "$git_work" cat-file -e "$BUILD_SHA^{commit}" && git -C "$git_work" cat-file -e "$BUILD_SHA^{tree}"
if [ "$cold" -eq 1 ]; then
  # Keep the index and HEAD in staging, but materialize files in the final
  # workspace. The old checkout wrote every file twice and deleted the first
  # copy. A failed checkout may leave partial files, never a promoted .git:
  # the next cold attempt can repair them with the same forced checkout.
  git --git-dir="$stage/.git" --work-tree="$GITHUB_WORKSPACE" \
    -c core.hooksPath=/dev/null checkout -q --force --detach "$BUILD_SHA"
  [ -f "$stage/.git/index" ] && git -C "$stage" cat-file -e 'HEAD^{tree}'
  mv "$stage/.git" "$GITHUB_WORKSPACE/.git"
  rm -rf -- "$stage"
  stage=""
  git_work="$GITHUB_WORKSPACE"
fi
git_dir="${GITHUB_WORKSPACE:?}/.git"
if [ "$cold" -eq 0 ]; then
  # git config --get-regexp matches case-sensitively against lowercased keys.
  if git config --local --get-regexp '^(core\.sparsecheckout|core\.sparsecheckoutcone|index\.sparse)$' >/dev/null 2>&1 \
      || [ -f "$git_dir/config.worktree" ]; then
    for key in core.sparseCheckout core.sparseCheckoutCone index.sparse; do
      git config --local --unset-all "$key" || true
      if [ -f "$git_dir/config.worktree" ]; then git config --file "$git_dir/config.worktree" --unset-all "$key" || true; fi
    done
  fi
  rm -f "${git_dir:?}/info/sparse-checkout"
  hidden=$(git ls-files -t | grep -c '^S ' || true)
  if [ "$hidden" -gt 0 ]; then
    echo "the kept clone was sparse ($hidden files out of the tree): checking out the whole tree"
    git ls-files -z | git update-index -z --no-skip-worktree --stdin
  fi
  git -c core.hooksPath=/dev/null checkout -q --force --detach "$BUILD_SHA"
fi
git update-ref refs/remotes/origin/nightly-warm-base "$BUILD_SHA"
chmod -R u+w .build/go-path 2>/dev/null || true
git clean -ffdxq -e /cmux-tui/target/ -e /Native/OptChat/optchat-chief/target/ -e /cmux-next-ios/rust/target/ -e /webviews/node_modules/ -e /.publish-tooling/
if [ "$cold" -eq 0 ]; then
  git reset -q --hard "$BUILD_SHA"
fi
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
configure_submodule_mirrors() {
  local n="$GIT_CONFIG_COUNT" m url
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
}
# Resident submodules already have their exact gitlinks. Avoid walking and
# querying every mirror for a URL map that the offline attempt never consumes.
sm_unmapped=$GIT_CONFIG_COUNT
started=$SECONDS
if GIT_CONFIG_COUNT=$sm_unmapped git -c protocol.https.allow=never -c http.lowSpeedLimit=1 -c http.lowSpeedTime=60 -c core.hooksPath=/dev/null submodule update --init --force --no-fetch --recursive \
    > "$RUNNER_TEMP/submodule-local.log" 2>&1; then
  echo "updated submodules from local objects in $((SECONDS - started)) s"
elif [ -n "${FETCH_TOKEN:-}" ]; then
  configure_submodule_mirrors
  retry git -c protocol.version=2 -c core.hooksPath=/dev/null submodule update --init --force --depth=1 --recursive
  echo "updated submodules from GitHub with the release App token in $((SECONDS - started)) s"
else
  echo "::error title=warm checkout::the submodules need a GitHub fetch and this job minted no release App token; refusing an anonymous fetch: $(tail -c 400 "$RUNNER_TEMP/submodule-local.log")"
  exit 1
fi
git submodule foreach -q --recursive 'git clean -ffdxq && git reset -q --hard && git config --local gc.auto 0'
packs=$(find .git/objects/pack -name '*.pack' | wc -l | tr -d ' ')
if [ "$packs" -gt 40 ]; then
  echo "$packs packs: repacking"
  git repack -a -d -l -q
fi
test "$(git rev-parse HEAD)" = "$BUILD_SHA"
test -f .git/index
git cat-file -e 'HEAD^{tree}'
git status --short | head -20
# The checkout put the build sha's pinned scripts/ci back over cmux-infra's (run 48388771012): lay it again.
relay="$(dirname "${BASH_SOURCE[0]}")/relay-infra-overlay.sh"
if [ -f "$relay" ]; then bash "$relay"; else echo "::warning title=infra overlay lost::relay-infra-overlay.sh is missing beside the warm checkout"; fi
