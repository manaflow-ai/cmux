#!/usr/bin/env bash
# Verify build-web-bundles.sh uses $CI_SHARED_CACHE_DIR/cmux-web-bundles in fleet steps (ephemeral $HOME)
# and seeds that host cache when restoring via --from (R2/Actions artifact restore).
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

fail() { echo "FAIL web-bundles-fleet-cache: $*" >&2; exit 1; }

# 1. Verify local_cache_dir() prefers CMUX_WEB_BUNDLES_CACHE_DIR > CI_SHARED_CACHE_DIR > HOME.
extract_lcd="$(sed -n '/^local_cache_dir()/,/^}/p' "$ROOT/scripts/cmux-next/build-web-bundles.sh")"
[[ -n "$extract_lcd" ]] || fail "local_cache_dir() not found"

got_fleet="$(env -u CMUX_WEB_BUNDLES_CACHE_DIR CI_SHARED_CACHE_DIR="$WORK/shared" HOME="$WORK/ephemeral-home" \
  sh -c "$extract_lcd; local_cache_dir")"
[[ "$got_fleet" == "$WORK/shared/cmux-web-bundles" ]] || fail "expected fleet shared dir, got: $got_fleet"

got_override="$(CMUX_WEB_BUNDLES_CACHE_DIR="$WORK/custom" CI_SHARED_CACHE_DIR="$WORK/shared" HOME="$WORK/ephemeral-home" \
  sh -c "$extract_lcd; local_cache_dir")"
[[ "$got_override" == "$WORK/custom" ]] || fail "explicit override ignored: $got_override"

got_local="$(env -u CMUX_WEB_BUNDLES_CACHE_DIR -u CI_SHARED_CACHE_DIR XDG_CACHE_HOME="$WORK/xdg" HOME="$WORK/local-home" \
  sh -c "$extract_lcd; local_cache_dir")"
case "$(uname -s)" in
  Darwin) [[ "$got_local" == "$WORK/local-home/Library/Caches/cmux-web-bundles" ]] || fail "macOS local dir: $got_local" ;;
  *)      [[ "$got_local" == "$WORK/xdg/cmux-web-bundles" ]] || fail "Linux local dir: $got_local" ;;
esac

# 2. Verify --from seeds $CI_SHARED_CACHE_DIR/cmux-web-bundles so a fresh checkout restores from local cache without builders.
REPO="$WORK/repo"
FROM="$WORK/prebuilt"
BIN="$WORK/bin"
SHARED="$WORK/fleet-shared"
mkdir -p "$REPO/scripts/cmux-next/lib" "$REPO/scripts/lib" "$REPO/webviews/scripts/pages" "$BIN" "$SHARED"

cp "$ROOT/scripts/cmux-next/build-web-bundles.sh" "$ROOT/scripts/cmux-next/web-bundle-key.py" "$REPO/scripts/cmux-next/"
cp "$ROOT/scripts/webviews_bun_version.py" "$REPO/scripts/"
cp "$ROOT/scripts/lib/bun-options.sh" "$REPO/scripts/lib/"
cp "$ROOT/webviews/package.json" "$REPO/webviews/package.json"
printf '24.22.1\n' > "$REPO/.node-version"

cat > "$BIN/bun" <<'STUB'
#!/bin/sh
if [ "${1:-}" = "--version" ]; then echo "1.4.4"; exit 0; fi
exit 99
STUB
cat > "$BIN/node" <<'STUB'
#!/bin/sh
exit 0
STUB
chmod 755 "$BIN/bun" "$BIN/node"
printf '#!/bin/sh\nexit 0\n' > "$REPO/scripts/check-webviews-bun-version.sh"
chmod 755 "$REPO/scripts/check-webviews-bun-version.sh"

PANE="Packages/macOS/CmuxNext/Sources/CmuxNextAgentPane/Resources/agent-pane"
PAGES="Packages/macOS/CmuxNext/Sources/CmuxNextPages/Resources/pages"
ACTIVITY="Packages/macOS/CmuxNext/Sources/CmuxNextAgentActivity/Resources/agent-activity"
APP="Resources/markdown-viewer/webviews-app"
INSPECTOR="Native/OptChat/optchat-chief/inspector"

mkdir -p "$REPO/$INSPECTOR" "$FROM/$INSPECTOR"
printf '<!doctype html><title>inspector</title>\n' > "$REPO/$INSPECTOR/index.html"
cp "$REPO/$INSPECTOR/index.html" "$FROM/$INSPECTOR/index.html"
for path in "$PANE" "$PAGES" "$ACTIVITY" "$APP"; do
  mkdir -p "$REPO/$path" "$FROM/$path"
  printf 'committed\n' > "$REPO/$path/GENERATED.md"
  printf 'built %s\n' "$path" > "$FROM/$path/index.html"
done
printf 'v1\n' > "$REPO/webviews/src.txt"

git -C "$REPO" init -q
git -C "$REPO" add -f .
git -C "$REPO" -c user.name=t -c user.email=t@t commit -qm "v1"

# Restore via --from under ephemeral HOME #1 -> populates $SHARED/cmux-web-bundles
out_from="$(env -u CMUX_WEB_BUNDLES_CACHE_DIR PATH="$BIN:$PATH" CI_SHARED_CACHE_DIR="$SHARED" HOME="$WORK/home1" \
  sh "$REPO/scripts/cmux-next/build-web-bundles.sh" --from "$FROM" 2>&1)"
echo "$out_from" | grep -q "web bundles restored" || fail "--from failed: $out_from"

# Clear in-tree outputs and run build under ephemeral HOME #2 -> must hit $SHARED/cmux-web-bundles without invoking bun build
rm -f "$REPO/.web-bundles.key"
for path in "$PANE" "$PAGES" "$ACTIVITY" "$APP"; do
  rm -f "$REPO/$path/index.html"
done
out_hit="$(env -u CMUX_WEB_BUNDLES_CACHE_DIR PATH="$BIN:$PATH" CI_SHARED_CACHE_DIR="$SHARED" HOME="$WORK/home2" \
  sh "$REPO/scripts/cmux-next/build-web-bundles.sh" 2>&1)"
echo "$out_hit" | grep -q "web bundles restored from local cache" || fail "expected fleet cache hit under ephemeral HOME #2, got: $out_hit"
grep -q "built $PANE" "$REPO/$PANE/index.html" || fail "restored pane bundle missing"

echo "PASS web-bundles-fleet-cache"
