#!/usr/bin/env bash
# build-web-bundles.sh --from DIR installs bundles that were built elsewhere for the same
# source key (cmux-next.yml's Linux web-bundles job caches them by that key) and stamps them,
# so a Mac job that restores them skips the build. A tree missing a bundle is refused and the
# checkout is left alone. The inspector page is build output (RFD 0048): --from installs the
# prebuilt tree's page as it installs the bundles.
#
# The bundles are build output, not committed (41b907dce7b), so the test runs a copy of the
# script in a scratch repository with a synthetic prebuilt tree. It never touches this
# checkout's generated bundles or its .web-bundles.key.
set -euo pipefail
# shellcheck source=scripts/cmux-next/tests/lib/git-fixture.sh
source "$(dirname "${BASH_SOURCE[0]}")/../scripts/cmux-next/tests/lib/git-fixture.sh"  # turns off git's background maintenance in temp repos
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WORK="$(mktemp -d)"
git_fixture_trap_exit 'rm -rf "$WORK"'

REPO="$WORK/repo"
mkdir -p "$REPO/scripts/cmux-next"
cp "$ROOT/scripts/cmux-next/build-web-bundles.sh" "$ROOT/scripts/cmux-next/web-bundle-key.py" "$REPO/scripts/cmux-next/"
# The key reads the pin through the one shared reader, one folder up.
cp "$ROOT/scripts/webviews_bun_version.py" "$REPO/scripts/"
# The script sources the shared BUN_OPTIONS joiner before it parses its flags (#56054).
mkdir -p "$REPO/scripts/lib"
cp "$ROOT/scripts/lib/bun-options.sh" "$REPO/scripts/lib/"
SCRIPT="$REPO/scripts/cmux-next/build-web-bundles.sh"
# The source key reads the declared bun version from webviews/package.json (#27680).
mkdir -p "$REPO/webviews"
cp "$ROOT/webviews/package.json" "$REPO/webviews/package.json"
git -C "$REPO" init -q
# web-bundle-key.py reads the declared bun version from webviews/package.json.
mkdir -p "$REPO/webviews"
cp "$ROOT/webviews/package.json" "$REPO/webviews/"
git -C "$REPO" add webviews/package.json

PANE="Packages/macOS/CmuxNext/Sources/CmuxNextAgentPane/Resources/agent-pane"
PAGES="Packages/macOS/CmuxNext/Sources/CmuxNextPages/Resources/pages"
ACTIVITY="Packages/macOS/CmuxNext/Sources/CmuxNextAgentActivity/Resources/agent-activity"
APP="Resources/markdown-viewer/webviews-app"
INSPECTOR="Native/OptChat/optchat-chief/inspector"

# A stale inspector page from an earlier build, which --from must replace.
mkdir -p "$REPO/$INSPECTOR"
printf '<!doctype html><title>old inspector</title>\n' > "$REPO/$INSPECTOR/index.html"

# A commit keeps a GENERATED.md note in the pane, pages and activity directories, and the app
# bundles it; an --out-root build writes none, so --from must keep the checkout's.
for path in "$PANE" "$PAGES" "$ACTIVITY"; do
  mkdir -p "$REPO/$path"
  printf 'generated: %s\n' "$path" > "$REPO/$path/GENERATED.md"
  printf 'stale build output\n' > "$REPO/$path/stale.js"
done
git -C "$REPO" add -f "$PANE/GENERATED.md" "$PAGES/GENERATED.md" "$ACTIVITY/GENERATED.md"

# A prebuilt tree for this source key, as the Linux web-bundles job caches it, with the
# inspector page it generated.
for path in "$PANE" "$PAGES" "$ACTIVITY" "$APP"; do
  mkdir -p "$WORK/out/$path"
  printf '<!doctype html><title>%s</title>\n' "$path" > "$WORK/out/$path/index.html"
done
mkdir -p "$WORK/out/$INSPECTOR"
printf '<!doctype html><title>generated inspector</title>\n' > "$WORK/out/$INSPECTOR/index.html"

