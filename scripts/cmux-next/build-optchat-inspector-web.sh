#!/bin/sh
# Builds the Chief memory inspector (webviews/src/optchat-inspector) into one
# self-contained page that optchat-chief compiles in (inspect/http.rs serves it).
# The page is build output, ignored by git (RFD 0048): build-optchat-chief.sh
# generates it for every Chief build and build-web-bundles.sh writes it with the
# other bundles. With no argument it writes the checkout's ignored copy.
# --check (the CI copy's web bundle matrix) builds the page and writes nothing.
# Usage: build-optchat-inspector-web.sh [--out DIR | --check]
set -eu
ROOT="$(CDPATH='' cd -- "$(dirname -- "$0")/../.." && pwd)"
OUT="$ROOT/Native/OptChat/optchat-chief/inspector/index.html"
REPORT_DIR="${CMUX_BUNDLE_REPORT_DIR:-}"
MODE=write
if [ "$#" -gt 0 ]; then
  case "$1" in
    --out)
      [ "$#" -ge 2 ] || { echo "error: --out needs a directory" >&2; exit 2; }
      case "$2" in /*) OUT="$2/index.html" ;; *) OUT="$PWD/$2/index.html" ;; esac
      ;;
    --check) MODE=check ;;
    *) echo "usage: $0 [--out DIR | --check]" >&2; exit 2 ;;
  esac
fi
command -v bun >/dev/null 2>&1 || { echo "error: bun is required" >&2; exit 1; }
"$ROOT/scripts/check-webviews-bun-version.sh"
WORK="$(mktemp -d)"; trap 'rm -rf "$WORK"' EXIT
cd "$ROOT/webviews"
# webviews_install: a reinstall when the lockfile changed (lib/webviews-install.sh); a scratch tree
# holding only this script (the bundle tests) installs as before.
if [ -f "$ROOT/scripts/cmux-next/lib/webviews-install.sh" ]; then
  . "$ROOT/scripts/cmux-next/lib/webviews-install.sh"
else
  webviews_install() { (cd "${1:-.}" && bun install --frozen-lockfile); }
fi
# build-web-bundles.sh installed already (CMUX_WEB_BUNDLES_PREPARED).
[ "${CMUX_WEB_BUNDLES_PREPARED:-0}" = 1 ] || webviews_install >/dev/null
metafile_args=""
if [ -n "$REPORT_DIR" ]; then
  mkdir -p "$REPORT_DIR"
  metafile_args="--metafile=$REPORT_DIR/optchat-inspector.json"
fi
bun x esbuild src/optchat-inspector/main.tsx --bundle --format=esm --platform=browser --target=es2022 --minify \
  --define:process.env.NODE_ENV='"production"' --outfile="$WORK/app.js" --log-level=warning $metafile_args
CSP="default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; img-src data:; connect-src 'self'"
{
  printf '<!doctype html>\n<html lang="en">\n<head>\n<meta charset="utf-8" />\n<meta http-equiv="Content-Security-Policy" content="%s" />\n<meta name="viewport" content="width=device-width, initial-scale=1" />\n<title>Chief Memory Inspector</title>\n<style>\n' "$CSP"
  cat src/pages/shared/fixed-spacing.css
  cat src/optchat-inspector/styles.css
  printf '\n</style>\n</head>\n<body>\n<div id="root"></div>\n<script type="module">\n'
  perl -0pe 's{</script}{<\\/script}ig; s{<!--}{<\\!--}g' "$WORK/app.js"
  printf '\n</script>\n</body>\n</html>\n'
} > "$WORK/index.html"
if [ "$MODE" = check ]; then
  echo "memory inspector page builds ($(wc -c < "$WORK/index.html" | tr -d ' ') bytes)"; exit 0
fi
mkdir -p "$(dirname "$OUT")"
# A rename, so a concurrent reader (a Chief build beside a bundle build) never
# sees a half-written page.
cp "$WORK/index.html" "$OUT.tmp.$$"
mv -f "$OUT.tmp.$$" "$OUT"
echo "wrote $OUT ($(wc -c < "$OUT" | tr -d ' ') bytes)"
