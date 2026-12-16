#!/usr/bin/env bash
# Proof media for a webviews change, before and after, from one fleet job: a test/proof/*.proof.test.ts (a
# browser harness that writes video, stills and per-frame JSON to CMUX_PROOF_OUT) runs on this checkout (after)
# and on this checkout with the change taken back (before), each labelled on screen, into artifacts/proof/.
# Leo, 2026-12-16: "I can't tell if you actually did anything you need to be able to set up loading/loaded states
# with history". A `cmux-ci test` job has only the head commit, so the before arm is the head plus the reverse of
# the change, given as a patch (composer-typing-ab.sh's way; the patch must not touch package.json):
#   git diff HEAD BASE -- webviews/src > /tmp/rev.patch
#   P=$(base64 -w0 /tmp/rev.patch); cmux-ci test --setup webviews --artifact artifacts/proof -- bash -c \
#     'echo "$0" | base64 -d > /tmp/rev.patch; scripts/measure/webviews-proof-ab.sh /tmp/rev.patch \
#        test/proof/relaunch-rail.proof.test.ts "before: feat-cmux-next" "after: #82768"' "$P"
set -euo pipefail
patch="${1:?usage: webviews-proof-ab.sh REVERSE_PATCH TEST [BEFORE_LABEL] [AFTER_LABEL]}"
test_file="${2:?usage: webviews-proof-ab.sh REVERSE_PATCH TEST [BEFORE_LABEL] [AFTER_LABEL]}"
before_label="${3:-BEFORE}"
after_label="${4:-AFTER}"
root="$(git rev-parse --show-toplevel)"
# A fleet job hands back only what lands in $FAST_CHECKS_OUT (cmux-ci test --artifact DIR).
out="${FAST_CHECKS_OUT:-$root/artifacts/proof}"
mkdir -p "$out"
base="$(mktemp -d)/base"
trap 'git -C "$root" worktree remove --force "$base" >/dev/null 2>&1 || true' EXIT
git -C "$root" worktree add -q --detach "$base" HEAD
git -C "$base" apply "$patch"
git -C "$base" diff --stat
ln -s "$root/webviews/node_modules" "$base/webviews/node_modules"
(cd "$base/webviews" && bun scripts/pages/gen-strings.mjs >/dev/null)
cd "$root/webviews"
./node_modules/.bin/playwright install chromium webkit ffmpeg >/dev/null 2>&1 || ./node_modules/.bin/playwright install chromium webkit
status=0
# The before arm is expected to show the bug (a judge that fails there is the point): the verdict is the after arm.
(cd "$base/webviews" && CMUX_BROWSER_TESTS=1 CMUX_PROOF_OUT="$out/before" CMUX_PROOF_BUILD="$before_label" \
  bun test "./$test_file") || echo "webviews-proof-ab: the before arm failed (expected when it shows the bug)"
CMUX_BROWSER_TESTS=1 CMUX_PROOF_OUT="$out/after" CMUX_PROOF_BUILD="$after_label" \
  bun test "./$test_file" || status=1
ls -laR "$out"
exit "$status"