"$SCRIPT" --from "$WORK/out" > "$WORK/log" 2>&1 || { cat "$WORK/log"; echo "FAIL: --from must install a complete prebuilt tree"; exit 1; }
"$SCRIPT" --verify > /dev/null 2>&1 || { echo "FAIL: after --from the bundles must be current without a build"; exit 1; }
for path in "$PANE" "$PAGES" "$ACTIVITY" "$APP"; do
  diff -r -x GENERATED.md "$WORK/out/$path" "$REPO/$path" > /dev/null || { echo "FAIL: --from did not install $path as built"; exit 1; }
done
cmp -s "$WORK/out/$INSPECTOR/index.html" "$REPO/$INSPECTOR/index.html" || { echo "FAIL: --from must install the prebuilt inspector page"; exit 1; }
for path in "$PANE" "$PAGES" "$ACTIVITY"; do
  grep -qx "generated: $path" "$REPO/$path/GENERATED.md" || { echo "FAIL: --from must keep the committed $path/GENERATED.md"; exit 1; }
  [ ! -e "$REPO/$path/stale.js" ] || { echo "FAIL: --from must drop build output the prebuilt tree does not hold ($path/stale.js)"; exit 1; }
done

# Exercise the nightly producer and the real installer together: a handoff must
# include every file --from needs, including the generated inspector page.
mkdir -p "$REPO/scripts/ci"
cp "$ROOT/scripts/ci/nightly_inputs.py" "$REPO/scripts/ci/"
git -C "$REPO" add scripts
git -C "$REPO" -c core.hooksPath=/dev/null -c user.name=Test -c user.email=test@example.invalid commit -qm fixture
key="$(python3 "$REPO/scripts/cmux-next/web-bundle-key.py" "$REPO" --source)"
python3 "$REPO/scripts/ci/nightly_inputs.py" pack-web "$WORK/handoff" --source-key "$key"
python3 "$REPO/scripts/ci/nightly_inputs.py" install-web "$WORK/handoff"
"$SCRIPT" --verify
# A changed source must miss instead of installing yesterday's bundles.
printf '\n# changed input\n' >> "$REPO/scripts/cmux-next/build-web-bundles.sh"
status=0
python3 "$REPO/scripts/ci/nightly_inputs.py" install-web "$WORK/handoff" || status=$?
[ "$status" = 3 ] || { echo "FAIL: changed inputs must refuse a handoff"; exit 1; }
git -C "$REPO" checkout -- scripts/cmux-next/build-web-bundles.sh

rm -rf "$WORK/out/$PAGES"
rm -f "$REPO/.web-bundles.key"
if "$SCRIPT" --from "$WORK/out" > "$WORK/log" 2>&1; then
  echo "FAIL: --from must refuse a tree that is missing a bundle"; exit 1
fi
[ -f "$REPO/$PAGES/index.html" ] || { echo "FAIL: a refused --from must leave the checkout's bundles alone"; exit 1; }
[ ! -f "$REPO/.web-bundles.key" ] || { echo "FAIL: a refused --from must not stamp the bundles current"; exit 1; }

# A copy that fails after the checkout's build output was cleared must still leave the
# committed notes in place, so the fallback build ships them. The failure is a directory in
# the prebuilt tree where the checkout tracks a file: cp cannot replace a file with a
# directory, for root too (unlike an unreadable file).
cp -R "$WORK/out" "$WORK/conflict"
mkdir -p "$WORK/conflict/$PAGES/conflict"
printf 'x\n' > "$WORK/conflict/$PAGES/conflict/inner.js"
printf 'tracked file\n' > "$REPO/$PAGES/conflict"
git -C "$REPO" add -f "$PAGES/conflict"
rm -f "$REPO/.web-bundles.key"
if "$SCRIPT" --from "$WORK/conflict" > "$WORK/log" 2>&1; then
  echo "FAIL: --from must fail when the prebuilt tree cannot be copied"; exit 1
fi
for path in "$PANE" "$PAGES" "$ACTIVITY"; do
  grep -qx "generated: $path" "$REPO/$path/GENERATED.md" || { echo "FAIL: a failed copy must keep the committed $path/GENERATED.md"; exit 1; }
done
[ ! -f "$REPO/.web-bundles.key" ] || { echo "FAIL: a failed copy must not stamp the bundles current"; exit 1; }

echo "PASS: build-web-bundles.sh --from installs and stamps a prebuilt tree, installs its inspector page, refuses an incomplete one, and keeps committed files"
