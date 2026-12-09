#!/usr/bin/env bash
# Shift-Return growth under load, before against after on one host: the frames the composer's growth drops
# while the page's main thread is busy (webviews/test/composer-shift-enter-load.test.ts, which prints
# SHIFT-ENTER-DROPPED: the dropped frames the presses add per run, median, p90, load1, cores). The two arms
# run interleaved, base then head each round, so both see the same host and load (RFD 0262's one harness;
# `load` before each round). Each arm prints its webviews tree (ARM-TREE) so the base arm can be checked
# against `git rev-parse BASE:webviews`.
#   On an exclusive worker (once this script is on feat-cmux-next: the measurement list runs an unlisted
#   scripts/measure script only at a feat-cmux-next or main commit, interaction-latency-linux.sh):
#     cmux-ci run --class exclusive --measurement --os linux --label measure \
#       --script scripts/measure/composer-shift-enter-frames.sh --ref HEAD_SHA --arg=base=BASE_SHA [--arg=rounds=5] [--arg=runs=2] [--arg=turns=1000]
#   In a pool job, at any commit (the base arm is the head plus the reverse of the change, as
#   scripts/measure/composer-typing-ab.sh does; the job's --setup playwright gives bun and the browsers):
#     git diff HEAD BASE -- webviews > /tmp/rev.patch; P=$(base64 -w0 /tmp/rev.patch)
#     cmux-ci test --setup playwright --timeout 7200 -- bash -c \
#       'echo "$0" | base64 -d > /tmp/rev.patch; scripts/measure/composer-shift-enter-frames.sh patch=/tmp/rev.patch' "$P"
# rounds: rounds of the two arms (default 5); runs: harness runs per arm per round (SHIFT_ENTER_RUNS, default 2);
# turns: the seeded chat's turns (SHIFT_ENTER_TURNS, default 60; 1000 for a long session, RFD 0262's duress).
# Both arms run the head's harness (copied into the base arm after its tree is printed): one harness.
# The harness's budget reds the base on purpose: an arm's exit is printed (AB ... exit=N), not fatal.
set -euo pipefail
patch="" base_sha="" rounds=5 runs=2 turns=60
for arg in "$@"; do
  case "$arg" in
    patch=*) patch="${arg#patch=}" ;;
    base=*) base_sha="${arg#base=}" ;;
    rounds=*) rounds="${arg#rounds=}" ;;
    runs=*) runs="${arg#runs=}" ;;
    turns=*) turns="${arg#turns=}" ;;
    *) echo "composer-shift-enter-frames.sh: unknown argument $arg" >&2; exit 2 ;;
  esac
done
if [ -z "$patch" ] && ! [[ "$base_sha" =~ ^[0-9a-f]{40}$ ]]; then
  echo "usage: composer-shift-enter-frames.sh patch=REVERSE_PATCH | base=SHA40 [rounds=N] [runs=N] [turns=N]" >&2; exit 2
fi
root="$(git rev-parse --show-toplevel)"
cd "$root"
work="$(mktemp -d)"
base="$work/base"
trap 'git -C "$root" worktree remove --force "$base" >/dev/null 2>&1 || true; rm -rf "$work"' EXIT
echo "composer-shift-enter-frames.sh: $(hostname) nproc=$(nproc) load $(cut -d' ' -f1-3 /proc/loadavg)"

if [ -n "$base_sha" ]; then
  # A bare exclusive worker: the pinned bun, the webviews packages and the browsers, as
  # interaction-latency-linux.sh sets them up.
  cache="${CMUX_CI_CACHE_DIR:-$HOME/.cache/cmux-ci}"
  tools="$cache/tools"
  bun_pin="$(python3 -I scripts/webviews_bun_version.py webviews/package.json)"
  if [ "$(bun --version 2>/dev/null || true)" != "$bun_pin" ]; then
    if [ ! -x "$tools/bun-$bun_pin/bin/bun" ]; then
      mkdir -p "$tools"
      curl -fsSL https://bun.sh/install | BUN_INSTALL="$tools/bun-$bun_pin" bash -s "bun-v$bun_pin"
    fi
    export PATH="$tools/bun-$bun_pin/bin:$PATH"
  fi
  (cd webviews && bash ../scripts/ci/bun-install.sh --frozen-lockfile)
  if ! command -v node >/dev/null 2>&1; then
    mkdir -p "$work/node-bin"
    ln -s "$(command -v bun)" "$work/node-bin/node"
    export PATH="$work/node-bin:$PATH"
  fi
  playwright_version="$(python3 -I -c 'import json; print(json.load(open("webviews/package.json"))["devDependencies"]["playwright"])')"
  export PLAYWRIGHT_BROWSERS_PATH="$cache/playwright-$playwright_version"
  (cd webviews && ./node_modules/.bin/playwright install --with-deps webkit chromium)
  chrome_out="$(cd webviews && "$root/scripts/ci/ensure-system-chrome.sh")"
  printf '%s\n' "$chrome_out"
  shell_line="$(printf '%s\n' "$chrome_out" | grep '^CMUX_CHROME_HEADLESS_SHELL=' | tail -1 || true)"
  [ -z "$shell_line" ] || export "${shell_line?}"
  git cat-file -e "$base_sha^{commit}" 2>/dev/null || git fetch -q origin "$base_sha"
  git worktree add -q --detach "$base" "$base_sha"
else
  git worktree add -q --detach "$base" HEAD
  git -C "$base" apply "$patch"
fi
git -C "$base" diff --stat HEAD
ln -s "$root/webviews/node_modules" "$base/webviews/node_modules"
arm_tree() { git -C "$1" add -A webviews >/dev/null 2>&1; git -C "$1" write-tree --prefix=webviews/; }
echo "ARM-TREE base $(arm_tree "$base")"
echo "ARM-TREE head $(git rev-parse HEAD:webviews)"
cp "$root/webviews/test/composer-shift-enter-load.test.ts" "$base/webviews/test/composer-shift-enter-load.test.ts"

arm() {
  local side="$1" dir="$2" round="$3" code=0 log="$work/$1-$3.log"
  echo "AB round=$round side=$side load $(cut -d' ' -f1-3 /proc/loadavg)"
  (cd "$dir/webviews" && CMUX_BROWSER_TESTS=1 SHIFT_ENTER_RUNS="$runs" SHIFT_ENTER_TURNS="$turns" \
    bun test ./test/composer-shift-enter-load.test.ts) >"$log" 2>&1 || code=$?
  grep -E "SHIFT-ENTER-DROPPED|SHIFT-ENTER-COST" "$log" | sed "s/^/AB $side r$round /" || true
  echo "AB round=$round side=$side exit=$code"
}
for round in $(seq 1 "$rounds"); do
  arm base "$base" "$round"
  arm head "$root" "$round"
done
