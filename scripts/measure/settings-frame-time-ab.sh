#!/usr/bin/env bash
# Settings frame time (webviews/bench/settings-frame-time.bench.ts: every category switch, section
# scrolls and toggles, idle and under host load, at CPU 4x), this pull request's head against its own
# base, interleaved on one runner (workers differ by up to 1.5x, so arms from two jobs do not
# compare). A `cmux-ci test` job has only the head commit, so the base arm is the head plus the
# reverse of the change, given as a patch (as composer-typing-ab.sh):
#   git diff HEAD BASE -- webviews/src > /tmp/rev.patch
#   P=$(base64 -w0 /tmp/rev.patch); cmux-ci test --setup webviews --route fleet --not-tests -- bash -c \
#     'echo "$0" | base64 -d > /tmp/rev.patch; scripts/measure/settings-frame-time-ab.sh /tmp/rev.patch' "$P"
# RUNS=N (default 3) runs of each arm, head first. Environment the bench reads (CPU, LOAD, SECTIONS,
# FRAMES, ROUNDS) passes through. Each bench line comes out as `settings-frame-time arm=head|base run=N ...`.
# The base arm shares this checkout's node_modules (the patch must not touch package.json).
set -euo pipefail
patch="${1:?usage: settings-frame-time-ab.sh REVERSE_PATCH}"
runs="${RUNS:-3}"
root="$(git rev-parse --show-toplevel)"
base="$(mktemp -d)/base"
trap 'git -C "$root" worktree remove --force "$base" >/dev/null 2>&1 || true' EXIT
git -C "$root" worktree add -q --detach "$base" HEAD
git -C "$base" apply "$patch"
git -C "$base" diff --stat
ln -s "$root/webviews/node_modules" "$base/webviews/node_modules"
# Both arms' generated strings (a fresh job slot has neither).
for dir in "$root/webviews" "$base/webviews"; do (cd "$dir" && bun scripts/pages/gen-strings.mjs >/dev/null); done
line="$(cd "$root/webviews" && "$root/scripts/ci/ensure-system-chrome.sh" | grep -m1 '^CMUX_CHROME_HEADLESS_SHELL=')"
export "${line:?ensure-system-chrome.sh printed no CMUX_CHROME_HEADLESS_SHELL}"
uptime
for run in $(seq "$runs"); do
  for arm in head base; do
    dir="$root/webviews"
    [[ "$arm" == base ]] && dir="$base/webviews"
    out="$(mktemp)"
    if ! (cd "$dir" && bun bench/settings-frame-time.bench.ts) > "$out" 2>&1; then
      echo "settings-frame-time-ab: the $arm arm's run $run failed; its last lines:" >&2
      grep -n -i -B2 -A8 "error" "$out" | head -60 >&2
      exit 1
    fi
    sed -n "s/^settings-frame-time /settings-frame-time arm=$arm run=$run /p" "$out"
  done
done
uptime
