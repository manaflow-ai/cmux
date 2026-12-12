#!/usr/bin/env bash
# A web bundle build never modifies tracked sources (cx-t3e5): a fleet or
# nx-remote build that rewrote one would ship a source that no commit holds.
# Everything it writes is build output, ignored by git: the strings tables
# (webviews/src/**/generated/, since #21946) and the Chief memory inspector
# page (Native/OptChat/optchat-chief/inspector/index.html, since RFD 0048; it
# was committed before, and a stale copy turned every pull request red).
# The case runs a build with no stamp (a cache miss) in a scratch worktree of
# HEAD (with this checkout's build scripts copied in) and checks the exit code,
# the strings tables, the inspector page and `git status --porcelain`.
# Needs the pinned bun and node 22.18+ (the fleet hosts and the web bundles CI
# job have both).
set -euo pipefail
# shellcheck source=scripts/cmux-next/tests/lib/git-fixture.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/git-fixture.sh"  # turns off git's background maintenance in temp repos
ROOT=$(cd "$(dirname "$0")/../../.." && pwd)
TMP=$(mktemp -d)
src="$TMP/src"
cleanup() { git -C "$ROOT" worktree remove --force "$src" >/dev/null 2>&1 || true; rm -rf "$TMP"; }
git_fixture_trap_exit cleanup
fail() { printf '%s\n' "$@" >&2; exit 1; }
git_q() { git -c user.name=t -c user.email=t@example.com -c core.hooksPath=/dev/null "$@" >/dev/null 2>&1; }

git_q -C "$ROOT" worktree add --detach "$src" HEAD || fail "cannot add a scratch worktree of HEAD"
# The scripts under test come from this checkout, committed or not.
for f in scripts/cmux-next/build-web-bundles.sh scripts/cmux-next/build-pages-web.sh \
  scripts/cmux-next/build-optchat-inspector-web.sh scripts/cmux-next/web-bundle-key.py \
  scripts/check-webviews-bun-version.sh scripts/webviews_bun_version.py \
  webviews/scripts/pages/gen-strings.mjs .gitignore; do
  cp "$ROOT/$f" "$src/$f"
done
# Untrack the tables the way this checkout does (a no-op once HEAD has #21946).
git -C "$src" ls-files -z -- ':(glob)webviews/src/**/generated/strings.json' \
  webviews/src/pages/home-channels/generated/pane-strings.json \
  webviews/src/pages/diff/generated/locales webviews/src/pages/diff/generated/localeLoaders.ts \
  | git -C "$src" rm -q --cached --pathspec-from-file=- --pathspec-file-nul >/dev/null 2>&1 || true
git_q -C "$src" add -A
git_q -C "$src" commit --allow-empty -m "scripts under test"
base=$(git -C "$src" rev-parse HEAD)

STRINGS=webviews/src/pages/cloud/generated/strings.json
INSPECTOR=Native/OptChat/optchat-chief/inspector/index.html

# A checkout of $base with no build output in it.
fresh_checkout() {
  git_q -C "$src" checkout --force --detach "$base"
  git_q -C "$src" clean -ffdx -e webviews/node_modules
  [[ ! -e "$src/$STRINGS" ]] || fail "fixture: $STRINGS is still in the scratch tree"
  [[ ! -e "$src/$INSPECTOR" ]] || fail "fixture: $INSPECTOR is still in the scratch tree"
}

fresh_checkout
[[ ! -e "$src/.web-bundles.key" ]] || fail "the scratch tree has a stamp; the case would not be a cache miss"
log="$TMP/bundles.log"
(cd "$src" && env CMUX_WEB_BUNDLES_TOOLS_OPTIONAL=0 ./scripts/cmux-next/build-web-bundles.sh) >"$log" 2>&1 \
  || fail "the web bundle build failed" "$(tail -20 "$log")"
dirty=$(git -C "$src" status --porcelain --untracked-files=no)
[[ -z "$dirty" ]] || fail "the build modified tracked files:" "$dirty"
(cd "$src/webviews" && node scripts/pages/gen-strings.mjs --check) || fail "the build did not write fresh strings tables"
git -C "$src" check-ignore -q "$STRINGS" || fail "$STRINGS is not ignored"
[[ -s "$src/$INSPECTOR" ]] || fail "the build did not write $INSPECTOR"
git -C "$src" check-ignore -q "$INSPECTOR" || fail "$INSPECTOR is not ignored"
! git -C "$src" ls-files --error-unmatch "$INSPECTOR" >/dev/null 2>&1 || fail "$INSPECTOR is committed; it is build output (RFD 0048)"


echo "web-bundles-readonly-sources: ok"
