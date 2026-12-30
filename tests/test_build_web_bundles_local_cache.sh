#!/usr/bin/env bash
# build-web-bundles.sh caches built in-tree bundles locally by (source_key, bun_version)
# and restores them via APFS clone (or cp -R) on a cache hit, skipping bun install and all
# four bundlers when bouncing back to a previously-built commit. Also verifies LRU pruning,
# CMUX_WEB_BUNDLES_LOCAL_CACHE=0 opt-out, stale-inspector refusal, and parallel
# optchat-inspector-check failure reporting.
set -euo pipefail
# shellcheck source=scripts/cmux-next/tests/lib/git-fixture.sh
source "$(dirname "${BASH_SOURCE[0]}")/../scripts/cmux-next/tests/lib/git-fixture.sh"
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WORK="$(mktemp -d)"
git_fixture_trap_exit 'rm -rf "$WORK"'

REPO="$WORK/repo"
CACHE="$WORK/cache with spaces"
BIN="$WORK/bin"
LOG="$WORK/calls.log"
mkdir -p "$REPO/scripts/cmux-next/lib" "$REPO/scripts/lib" "$REPO/webviews/scripts/pages" "$BIN"
: > "$LOG"

cp "$ROOT/scripts/cmux-next/build-web-bundles.sh" "$ROOT/scripts/cmux-next/web-bundle-key.py" "$REPO/scripts/cmux-next/"
cp "$ROOT/scripts/webviews_bun_version.py" "$REPO/scripts/"
cp "$ROOT/scripts/lib/bun-options.sh" "$REPO/scripts/lib/"
cp "$ROOT/webviews/package.json" "$REPO/webviews/package.json"
printf '24.22.1\n' > "$REPO/.node-version"

# Stub toolchain + builders so the test runs fast and hermetically.
cat > "$BIN/bun" <<'STUB'
#!/bin/sh
if [ "${1:-}" = "--version" ]; then echo "1.4.4"; exit 0; fi
echo "bun $*" >> "$TEST_CALL_LOG"
mkdir -p node_modules
exit 0
STUB
cat > "$BIN/node" <<'STUB'
#!/bin/sh
exit 0
STUB
chmod 755 "$BIN/bun" "$BIN/node"

