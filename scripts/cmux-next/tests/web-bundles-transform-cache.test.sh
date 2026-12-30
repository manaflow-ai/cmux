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
env -u CMUX_VITE_TRANSFORM_CACHE -u CMUX_CI_CACHE_DIR -u CI_SHARED_CACHE_DIR PATH="$TMP/bin:$PATH" XDG_CACHE_HOME="$TMP/xdg" \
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

# 5. Standalone builders (build-agent-pane-web.sh, build-pages-web.sh, build-webviews-app.sh)
# also default CMUX_VITE_TRANSFORM_CACHE identically when invoked directly (e.g. web-bundle-matrix.sh).
standalone="$TMP/standalone"
mkdir -p "$standalone/webviews/src/agent-session/acpmux/chatFonts"
: > "$standalone/webviews/src/agent-session/acpmux/chatFonts/demo.woff2"
mkdir -p "$standalone/scripts/cmux-next/lib" "$standalone/scripts/lib" "$standalone/scripts/ci/oops" \
  "$standalone/webviews/node_modules" "$standalone/webviews/src/agent-session/acpmux" \
  "$standalone/webviews/src/pages/cloud" "$standalone/Resources/markdown-viewer" "$TMP/sbin"
cp "$ROOT/scripts/cmux-next/build-agent-pane-web.sh" "$standalone/scripts/cmux-next/"
cp "$ROOT/scripts/cmux-next/build-pages-web.sh" "$standalone/scripts/cmux-next/"
cp "$ROOT/scripts/cmux-next/build-chief-web.sh" "$standalone/scripts/cmux-next/"
cp "$ROOT/scripts/cmux-next/build-guest-page-web.sh" "$standalone/scripts/cmux-next/"
cp "$ROOT/scripts/build-webviews-app.sh" "$standalone/scripts/"
cp "$ROOT/scripts/lib/bun-options.sh" "$standalone/scripts/lib/"
printf 'webviews_install() { :; }\n' > "$standalone/scripts/cmux-next/lib/webviews-install.sh"
printf '#!/bin/sh\nexit 0\n' > "$standalone/scripts/check-webviews-bun-version.sh"
printf '// marked\n' > "$standalone/Resources/markdown-viewer/marked.min.js"
printf '{}\n' > "$standalone/webviews/src/web-abi.json"
printf '/* base */\n' > "$standalone/webviews/src/agent-session/acpmux/base.css"
printf '/* tw */\n' > "$standalone/webviews/src/agent-session/acpmux/tailwind.css"
printf 'export {};\n' > "$standalone/webviews/src/pages/cloud/main.tsx"
cat > "$standalone/scripts/ci/oops/isolate.py" <<'PYEOF'
import subprocess, sys
idx = sys.argv.index("--")
sys.exit(subprocess.call(sys.argv[idx + 1:]))
PYEOF
cat > "$TMP/sbin/bun" <<'BUNEOF'
#!/usr/bin/env bash
set -euo pipefail
case "${1:-}" in
  scripts/agent-pane/bundle.mjs)
    if [ "${2:-}" = "$STANDALONE_ROOT/webviews/src/agent-session/acpmux/main.tsx" ]; then
      printf 'cache=%s\n' "${CMUX_VITE_TRANSFORM_CACHE:-}" > "$CAPTURE_FILE"
      mkdir -p "$(dirname "${4:-}")/chunks"
      printf '/* KaTeX_Main */\n' > "$(dirname "${4:-}")/chunks/katex.js"
      printf 'data:font/woff2;base64,AA==' > "$(dirname "${4:-}")/chunks/demo-1.js"
    fi
    out="${4:-}"
    mkdir -p "$(dirname "$out")"
    printf '/* js */\n' > "$out"
    shift 4 || true
    while [ $# -gt 0 ]; do
      case "$1" in
        --css-inputs)
          mkdir -p "$(dirname "$2")"
          if [ "$(basename "$2")" = "page-sheets" ]; then
            printf 'src/agent-session/acpmux/base.css\nsrc/agent-session/acpmux/tailwind.css\n' > "$2"
          else
            printf 'src/agent-session/acpmux/base.css\n' > "$2"
          fi
          shift ;;
        --preload-list)
          mkdir -p "$(dirname "$2")"
          : > "$2"
          shift ;;
        --frame-sites)
          mkdir -p "$(dirname "$2")"
          printf '/* fs */\n' > "$2"
          shift ;;
      esac
      shift || true
    done
    ;;
  scripts/agent-pane/tailwind-css.mjs)
    printf '.tw-tail { color: red; }\n'
    ;;
  --bun)
    printf 'cache=%s\n' "${CMUX_VITE_TRANSFORM_CACHE:-}" > "$CAPTURE_FILE"
    target_out="${CMUX_CHIEF_WEB_OUT_DIR:-${CMUX_GUEST_PAGE_OUT_DIR:-}}"
    mkdir -p "$target_out"
    printf '<!doctype html><html><head><script type="module" src="app.js"></script></head></html>\n' > "$target_out/index.html"
    ;;
  scripts/pages/split-strings.mjs)
    mkdir -p "$3"
    printf 'var p = "locales/";\n' > "$3/loader.js"
    printf '<script src="locales/en.js"></script>\n<script src="locales/loader.js"></script>'
    ;;
  scripts/pages/bundle.mjs)
    printf 'cache=%s\n' "${CMUX_VITE_TRANSFORM_CACHE:-}" > "$CAPTURE_FILE"
    work="$2"
    mkdir -p "$work/__shared" "$work/cloud"
    printf '/* shared */\n' > "$work/__shared/page-base.css"
    printf '/* app */\n' > "$work/cloud/app.js"
    printf '/* css */\n' > "$work/cloud/app.css"
    printf '' > "$work/cloud/preloads.html"
    printf '{}\n' > "$work/metafile.json"
    ;;
  run)
    if [ "${2:-}" = "vp" ] && [ "${3:-}" = "build" ]; then
      printf 'cache=%s\n' "${CMUX_VITE_TRANSFORM_CACHE:-}" > "$CAPTURE_FILE"
      mkdir -p "$CMUX_WEBVIEWS_OUT_DIR"
      for f in main.mjs diff-page.html markdown-page.html editor-page.html; do
        printf 'ok\n' > "$CMUX_WEBVIEWS_OUT_DIR/$f"
      done
    fi
    ;;
  build)
    while [ $# -gt 0 ]; do
      case "$1" in --outfile) mkdir -p "$(dirname "$2")"; printf '/* boot */\n' > "$2"; shift ;; esac
      shift || true
    done
    ;;
  scripts/agent-pane/snapshotCss.mjs)
    cp "$2" "$3"
    ;;
  *)
    ;;
