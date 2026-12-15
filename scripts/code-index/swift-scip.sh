#!/usr/bin/env bash
# The commit's Swift SCIP index, from the index store a DerivedData already holds, saved to R2.
#   scripts/code-index/swift-scip.sh DERIVED_DATA REVISION
# Xcode writes Index.noindex/DataStore while it compiles (index-while-building), so this costs no compile: it reads
# the store (scripts/code-index/swift_scip.py) and uploads one small archive. The live-code seed job calls it on its
# full app build of each feat-cmux-next window, before the seed's prune drops the store (scripts/live-code/seed.sh).
#
# Where readers find it (the NEXT cache bucket, public, no key; scripts/ci/r2-cache.sh's layout):
#   https://ci-cache-next.cmux.com/v1/code-index/objects/cmux-swift-scip-<sha>.tar.zst  swift.scip.gz + meta.json
#   https://ci-cache-next.cmux.com/v1/code-index/latest/cmux-swift-scip-               the newest key
# `CI_CACHE_R2_NAMESPACE=code-index scripts/ci/r2-cache.sh restore DIR cmux-swift-scip-<sha> cmux-swift-scip-`
# fetches the commit's, or the newest. Without bucket credentials the index stays in CMUX_CODE_INDEX_OUT.
# Exit 0 when the index was written (saved or not), 1 when it could not be.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/../.."
dd="${1:?usage: swift-scip.sh DERIVED_DATA REVISION}"
rev="$(git rev-parse "${2:?usage: swift-scip.sh DERIVED_DATA REVISION}")"
store="$dd/Index.noindex/DataStore"
if [[ ! -d "$store" ]]; then
  echo "code-index swift: $dd has no index store (Index.noindex/DataStore); nothing indexed"
  exit 1
fi
out="${CMUX_CODE_INDEX_OUT:-${TMPDIR:-/tmp}/cmux-code-index-swift}/$rev"
rm -rf "$out"; mkdir -p "$out"
start=$SECONDS
python3 -I scripts/code-index/swift_scip.py "$store" "$PWD" "$out/swift.scip.gz" --meta "$out/meta.json"
convert_s=$((SECONDS - start))
python3 -I - "$out/meta.json" "$rev" "$convert_s" "$(du -sk "$store" | cut -f1)" <<'PY'
import json, sys, time
path, rev, seconds, store_kib = sys.argv[1], sys.argv[2], int(sys.argv[3]), int(sys.argv[4])
meta = json.load(open(path))
meta.update({"repo": "manaflow-ai/cmux", "sha": rev, "wall_seconds": seconds, "index_store_bytes": store_kib * 1024,
             "written_at": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()), "format": "scip", "language": "swift"})
json.dump(meta, open(path, "w"), indent=1, sort_keys=True)
PY
if [[ -z "${AWS_ACCESS_KEY_ID:-}" || -z "${CI_CACHE_R2_ENDPOINT:-}" ]]; then
  echo "code-index swift: $rev indexed in ${convert_s} s, kept in $out (no bucket credentials)"
  exit 0
fi
start=$SECONDS
# Its own log: the seed step fails on r2-cache's "not saved" lines, and a missing index must never fail a seed.
if CI_CACHE_R2_NAMESPACE=code-index bash scripts/ci/r2-cache.sh save "$out" "cmux-swift-scip-$rev" >"$out.save.log" 2>&1 \
  && ! grep -q "not saved" "$out.save.log"; then
  echo "code-index swift: $rev indexed in ${convert_s} s, saved in $((SECONDS - start)) s: ${CI_CACHE_R2_PUBLIC_URL:-https://ci-cache-next.cmux.com}/v1/code-index/objects/cmux-swift-scip-$rev.tar.zst"
else
  echo "code-index swift: $rev indexed in ${convert_s} s, upload failed:"
  sed 's/not saved/not uploaded/g' "$out.save.log" | tail -n 5
fi
