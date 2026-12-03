#!/usr/bin/env bash
# cmux-next.yml path_route: "Pool mirror: Checkout".
# Moved out of the workflow to keep cmux-next.yml under its size budget (tests/test_ci_workflow_file_size.py);
# the step's env: still sets every input, and the step runs it with `bash -e` as GitHub's default `bash -e {0}`
# ran the inline block.
set -euo pipefail
mirror=/var/lib/cmux-git/cmux.git/objects
[[ -d "$mirror" ]] || { echo "::error::no git mirror at $mirror on this pool VM"; exit 1; }
# Why: 2026-11-29-path-route-workspace.md
ws=$GITHUB_WORKSPACE; stash="$(dirname "$ws")/.pool-ws"
key=$(printf '%s' "${SPARSE:-}" | sha1sum | cut -c1-16)
have=$(cat "$ws/.git/cmux-pool-key" 2>/dev/null || true)
if [[ "$have" != "$key" ]] && { [[ "$have" =~ ^[0-9a-f]{16}$ ]] || [[ -d "$stash/$key" ]]; }; then
  mkdir -p "$stash"; cd "$stash"
  if [[ "$have" =~ ^[0-9a-f]{16}$ ]]; then rm -rf "${stash:?}/$have"; mv "$ws" "$stash/$have"; touch "$stash/$have"; else rm -rf "$ws"; fi
  if [[ -d "$stash/$key" ]]; then mv "$stash/$key" "$ws"; else mkdir -p "$ws"; fi
  ls -1t "$stash" | tail -n +5 | while read -r old; do rm -rf "${stash:?}/$old"; done
fi
cd "$GITHUB_WORKSPACE"
reuse=fresh
if [[ -d .git && "$(cat .git/objects/info/alternates 2>/dev/null)" == "$mirror" ]] \
  && [[ -z "$(git config --get remote.origin.promisor || true)$(git config --get extensions.partialclone || true)$(git config --get remote.origin.partialclonefilter || true)" ]] \
  && [[ "$(git config --get remote.origin.url || true)" == "https://github.com/$GITHUB_REPOSITORY" ]] \
  && git rev-parse -q --verify HEAD >/dev/null 2>&1; then
  reuse=reused
  if ! git reset -q --hard || ! git clean -ffdxq; then reuse=fresh; fi
  # Why: 2026-11-29-at-land-2.md
  git config --unset-all extensions.worktreeConfig || true
fi
if [[ $reuse == fresh ]]; then
  find . -mindepth 1 -maxdepth 1 -exec rm -rf {} +
  git init -q .
  echo "$mirror" > .git/objects/info/alternates
  git config gc.auto 0
  git remote add origin "https://github.com/$GITHUB_REPOSITORY"
fi
auth=$(printf 'x-access-token:%s' "$TOKEN" | base64 -w0)
for try in 1 2 3; do
  if GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=http.https://github.com/.extraheader GIT_CONFIG_VALUE_0="AUTHORIZATION: basic $auth" \
    timeout 150 git -c http.lowSpeedLimit=1 -c http.lowSpeedTime=60 fetch --no-tags --no-recurse-submodules --depth=2 origin "+$SHA:refs/remotes/origin/checkout"; then break; fi
  [[ $try -lt 3 ]] || { echo "::error::merge ref fetch failed on all 3 tries (150 s each) on runner ${RUNNER_NAME:-unknown}"; exit 1; }
  echo "::warning::merge ref fetch failed on try $try of 3, trying again"; sleep $((try == 1 ? 5 : 15))
done
git config core.sparseCheckout true
{ printf '%s\n' "$SPARSE"; git show "$SHA:scripts/ci/path-route-sparse-checkout.txt" 2>/dev/null || true; } > .git/info/sparse-checkout
git checkout -q -f --detach "$SHA"
# Why: 2026-11-29-sparse-may-be-empty.md
if [[ $reuse == reused ]]; then if [[ -n "${SPARSE//[[:space:]]/}" ]]; then git sparse-checkout reapply; else git sparse-checkout disable; fi; fi
[[ -z "${key:-}" ]] || echo "$key" > .git/cmux-pool-key
echo "checked out $(git rev-parse HEAD) from the pool mirror workspace=$reuse sparse_key=${key:-}"