esac
BUNEOF
chmod +x "$standalone/scripts/check-webviews-bun-version.sh" "$TMP/sbin/bun"

# Also trim PAGES in standalone copy of build-pages-web.sh to just "cloud" so the stub stays minimal.
perl -pi -e 's/^PAGES=".*"$/PAGES="cloud"/' "$standalone/scripts/cmux-next/build-pages-web.sh"

check_standalone() {
  local label="$1" expected="$2" mode="$3"; shift 3
  local cap="$TMP/cap-${label}.env"
  rm -f "$cap"
  case "$mode" in
    ci)
      env -u CMUX_VITE_TRANSFORM_CACHE PATH="$TMP/sbin:$PATH" CMUX_WEB_BUNDLES_PREPARED=1 \
        STANDALONE_ROOT="$standalone" CAPTURE_FILE="$cap" CMUX_CI_CACHE_DIR="$TMP/ci-cache" \
        "$@" >"$TMP/log" 2>&1 || fail "$label (ci) failed" "$(cat "$TMP/log")" ;;
    xdg)
      env -u CMUX_VITE_TRANSFORM_CACHE -u CMUX_CI_CACHE_DIR -u CI_SHARED_CACHE_DIR PATH="$TMP/sbin:$PATH" CMUX_WEB_BUNDLES_PREPARED=1 \
        STANDALONE_ROOT="$standalone" CAPTURE_FILE="$cap" XDG_CACHE_HOME="$TMP/xdg" \
        "$@" >"$TMP/log" 2>&1 || fail "$label (xdg) failed" "$(cat "$TMP/log")" ;;
    fleet)
      env -u CMUX_VITE_TRANSFORM_CACHE -u CMUX_CI_CACHE_DIR PATH="$TMP/sbin:$PATH" CMUX_WEB_BUNDLES_PREPARED=1 \
        STANDALONE_ROOT="$standalone" CAPTURE_FILE="$cap" CI_SHARED_CACHE_DIR="$TMP/fleet-shared" \
        "$@" >"$TMP/log" 2>&1 || fail "$label (fleet) failed" "$(cat "$TMP/log")" ;;
    explicit)
      PATH="$TMP/sbin:$PATH" CMUX_WEB_BUNDLES_PREPARED=1 CMUX_VITE_TRANSFORM_CACHE="$TMP/custom" \
        STANDALONE_ROOT="$standalone" CAPTURE_FILE="$cap" CMUX_CI_CACHE_DIR="$TMP/ci-cache" \
        "$@" >"$TMP/log" 2>&1 || fail "$label (explicit) failed" "$(cat "$TMP/log")" ;;
    empty)
      PATH="$TMP/sbin:$PATH" CMUX_WEB_BUNDLES_PREPARED=1 CMUX_VITE_TRANSFORM_CACHE="" \
        STANDALONE_ROOT="$standalone" CAPTURE_FILE="$cap" CMUX_CI_CACHE_DIR="$TMP/ci-cache" \
        "$@" >"$TMP/log" 2>&1 || fail "$label (empty) failed" "$(cat "$TMP/log")" ;;
  esac
  grep -qx "cache=$expected" "$cap" \
    || fail "$label ($mode): expected cache=$expected, got $(cat "$cap" 2>/dev/null || echo missing)"
}

