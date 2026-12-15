#!/usr/bin/env bash
# build-web-bundles.sh defaults CMUX_VITE_TRANSFORM_CACHE to a persistent cache directory when
# unset (CMUX_CI_CACHE_DIR, else XDG_CACHE_HOME / HOME/.cache) so all parallel React Compiler
# builders share one cache across warm runs, while preserving explicit caller values (including
# empty string to opt out).
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/../../.." && pwd)
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
fail() { printf 'FAIL: %s\n' "$@" >&2; exit 1; }

fake="$TMP/root"
mkdir -p "$fake/scripts/cmux-next" "$fake/scripts/lib" "$fake/webviews/scripts/pages" \
  "$fake/Native/OptChat/optchat-chief/inspector" "$TMP/bin"
cp "$ROOT/scripts/cmux-next/build-web-bundles.sh" "$fake/scripts/cmux-next/"
cp "$ROOT/scripts/lib/bun-options.sh" "$fake/scripts/lib/"
printf '{}\n' > "$fake/webviews/package.json"
printf '<!doctype html>ok\n' > "$fake/Native/OptChat/optchat-chief/inspector/index.html"
printf '#!/bin/sh\nexit 0\n' > "$fake/scripts/check-webviews-bun-version.sh"
printf 'print("1.0.0")\n' > "$fake/scripts/webviews_bun_version.py"
printf 'print("key")\n' > "$fake/scripts/cmux-next/web-bundle-key.py"
for tool in bun node; do printf '#!/bin/sh\nexit 0\n' > "$TMP/bin/$tool"; done

record() {
  cat > "$1" <<EOF
#!/bin/sh
echo "cache=\${CMUX_VITE_TRANSFORM_CACHE:-}" > "$TMP/$2.env"
EOF
}
record "$fake/scripts/cmux-next/build-agent-pane-web.sh" pane
record "$fake/scripts/cmux-next/build-pages-web.sh" pages
record "$fake/scripts/cmux-next/build-agent-activity-web.sh" activity
record "$fake/scripts/build-webviews-app.sh" app
cat > "$fake/scripts/cmux-next/build-optchat-inspector-web.sh" <<EOF
#!/bin/sh
out=""
while [ \$# -gt 0 ]; do
  case "\$1" in --out) out="\$2"; shift ;; esac
  shift
done
mkdir -p "\$out"
printf '<!doctype html>ok\n' > "\$out/index.html"
EOF
chmod +x "$fake"/scripts/*.sh "$fake"/scripts/cmux-next/*.sh "$TMP"/bin/*

# 1. Unset with CMUX_CI_CACHE_DIR -> uses CMUX_CI_CACHE_DIR/webviews-transform-cache.
env -u CMUX_VITE_TRANSFORM_CACHE PATH="$TMP/bin:$PATH" CMUX_CI_CACHE_DIR="$TMP/ci-cache" \
  "$fake/scripts/cmux-next/build-web-bundles.sh" --out-root "$TMP/out1" >"$TMP/log" 2>&1 \
  || fail "default CI cache build failed" "$(cat "$TMP/log")"
for b in pane pages app; do
  grep -qx "cache=$TMP/ci-cache/webviews-transform-cache" "$TMP/$b.env" \
    || fail "$b did not inherit CMUX_CI_CACHE_DIR default" "$(cat "$TMP/$b.env")"
done

# 2. Unset without CMUX_CI_CACHE_DIR -> falls back to XDG_CACHE_HOME/cmux/webviews-transform-cache.
rm -f "$TMP"/*.env
env -u CMUX_VITE_TRANSFORM_CACHE -u CMUX_CI_CACHE_DIR PATH="$TMP/bin:$PATH" XDG_CACHE_HOME="$TMP/xdg" \
  "$fake/scripts/cmux-next/build-web-bundles.sh" --out-root "$TMP/out2" >"$TMP/log" 2>&1 \
  || fail "default XDG cache build failed" "$(cat "$TMP/log")"
grep -qx "cache=$TMP/xdg/cmux/webviews-transform-cache" "$TMP/app.env" \
  || fail "app did not inherit XDG_CACHE_HOME default" "$(cat "$TMP/app.env")"

# 3. Explicit caller value is preserved.
rm -f "$TMP"/*.env
PATH="$TMP/bin:$PATH" CMUX_VITE_TRANSFORM_CACHE="$TMP/custom" CMUX_CI_CACHE_DIR="$TMP/ci-cache" \
  "$fake/scripts/cmux-next/build-web-bundles.sh" --out-root "$TMP/out3" >"$TMP/log" 2>&1 \
  || fail "explicit cache build failed" "$(cat "$TMP/log")"
grep -qx "cache=$TMP/custom" "$TMP/app.env" \
  || fail "explicit CMUX_VITE_TRANSFORM_CACHE was overwritten" "$(cat "$TMP/app.env")"

# 4. Explicit empty string opts out of caching.
rm -f "$TMP"/*.env
PATH="$TMP/bin:$PATH" CMUX_VITE_TRANSFORM_CACHE="" CMUX_CI_CACHE_DIR="$TMP/ci-cache" \
  "$fake/scripts/cmux-next/build-web-bundles.sh" --out-root "$TMP/out4" >"$TMP/log" 2>&1 \
  || fail "opt-out build failed" "$(cat "$TMP/log")"
grep -qx "cache=" "$TMP/app.env" \
  || fail "explicit empty CMUX_VITE_TRANSFORM_CACHE was overwritten" "$(cat "$TMP/app.env")"

echo "ok: build-web-bundles.sh defaults CMUX_VITE_TRANSFORM_CACHE cleanly and respects overrides"
