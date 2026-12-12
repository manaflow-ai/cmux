#!/bin/bash
# git-cache-repack-rss.sh: peak RSS and wall time of the git-cache server's geometric roll-up
# (cmux-tui/crates/cmux-git-cache/src/mirror.rs `consolidate`), unbounded (before) against the
# bounds every repack now gets (`quiet::Host::repack_bounds`: up to 4 threads, pack.windowMemory=64m,
# core.packedGitLimit=128m, core.packedGitWindowSize=16m, pack.deltaCacheSize=32m), on the same copy of the same mirror, under nice 19 as the server runs it.
# The mirror is split into equal packs first, so the roll-up rewrites all of them.
#   Run: scripts/measure/git-cache-repack-rss.sh FULL_BARE_MIRROR [RUNS] [PACK_SIZE]
#   (macOS: peak RSS from /usr/bin/time -l; a full, not partial, bare clone)
set -u
SRC=${1:?full bare mirror}; RUNS=${2:-2}; SPLIT=${3:-24m}
W=$(mktemp -d "${TMPDIR:-/tmp}/git-cache-repack-rss.XXXXXX")
nice -n 19 git clone -q --mirror --no-local "$SRC" "$W/base.git" || exit 1
nice -n 19 git -C "$W/base.git" repack -a -d -q --max-pack-size="$SPLIT" || exit 1
echo "packs before the roll-up: $(ls "$W"/base.git/objects/pack/*.pack | wc -l | tr -d ' ')"
run() { # label, then -c arguments
  rm -rf "$W/try.git"; cp -c -R "$W/base.git" "$W/try.git" 2>/dev/null || cp -R "$W/base.git" "$W/try.git"
  /usr/bin/time -l nice -n 19 env GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 \
    git -C "$W/try.git" "${@:2}" repack -d -q --geometric=2 2> "$W/$1.time"
  echo "$1: exit $? peak_rss_mib $(awk '/maximum resident/{printf "%d", $1/1048576}' "$W/$1.time")" \
    "real_s $(awk '/real/{print $1; exit}' "$W/$1.time") packs_after $(ls "$W"/try.git/objects/pack/*.pack | wc -l | tr -d ' ')"
}
for _ in $(seq "$RUNS"); do
  run before
  run after -c pack.threads=4 -c pack.windowMemory=64m -c core.packedGitLimit=128m -c core.packedGitWindowSize=16m -c pack.deltaCacheSize=32m
done
rm -rf "$W"
