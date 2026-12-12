#!/usr/bin/env bash
# kache-new-path.sh: the same commit built twice through kache, the second time from another checkout path, and what
# the second build still compiles. It answers "does a fresh worktree reuse the cache?": a unit whose key holds the
# checkout path (kache keeps a CARGO_MANIFEST_DIR env-dep absolute, so `env!("CARGO_MANIFEST_DIR")` in a crate's
# code puts the path in its key) is rebuilt at every new path and stored again under a new key.
#
#   cmux-ci test --not-tests --setup rust --at SHA --timeout 3000 -- "$(cat scripts/measure/kache-new-path.sh)"
#   (or run it from a cmux checkout on a host whose RUSTC_WRAPPER is kache)
#
# Env: PKG=acpmux  TARGET="--lib"  TESTS=1 (then run the tests of the second build)  KACHE=path to kache.
# Prints KNP-ROW A/B seconds, the second build's slowest units (a cache hit is under a second), and the test result.
# With no writable kache daemon socket it uses a store private to the run, so both builds share one store.
set -o pipefail
k=${KACHE:-$(command -v kache || echo /opt/kache/kache)}
pkg=${PKG:-acpmux}; target=${TARGET:---lib}
src=$(git rev-parse --show-toplevel 2>/dev/null || pwd); work=$(mktemp -d "${TMPDIR:-/tmp}/kache-new-path.XXXXXX")
trap 'rm -rf "$work"' EXIT
store=shared
if [ ! -w /run/kache/daemon.sock ]; then
  store=private; mkdir -p "$work/k/store" "$work/k/run"
  printf '[cache]\nlocal_store = "%s"\nruntime_dir = "%s"\nlocal_only = true\n' "$work/k/store" "$work/k/run" >"$work/k/config.toml"
  export KACHE_CONFIG=$work/k/config.toml KACHE_CACHE_DIR=$work/k/store KACHE_RUNTIME_DIR=$work/k/run KACHE_LOCAL_ONLY=1
  unset KACHE_READONLY_STORE
fi
echo "KNP pkg=$pkg target=$target store=$store kache=$("$k" --version 2>&1 | head -1)"
export RUSTC_WRAPPER=$k CARGO_INCREMENTAL=0
b=$work/other/deeper/path/cmux; mkdir -p "$(dirname "$b")"; cp -a "$src" "$b"
for l in A B; do
  if [ $l = A ]; then p=$src; else p=$b; fi
  s=$(date +%s)
  (cd "$p" && CARGO_TARGET_DIR=$work/t-$l cargo test --manifest-path cmux-tui/Cargo.toml -p "$pkg" $target --no-run --timings >"$work/$l.log" 2>&1)
  rc=$?; echo "KNP-ROW $l rc=$rc secs=$(( $(date +%s) - s ))"
  [ $rc = 0 ] || { grep -E -A8 "^error" "$work/$l.log" | head -60; exit $rc; }
done
python3 - "$work/t-B/cargo-timings/cargo-timing.html" <<'PY'
import json, re, sys
html = open(sys.argv[1]).read()
units = json.loads(re.search(r"const UNIT_DATA = (\[.*?\]);\n", html, re.S).group(1))
units.sort(key=lambda u: -u.get("duration", 0))
print("KNP second build: units", len(units), "sum_s", round(sum(u.get("duration", 0) for u in units), 1))
for u in units[:10]:
    print("KNP-UNIT", round(u.get("duration", 0), 1), u.get("name"), u.get("target", "").strip(), u.get("mode"))
PY
if [ "${TESTS:-1}" = 1 ]; then
  s=$(date +%s); (cd "$b" && CARGO_TARGET_DIR=$work/t-B cargo test --manifest-path cmux-tui/Cargo.toml -p "$pkg" $target >"$work/T.log" 2>&1)
  rc=$?; echo "KNP-ROW tests rc=$rc secs=$(( $(date +%s) - s ))"; grep -E "^test result|FAILED|panicked" "$work/T.log" | head -20
  exit $rc
fi
