#!/usr/bin/env bash
# What: the nightly's build-source checkout on one host, two ways, same commit: unpack this run's pack
# (scripts/ci/nightly-source.sh unpack) against the mirror checkout (nightly-source.sh mirror), which
# borrows the host git mirror's objects. Prints one JSON line per arm and run, then diffs the two trees.
# Run: on a host with a ready cmux git mirror, `bash scripts/measure/nightly-source-unpack.sh [REF]`
# (REF defaults to nightly-next). Writes only under a fresh temp dir, removed on exit.
set -euo pipefail
here=$(cd "$(dirname "$0")/../ci" && pwd)
M=/var/lib/cmux-git/cmux.git
[ -d "$M" ] || M="${GLAEDA_GIT_MIRROR_DIR:-/Users/Shared/cmux-build-fleet/git}/cmux.git"
W=$(mktemp -d "${TMPDIR:-/tmp}/nightly-source-bench.XXXXXX")
trap 'rm -rf "$W"' EXIT
SHA=$(git -c safe.directory="$M" --git-dir="$M" rev-parse "refs/heads/${1:-nightly-next}^{commit}")
echo "host $(hostname -s) sha $SHA cores $(nproc 2>/dev/null || sysctl -n hw.ncpu)"
git clone -q --shared --no-checkout "$M" "$W/src"
(cd "$W/src" && GITHUB_WORKSPACE="$W/src" bash "$here/nightly-source.sh" pack "$SHA" "$W/pack") | tail -1
for i in 1 2; do
  rm -rf "$W/p" "$W/ws-pack" "$W/ws-mirror"
  cp -r "$W/pack" "$W/p"
  t=$SECONDS
  GITHUB_WORKSPACE="$W/ws-pack" bash "$W/p/unpack.sh" unpack "$SHA" "$W/p" >/dev/null
  echo "{\"run\":$i,\"arm\":\"pack\",\"s\":$((SECONDS - t))}"
  t=$SECONDS
  GITHUB_WORKSPACE="$W/ws-mirror" bash "$here/nightly-source.sh" mirror "$SHA" "$M" >/dev/null
  echo "{\"run\":$i,\"arm\":\"mirror\",\"s\":$((SECONDS - t)),\"dirty\":$(git -C "$W/ws-mirror" status --porcelain | wc -l | tr -d ' ')}"
done
diff -rq --no-dereference -x .git "$W/ws-pack" "$W/ws-mirror" && echo "trees identical"