cat > "$REPO/scripts/check-webviews-bun-version.sh" <<'STUB'
#!/bin/sh
exit 0
STUB
cat > "$REPO/scripts/cmux-next/lib/webviews-install.sh" <<'STUB'
webviews_install() { echo "webviews_install" >> "$TEST_CALL_LOG"; mkdir -p "${1:-.}/node_modules"; }
STUB
cat > "$REPO/scripts/cmux-next/build-agent-pane-web.sh" <<'STUB'
#!/bin/sh
echo "agent-pane" >> "$TEST_CALL_LOG"
while [ $# -gt 0 ]; do [ "$1" = "--out" ] && out="$2" && shift; shift; done
mkdir -p "$out"
printf 'pane-%s\n' "$(cat "$TEST_REPO/webviews/src.txt")" > "$out/index.html"
STUB
cat > "$REPO/scripts/cmux-next/build-pages-web.sh" <<'STUB'
#!/bin/sh
echo "pages" >> "$TEST_CALL_LOG"
while [ $# -gt 0 ]; do [ "$1" = "--out" ] && out="$2" && shift; shift; done
mkdir -p "$out"
printf 'pages-%s\n' "$(cat "$TEST_REPO/webviews/src.txt")" > "$out/index.html"
STUB
cat > "$REPO/scripts/cmux-next/build-agent-activity-web.sh" <<'STUB'
#!/bin/sh
echo "agent-activity" >> "$TEST_CALL_LOG"
while [ $# -gt 0 ]; do [ "$1" = "--out" ] && out="$2" && shift; shift; done
mkdir -p "$out"
printf 'activity-%s\n' "$(cat "$TEST_REPO/webviews/src.txt")" > "$out/index.html"
STUB
cat > "$REPO/scripts/build-webviews-app.sh" <<'STUB'
#!/bin/sh
echo "webviews-app" >> "$TEST_CALL_LOG"
while [ $# -gt 0 ]; do [ "$1" = "--out" ] && out="$2" && shift; shift; done
mkdir -p "$out"
printf 'app-%s\n' "$(cat "$TEST_REPO/webviews/src.txt")" > "$out/index.html"
STUB
cat > "$REPO/scripts/cmux-next/build-optchat-inspector-web.sh" <<'STUB'
#!/bin/sh
echo "optchat-inspector $*" >> "$TEST_CALL_LOG"
[ "${TEST_STALE_INSPECTOR:-0}" = 1 ] && exit 1
exit 0
STUB
chmod 755 "$REPO/scripts/check-webviews-bun-version.sh" \
  "$REPO/scripts/cmux-next/build-agent-pane-web.sh" \
  "$REPO/scripts/cmux-next/build-pages-web.sh" \
  "$REPO/scripts/cmux-next/build-agent-activity-web.sh" \
  "$REPO/scripts/build-webviews-app.sh" \
  "$REPO/scripts/cmux-next/build-optchat-inspector-web.sh"

PANE="Packages/macOS/CmuxNext/Sources/CmuxNextAgentPane/Resources/agent-pane"
PAGES="Packages/macOS/CmuxNext/Sources/CmuxNextPages/Resources/pages"
ACTIVITY="Packages/macOS/CmuxNext/Sources/CmuxNextAgentActivity/Resources/agent-activity"
APP="Resources/markdown-viewer/webviews-app"
INSPECTOR="Native/OptChat/optchat-chief/inspector"

mkdir -p "$REPO/$INSPECTOR"
printf '<!doctype html><title>inspector v1</title>\n' > "$REPO/$INSPECTOR/index.html"
for path in "$PANE" "$PAGES" "$ACTIVITY"; do
  mkdir -p "$REPO/$path"
  printf 'committed %s\n' "$path" > "$REPO/$path/GENERATED.md"
done
printf 'v1\n' > "$REPO/webviews/src.txt"

git -C "$REPO" init -q
git -C "$REPO" add -f .
git -C "$REPO" -c user.name=t -c user.email=t@t commit -qm "v1"

export PATH="$BIN:$PATH" TEST_CALL_LOG="$LOG" TEST_REPO="$REPO"
export CMUX_WEB_BUNDLES_CACHE_DIR="$CACHE" CMUX_WEB_BUNDLES_CACHE_KEEP=2
SCRIPT="$REPO/scripts/cmux-next/build-web-bundles.sh"

# 1. Cold build for v1 populates local cache.
out1="$("$SCRIPT" 2>&1)"
echo "$out1" | grep -q "web bundles built" || { echo "FAIL: expected cold build: $out1"; exit 1; }
grep -q "^agent-pane$" "$LOG" || { echo "FAIL: expected builders to run on cold build"; exit 1; }
grep -q "^optchat-inspector --check$" "$LOG" || { echo "FAIL: expected optchat-inspector --check to run"; exit 1; }
"$SCRIPT" --verify >/dev/null

# 2. Switch to v2 -> cold build populates a second cache entry.
printf 'v2\n' > "$REPO/webviews/src.txt"
: > "$LOG"
out2="$("$SCRIPT" 2>&1)"
echo "$out2" | grep -q "web bundles built" || { echo "FAIL: expected cold build for v2: $out2"; exit 1; }
grep -qx "pane-v2" "$REPO/$PANE/index.html"

# 3. Switch back to v1 -> restores from local cache with ZERO builder runs and keeps GENERATED.md.
printf 'v1\n' > "$REPO/webviews/src.txt"
: > "$LOG"
out3="$("$SCRIPT" 2>&1)"
echo "$out3" | grep -q "web bundles restored from local cache" || { echo "FAIL: expected local cache hit: $out3"; exit 1; }
[ ! -s "$LOG" ] || { echo "FAIL: local cache hit must not invoke bundlers or bun install: $(cat "$LOG")"; exit 1; }
grep -qx "pane-v1" "$REPO/$PANE/index.html" || { echo "FAIL: restored wrong pane output"; exit 1; }
grep -qx "committed $PANE" "$REPO/$PANE/GENERATED.md" || { echo "FAIL: GENERATED.md lost on cache restore"; exit 1; }
"$SCRIPT" --verify >/dev/null || { echo "FAIL: --verify failed after local cache restore"; exit 1; }

# 4. CMUX_WEB_BUNDLES_LOCAL_CACHE=0 bypasses the cache.
rm -f "$REPO/.web-bundles.key"
: > "$LOG"
CMUX_WEB_BUNDLES_LOCAL_CACHE=0 "$SCRIPT" >/dev/null 2>&1
grep -q "^agent-pane$" "$LOG" || { echo "FAIL: LOCAL_CACHE=0 did not bypass cache"; exit 1; }

# 5. LRU pruning respects CMUX_WEB_BUNDLES_CACHE_KEEP=2 when v3 is built.
printf 'v3\n' > "$REPO/webviews/src.txt"
"$SCRIPT" >/dev/null 2>&1
count="$(find "$CACHE" -mindepth 1 -maxdepth 1 -type d -name '*-bun-*' | wc -l | tr -d ' ')"
[ "$count" -le 2 ] || { echo "FAIL: expected <= 2 cache entries after LRU prune, got $count"; exit 1; }

# 6. Parallel optchat-inspector --check failure still fails with the exact stale-inspector error.
printf 'v4\n' > "$REPO/webviews/src.txt"
if bad_out="$(TEST_STALE_INSPECTOR=1 "$SCRIPT" 2>&1)"; then
  echo "FAIL: stale inspector should fail build"; exit 1
fi
echo "$bad_out" | grep -q "generated file is stale" || { echo "FAIL: missing stale inspector error: $bad_out"; exit 1; }

# 7. When CMUX_WEB_BUNDLES_CACHE_DIR and CI_SHARED_CACHE_DIR are unset on a ci-step worker,
# local_cache_dir falls back to $CMUX_CI_CACHE_DIR/cmux-web-bundles.
resolved_cmux_ci="$(
  env -u CMUX_WEB_BUNDLES_CACHE_DIR -u CI_SHARED_CACHE_DIR HOME="/tmp/ephem-home" CMUX_CI_CACHE_DIR="/fleet/cmux-ci/" \
    bash -c 'set -euo pipefail; eval "$(awk '\''/^local_cache_dir\(\) \{/ {p=1} p {print} p && /^\}/ {exit}'\'' "$1")"; local_cache_dir' _ "$SCRIPT"
)"
[ "$resolved_cmux_ci" = "/fleet/cmux-ci/cmux-web-bundles" ] || { echo "FAIL: expected CMUX_CI_CACHE_DIR fallback, got: $resolved_cmux_ci"; exit 1; }

echo "PASS: build-web-bundles.sh local cache hit, LRU pruning, opt-out, and parallel inspector check"
