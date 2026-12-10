#!/usr/bin/env bash
# CPU a git-cache Full consolidation takes, git's default delta threads against the cap the
# git-cache passes (`pack.threads` = cores/4, 1 to 4; mirror.rs `repack_threads`).
# First builds and tests the cmux-git-cache crate (cargo test), then makes a bare mirror of URL
# holding the repository twice (a refetched clone's pack beside the first: what makes
# `consolidation()` pick Full) and runs the git-cache's own Full repack command on a fresh copy of
# it, alternating default/capped, N times each. Per run: wall s, CPU s (user+sys of git and its
# children), mean cores busy (CPU/wall), and the resulting pack MiB.
#   scripts/measure/git-cache-repack-cpu.sh [URL] [--n 3] [--no-test]
#   cmux-ci run --script scripts/measure/git-cache-repack-cpu.sh --ref SHA --repo manaflow-ai/cmux \
#     --class exclusive --measurement
set -uo pipefail
URL=https://github.com/git/git; N=3; TEST=1
while [ $# -gt 0 ]; do case $1 in
  --n) N=$2; shift 2;; --no-test) TEST=0; shift;; -*) echo "unknown flag $1" >&2; exit 2;; *) URL=$1; shift;; esac; done
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
if [ "$TEST" = 1 ]; then
  echo "== cargo test -p cmux-git-cache"
  (cd "$ROOT/cmux-tui" && cargo test -q -p cmux-git-cache 2>&1 | tail -15); rc=${PIPESTATUS[0]}
  echo "cargo test exit=$rc"; [ "$rc" = 0 ] || exit 1
fi
T=$(mktemp -d "${TMPDIR:-/tmp}/git-cache-repack.XXXXXX"); trap 'rm -rf -- "$T"' EXIT
CORES=$(getconf _NPROCESSORS_ONLN 2>/dev/null || sysctl -n hw.ncpu)
CAP=$(( CORES / 4 )); [ "$CAP" -lt 1 ] && CAP=1; [ "$CAP" -gt 4 ] && CAP=4
echo "host cores=$CORES cap pack.threads=$CAP url=$URL n=$N git=$(git --version)"
git clone -q --bare "$URL" "$T/a.git" || exit 2
git clone -q --bare "$URL" "$T/b.git" || exit 2
cp "$T"/b.git/objects/pack/pack-* "$T/a.git/objects/pack/" 2>/dev/null
# the second clone's pack has the same name when git writes the same bytes; force a distinct one
if [ "$(ls "$T"/a.git/objects/pack/*.pack | wc -l)" -lt 2 ]; then
  (cd "$T/b.git" && git repack -q -a -d -f --window=10 >/dev/null 2>&1)
  cp "$T"/b.git/objects/pack/pack-* "$T/a.git/objects/pack/"
fi
echo "template: $(ls "$T"/a.git/objects/pack/*.pack | wc -l | tr -d ' ') packs, $(du -sm "$T/a.git/objects/pack" | cut -f1) MiB"
run() { # run MODE: one Full repack of a fresh copy, the git-cache's command line at nice 19
  rm -rf "$T/r.git"; cp -R "$T/a.git" "$T/r.git"
  local extra=(); [ "$1" = capped ] && extra=(-c "pack.threads=$CAP")
  python3 - "$1" "$T/r.git" "${extra[@]}" <<'PY'
import os, resource, subprocess, sys, time
mode, d, extra = sys.argv[1], sys.argv[2], sys.argv[3:]
t0 = time.monotonic()
subprocess.run(["nice", "-n", "19", "git", *extra, "-C", d, "repack", "-a", "-d", "-q", "--write-bitmap-index"], check=True)
wall = time.monotonic() - t0
ru = resource.getrusage(resource.RUSAGE_CHILDREN)
cpu = ru.ru_utime + ru.ru_stime
mib = sum(os.path.getsize(os.path.join(d, "objects/pack", f)) for f in os.listdir(os.path.join(d, "objects/pack")) if f.endswith(".pack")) >> 20
print(f"{mode:8s} wall_s={wall:.1f} cpu_s={cpu:.1f} cores_busy={cpu / wall:.2f} pack_mib={mib}", flush=True)
PY
}
for i in $(seq "$N"); do run default || exit 1; run capped || exit 1; done
