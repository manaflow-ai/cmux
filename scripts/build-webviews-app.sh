#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# An inherited `BUN_OPTIONS=--preload PATH` would fail every bun install here; this joins it to --preload=PATH.
. "$ROOT/scripts/lib/bun-options.sh"
SRC_DIR="$ROOT/webviews"
OUT_DIR="$ROOT/Resources/markdown-viewer/webviews-app"
REPORT_DIR="${CMUX_BUNDLE_REPORT_DIR:-}"
MARKED_JS="$ROOT/Resources/markdown-viewer/marked.min.js"

MODE=build
# The source checks of `bun run build` (verify:tanstack-router, typecheck) do not
# change the output. --skip-checks runs only `vp build`: the app build path
# (build-web-bundles.sh) uses it, and CI keeps the checks.
RUN_CHECKS=1
SKIP_TYPECHECK=0
while [ $# -gt 0 ]; do
  case "$1" in
    --check) MODE=--check ;;
    --skip-checks) RUN_CHECKS=0 ;;
    --skip-typecheck)
      # CI runs the typecheck as a separate step after this source build.
      # Keep the normal build path unchanged, while avoiding a duplicate
      # typecheck in the React apps job.
      SKIP_TYPECHECK=1 ;;
    --out)
      [ $# -ge 2 ] || { echo "error: --out needs a directory" >&2; exit 2; }
      case "$2" in /*) OUT_DIR="$2" ;; *) OUT_DIR="$PWD/$2" ;; esac
      shift ;;
    *) echo "usage: $0 [--check] [--skip-checks] [--skip-typecheck] [--out DIR]" >&2; exit 2 ;;
  esac
  shift
done

if [ "$SKIP_TYPECHECK" = 1 ] && [ "$MODE" != "--check" ]; then
  echo "error: --skip-typecheck requires --check" >&2
  exit 2
fi

"$ROOT/scripts/check-webviews-bun-version.sh"

build_app() {
  # githubRefsStore.ts's wasm (gitignored build output) is made here too: a builder run alone (the dev build)
  # never runs postinstall. A current file costs one hash (tests/test_web_build_generators.py).
  bun scripts/gen-github-refs-wasm.mjs
  if [ "$SKIP_TYPECHECK" = 1 ]; then
    bun run verify:tanstack-router
    bun run vp build
  elif [ "$RUN_CHECKS" = 1 ]; then
    bun run build
  else
    bun run vp build
  fi
}

write_agent_session_html() {
  out_dir="$1"
  if [ ! -f "$MARKED_JS" ]; then
    echo "error: missing markdown parser asset at $MARKED_JS" >&2
    exit 1
  fi
  {
    printf '<!doctype html>\n'
    printf '<html lang="en" data-cmux-webview-kind="agent-session" data-agent-window-type="electron" data-window-type="electron" data-agent-os="darwin">\n'
    printf '  <head>\n'
    printf '    <meta charset="UTF-8" />\n'
    printf '    <meta name="viewport" content="width=device-width, initial-scale=1.0" />\n'
    printf '    <title>cmux Agent Session</title>\n'
    printf '  </head>\n'
    printf '  <body data-cmux-webview-kind="agent-session" data-agent-window-type="electron">\n'
    printf '    <main id="root"></main>\n'
    printf '    <script>\n'
    /usr/bin/perl -0pe 's{</script}{<\\/script}ig; s{<!--}{<\\!--}g' "$MARKED_JS"
    printf '\n    </script>\n'
    printf '    <script type="module" src="./main.mjs"></script>\n'
    printf '  </body>\n'
    printf '</html>\n'
  } > "$out_dir/agent-session.html"
}

strip_trailing_line_whitespace() {
  /usr/bin/perl -0pi -e 's/[ \t]+(?=\r?\n)//g; s/[ \t]+\z//' "$@"
}

normalize_webviews_output() {
  out_dir="$1"
  strip_trailing_line_whitespace "$out_dir/main.mjs" "$out_dir/agent-session.html" "$out_dir/diff-page.html" "$out_dir/markdown-page.html" "$out_dir/editor-page.html"
}

# webviews_install: a reinstall when the lockfile changed (lib/webviews-install.sh); a scratch tree
# holding only this script (the bundle tests) installs as before.
if [ -f "$ROOT/scripts/cmux-next/lib/webviews-install.sh" ]; then
  . "$ROOT/scripts/cmux-next/lib/webviews-install.sh"
else
  webviews_install() { (cd "${1:-.}" && bun install --frozen-lockfile); }
fi

# Share one persistent content-addressed React Compiler transform cache across standalone builds,
# web-bundle-matrix.sh, and warm rebuilds on the same host (matching build-web-bundles.sh). An
# explicit caller setting (including empty string to opt out) is preserved.
if [ "${CMUX_VITE_TRANSFORM_CACHE+set}" != set ]; then
  export CMUX_VITE_TRANSFORM_CACHE="${CMUX_CI_CACHE_DIR:-${CI_SHARED_CACHE_DIR:-${XDG_CACHE_HOME:-$HOME/.cache}/cmux}}/webviews-transform-cache"
fi
if [ "$MODE" = "--check" ]; then
  tmp_dir="$(mktemp -d)"
  trap 'rm -rf "$tmp_dir"' EXIT
  (
    cd "$SRC_DIR"
    webviews_install
    CMUX_WEBVIEWS_OUT_DIR="$tmp_dir" build_app
    write_agent_session_html "$tmp_dir"
    normalize_webviews_output "$tmp_dir"
  )
  # The app is build output (gitignored; scripts/cmux-next/build-web-bundles.sh
  # builds it before every app build): --check proves the sources build.
  echo "webviews app builds"
  exit 0
fi

mkdir -p "$OUT_DIR"
(
  cd "$SRC_DIR"
  # build-web-bundles.sh installed already (CMUX_WEB_BUNDLES_PREPARED) and runs other builders from this
  # node_modules beside this one.
  [ "${CMUX_WEB_BUNDLES_PREPARED:-0}" = 1 ] || webviews_install
  if [ -n "$REPORT_DIR" ]; then
    mkdir -p "$REPORT_DIR"
    CMUX_WEBVIEWS_OUT_DIR="$OUT_DIR" CMUX_WEBVIEWS_METAFILE="$REPORT_DIR/webviews-app.json" \
      CMUX_ARTIFACT_RUNTIME_METAFILE="$REPORT_DIR/webviews-artifact-runtime.json" build_app
  else
    CMUX_WEBVIEWS_OUT_DIR="$OUT_DIR" build_app
  fi
)
write_agent_session_html "$OUT_DIR"
normalize_webviews_output "$OUT_DIR"