for mode_pair in \
  "ci:$TMP/ci-cache/webviews-transform-cache" \
  "fleet:$TMP/fleet-shared/webviews-transform-cache" \
  "xdg:$TMP/xdg/cmux/webviews-transform-cache" \
  "explicit:$TMP/custom" \
  "empty:"; do
  mode="${mode_pair%%:*}"
  expected="${mode_pair#*:}"
  check_standalone "agent-pane-$mode" "$expected" "$mode" \
    "$standalone/scripts/cmux-next/build-agent-pane-web.sh" --out "$TMP/out-pane-$mode"
  check_standalone "pages-$mode" "$expected" "$mode" \
    "$standalone/scripts/cmux-next/build-pages-web.sh" --out "$TMP/out-pages-$mode"
  check_standalone "webviews-app-$mode" "$expected" "$mode" \
    "$standalone/scripts/build-webviews-app.sh" --skip-checks --out "$TMP/out-app-$mode"
  check_standalone "chief-web-$mode" "$expected" "$mode" \
    "$standalone/scripts/cmux-next/build-chief-web.sh" --out "$TMP/out-chief-$mode"
  check_standalone "guest-page-$mode" "$expected" "$mode" \
    "$standalone/scripts/cmux-next/build-guest-page-web.sh" --out "$TMP/out-guest-$mode"
done

# Verify build-agent-pane-web.sh still appends Tailwind utilities after base CSS in pane.css.
pane_css="$TMP/out-pane-ci/pane.css"
grep -q "/\* base \*/" "$pane_css" || fail "pane.css missing base stylesheet" "$(cat "$pane_css")"
grep -q "\.tw-tail { color: red; }" "$pane_css" || fail "pane.css missing tailwind stylesheet" "$(cat "$pane_css")"
base_line=$(grep -n "/\* base \*/" "$pane_css" | head -n1 | cut -d: -f1)
tw_line=$(grep -n "\.tw-tail" "$pane_css" | head -n1 | cut -d: -f1)
[ "$base_line" -lt "$tw_line" ] || fail "pane.css appended tailwind before base CSS" "$(cat "$pane_css")"

echo "ok: build-web-bundles.sh and standalone web builders default CMUX_VITE_TRANSFORM_CACHE cleanly and respect overrides"
