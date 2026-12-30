#!/bin/sh
# Builds the React agent pane (webviews/src/agent-session/acpmux) into the page
# that CmuxNextAgentPane ships as a module resource: index.html (markup),
# pane.css (the styles; pane-copy.css, its root rules for the chat's drawn
# copy), pane.js (the app), chunks/ (code it loads when used) and locales/
# (strings and the loader that picks them). The page runs no inline script
# (CSP script-src 'self'), so markup an agent gets rendered cannot run
# script. The output is build output (gitignored;
# scripts/cmux-next/build-web-bundles.sh runs this before every app build).
#
#   scripts/cmux-next/build-agent-pane-web.sh          # rebuild the resource
#   scripts/cmux-next/build-agent-pane-web.sh --check  # build into a temp dir only (the sources build)
#   scripts/cmux-next/build-agent-pane-web.sh --out DIR  # build into DIR
#   scripts/cmux-next/build-agent-pane-web.sh --entry FILE --out DIR  # another entry for pane.js
#     (the web client's, webviews/src/web-host/main.ts: scripts/cmux-next/build-web-host.sh)
set -eu

ROOT="$(CDPATH='' cd -- "$(dirname -- "$0")/../.." && pwd)"
# Joins an inherited BUN_OPTIONS preload and gives bun a writable temp dir (EACCES on Hetzner slots, run 46063462029).
. "$ROOT/scripts/lib/bun-options.sh"
SRC="$ROOT/webviews/src/agent-session"
OUT="$ROOT/Packages/macOS/CmuxNext/Sources/CmuxNextAgentPane/Resources/agent-pane"
REPORT_DIR="${CMUX_BUNDLE_REPORT_DIR:-}"
MODE=build
ENTRY="$SRC/acpmux/main.tsx"
# --out DIR writes the page into DIR instead (build-web-bundles.sh --out-root, checks).
while [ $# -gt 0 ]; do
  case "$1" in
    --check) MODE=--check ;;
    --out)
      [ $# -ge 2 ] || { echo "error: --out needs a directory" >&2; exit 2; }
      case "$2" in /*) OUT="$2" ;; *) OUT="$PWD/$2" ;; esac
      shift ;;
    --entry)
      [ $# -ge 2 ] || { echo "error: --entry needs a file" >&2; exit 2; }
      case "$2" in /*) ENTRY="$2" ;; *) ENTRY="$PWD/$2" ;; esac
      shift ;;
    *) echo "usage: $0 [--check] [--out DIR] [--entry FILE]" >&2; exit 2 ;;
  esac
  shift
done

command -v bun >/dev/null 2>&1 || { echo "error: bun is required to build the agent pane" >&2; exit 1; }
"$ROOT/scripts/check-webviews-bun-version.sh"

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

cd "$ROOT/webviews"
[ -d node_modules ] || bun install --frozen-lockfile >/dev/null
if [ -n "$REPORT_DIR" ]; then mkdir -p "$REPORT_DIR"; fi

# The pane's strings (acpmux/Localizable.xcstrings -> generated/strings.json, build output). The
# bundle does not inline them: they ship as locales/<code>.js beside index.html, and the <head>
# loader runs English plus the app's language synchronously, before the module (no frame of
# English, no fetch before first paint). The loader is a file too (locales/loader.js).
# build-web-bundles.sh ran the full gen-strings already (CMUX_WEB_BUNDLES_PREPARED): a rerun here would
# rewrite tables the builders beside it read.
[ "${CMUX_WEB_BUNDLES_PREPARED:-0}" = 1 ] || bun scripts/pages/gen-strings.mjs agentPane cloud-env
# githubRefsStore.ts's wasm (gitignored build output) is made here too: a builder run alone (the dev build)
# never runs postinstall. A current file costs one hash (tests/test_web_build_generators.py).
bun scripts/gen-github-refs-wasm.mjs
LOADER="$(bun scripts/pages/split-strings.mjs "$SRC/acpmux/generated/strings.json" "$WORK/locales" __cmuxPaneStrings --loader-file --defer)"

# `shiki` resolves to a trimmed copy (acpmux/shiki): the JavaScript regex engine and
# common languages, not every grammar and the WebAssembly engine. The React Compiler
# runs on first-party sources, as in the Vite dev server; skipped components are listed.
# Dynamic imports (shiki's grammars, KaTeX) become chunks/ beside pane.js, loaded when used.
# --css-inputs lists the stylesheets the pane imports; the bundle drops them, so each must be
# one of the sheets the page's pane.css is written from (checked below).
# --preload-list is empty with --classic: the static chunks are inside pane.js.
# --frame-sites writes chunks/frame-sites.js, the source file behind each stretch of pane.js and its
# chunks (agent-pane/frameSites.mjs): `cmux app chat perf` names a frame owner's file with it.
# These bundles read only the sources and write their own outputs, so they run side by side (the
# build was a serial chain of them): a failure stops the build at the wait below.
# Share one persistent content-addressed React Compiler transform cache across standalone builds,
# web-bundle-matrix.sh, and warm rebuilds on the same host (matching build-web-bundles.sh). An
# explicit caller setting (including empty string to opt out) is preserved.
if [ "${CMUX_VITE_TRANSFORM_CACHE+set}" != set ]; then
  export CMUX_VITE_TRANSFORM_CACHE="${CMUX_CI_CACHE_DIR:-${CI_SHARED_CACHE_DIR:-${XDG_CACHE_HOME:-$HOME/.cache}/cmux}}/webviews-transform-cache"
fi
PIDS=''
(
  if [ -n "$REPORT_DIR" ]; then
    bun scripts/agent-pane/bundle.mjs "$ENTRY" "$SRC/acpmux/shiki" "$WORK/pane/pane.js" --split --classic --css-inputs "$WORK/imported-sheets" --preload-list "$WORK/preload-chunks" --frame-sites "$WORK/pane/chunks/frame-sites.js" --metafile "$REPORT_DIR/agent-pane.json" --artifact-metafile "$REPORT_DIR/agent-pane-artifact-runtime.json"
  else
    bun scripts/agent-pane/bundle.mjs "$ENTRY" "$SRC/acpmux/shiki" "$WORK/pane/pane.js" --split --classic --css-inputs "$WORK/imported-sheets" --preload-list "$WORK/preload-chunks" --frame-sites "$WORK/pane/chunks/frame-sites.js"
  fi
) &
PIDS="$PIDS $!"
# Code highlighting runs in a worker beside the page (conversation/highlightPool.ts): Pierre's
# worker, bundled with the same trimmed shiki. It is the entry point itself because the package
# marks the module side-effect free, so an import of it would be dropped. Both hosts serve it
# with a policy that allows no network.
(
  if [ -n "$REPORT_DIR" ]; then
    bun scripts/agent-pane/bundle.mjs node_modules/@pierre/diffs/dist/worker/worker.js "$SRC/acpmux/shiki" "$WORK/highlight-worker.js" --metafile "$REPORT_DIR/agent-pane-highlight-worker.json"
  else
    bun scripts/agent-pane/bundle.mjs node_modules/@pierre/diffs/dist/worker/worker.js "$SRC/acpmux/shiki" "$WORK/highlight-worker.js"
  fi
) &
PIDS="$PIDS $!"
# An attached image's decode, scale and encode run in a worker beside the page too
# (composer/imagePool.ts), so pasting large screenshots never blocks typing.
(
  if [ -n "$REPORT_DIR" ]; then
    bun scripts/agent-pane/bundle.mjs "$SRC/acpmux/composer/imageWorker.ts" - "$WORK/image-worker.js" --metafile "$REPORT_DIR/agent-pane-image-worker.json"
  else
    bun scripts/agent-pane/bundle.mjs "$SRC/acpmux/composer/imageWorker.ts" - "$WORK/image-worker.js"
  fi
) &
PIDS="$PIDS $!"
# The chat's drawn copy (acpmux/chatSnapshot/boot.ts): a classic script the document runs before
# pane.js; it draws the chat's last frame once the host's `__snapshot/chat.js` (async: the document
# never waits on the host) set the chat's snapshot. Small and with no imports of the pane's.
(
  if [ -n "$REPORT_DIR" ]; then
    bun build "$SRC/acpmux/chatSnapshot/boot.ts" --format=iife --target=browser --minify --outfile "$WORK/chat-snapshot.js" --metafile="$REPORT_DIR/agent-pane-chat-snapshot.json" >/dev/null
  else
    bun build "$SRC/acpmux/chatSnapshot/boot.ts" --format=iife --target=browser --minify --outfile "$WORK/chat-snapshot.js" >/dev/null
  fi
) &
PIDS="$PIDS $!"
# Synchronous instant-typing boot script for prerendered minimal New Tab pages (acpmux/newtab/boot.ts):
# runs right after #nt-boot before deferred pane.js, keeping zero inline <script> for CSP script-src 'self'.
(
  if [ -n "$REPORT_DIR" ]; then
    bun build "$SRC/acpmux/newtab/boot.ts" --format=iife --target=browser --minify --outfile "$WORK/nt-boot.js" --metafile="$REPORT_DIR/agent-pane-nt-boot.json" >/dev/null
  else
    bun build "$SRC/acpmux/newtab/boot.ts" --format=iife --target=browser --minify --outfile "$WORK/nt-boot.js" >/dev/null
  fi
) &
PIDS="$PIDS $!"

# The page's sheets, derived, never a hand-kept list here (a sheet missing from one shipped its
# component unstyled in the app only, and five times this month failed every app build at the check
# below): every sheet the dev server applies, in its order. dev.tsx (the dev server's entry) imports
# the base sheets in the page's order, then main.tsx, whose components import the rest; bundle.mjs
# lists them depth-first as the modules run (cssInImportOrder). A new sheet a component imports
# ships with no change here, after the base sheets, and the app and the dev server agree.
(
  bun scripts/agent-pane/bundle.mjs "$SRC/acpmux/dev.tsx" "$SRC/acpmux/shiki" "$WORK/order/dev.js" --split --css-inputs "$WORK/page-sheets" --css-inputs-only
) &
PIDS="$PIDS $!"
# Tailwind utilities (acpmux/tailwind.css) depend only on source files, so compile in parallel with the JS bundles
# and append last below in the exact same order.
(
  bun scripts/agent-pane/tailwind-css.mjs "$SRC/acpmux/tailwind.css" > "$WORK/tailwind.css"
) &
PIDS="$PIDS $!"
for pid in $PIDS; do wait "$pid"; done
# A sheet's own @import never loads here (mid-sheet in the joined pane.css): the walk
# lists an imported local sheet before its importer, and Tailwind's import is compiled last below.
# Every sheet the pane imports ships (main.tsx's list against the page): dev.tsx imports main.tsx,
# so this holds unless the dev entry stops loading the pane.
perl -e '
  use strict;
  use warnings;
  my ($webviews, $page_list, $imported_list, $out_css) = @ARGV;
  sub strip_sheet {
    my ($path) = @_;
    open my $fh, "<", $path or die "open $path: $!\n";
    my $buf = "";
    while (my $line = <$fh>) {
      $buf .= $line unless $line =~ /^\@import /;
    }
    close $fh;
    return $buf;
  }
  my $all = "";
  open my $pfh, "<", $page_list or die "open $page_list: $!\n";
  while (my $sheet = <$pfh>) {
    chomp $sheet;
    next if $sheet eq "" || $sheet eq "src/agent-session/acpmux/tailwind.css";
    $all .= strip_sheet("$webviews/$sheet");
  }
  close $pfh;
  open my $ofh, ">", $out_css or die "open $out_css: $!\n";
  print {$ofh} $all;
  close $ofh;
  open my $ifh, "<", $imported_list or die "open $imported_list: $!\n";
  while (my $sheet = <$ifh>) {
    chomp $sheet;
    next if $sheet eq "";
    my $one = strip_sheet("$webviews/$sheet");
    if (index($all, $one) < 0) {
      print STDERR "error: the agent pane imports webviews/$sheet but the page\x27s styles (dev.tsx\x27s sheets) leave it out\n";
      exit 1;
    }
  }
  close $ifh;
' "$ROOT/webviews" "$WORK/page-sheets" "$WORK/imported-sheets" "$WORK/styles.css"
if grep -n '^@import ' "$WORK/styles.css" >&2; then
  echo "error: an @import reached the agent pane's styles, where it never loads; inline the sheet in build-agent-pane-web.sh" >&2
  exit 1
fi
# Tailwind utilities last (acpmux/tailwind.css): compiled over the classes the pane's sources use.
cat "$WORK/tailwind.css" >> "$WORK/styles.css"
# FOCUS-RING: every `:focus-visible` asks whether the keyboard earned the ring, as in the Vite build
# (postcss.config.mjs, which this joined sheet never reads).
bun scripts/postcss/gate-css.mjs "$WORK/styles.css"
# The sources' comments and redundant whitespace stay out of the page's sheet (tokenized by every
# renderer before the first style pass); rules and their order are untouched (agent-pane/paneCssComments.mjs).
bun scripts/agent-pane/paneCssComments.mjs "$WORK/styles.css"

# Same-origin script files only (no inline script, no eval; WebAssembly compiles for Ondine's Mermaid diagrams), same-origin and inline style. No connection of its own: the
# host's native transport (AgentPaneTransport) carries acpmux. No remote loads. Frames show only loopback web
# pages (URL+AgentPanePreview.swift keeps the same hosts) and the render frame
# (a render card; AgentPaneRenderFrame.swift). The page host sends the same
# script-src (PageDescriptor.agent, test/fixtures/agent-page-csp.txt).
CSP="default-src 'none'; script-src 'self' 'wasm-unsafe-eval'; style-src 'self' 'unsafe-inline'; img-src data:; media-src 'self'; font-src data:; connect-src 'none'; frame-src cmux-agent://render cmux-page://cmux.agent/__artifact http://localhost:* http://127.0.0.1:* https://localhost:* https://127.0.0.1:*"

perl -pe 's/[ \t]+$//' "$WORK/styles.css" > "$WORK/pane.css"
# The chat's drawn copy draws in a shadow root under pane.css too, plus its `html`, `body` and `:root`
# rules rewritten for the copy's stand-ins (chatSnapshot/shared.ts shadowSelector), a small file.
bun scripts/agent-pane/snapshotCss.mjs "$WORK/pane.css" "$WORK/pane-copy.css"
# Each sheet is linked by its content (`?h=`): the page host lets Chromium keep an answer so named
# (cmux_page_path.h IsContentHashedQuery), and Blink gives every page that links it the one parse.
content_hash() { shasum -a 256 "$1" | cut -c1-16; }
PANE_CSS="pane.css?h=$(content_hash "$WORK/pane.css")"
COPY_CSS="pane-copy.css?h=$(content_hash "$WORK/pane-copy.css")"
# pane.js too: a WebKit pane reloaded onto other web (a web update, a hot-verify look's overlay) kept running
# the pane.js it had cached under the same name, under the new index.html, and imported chunks the new web does
# not have: New Tab drew blank ("Importing a module script failed", cmux#64758). A new pane.js is a new URL.
PANE_JS="pane.js?h=$(content_hash "$WORK/pane/pane.js")"
NT_BOOT_JS="nt-boot.js?h=$(content_hash "$WORK/nt-boot.js")"
NT_CRITICAL_CSS="$(bun scripts/agent-pane/prerenderNewTab.mjs --css)"
NT_BOOT_HTML="$(bun scripts/agent-pane/prerenderNewTab.mjs --html)"

{
  printf '<!doctype html>\n<html lang="en">\n<head>\n'
  printf '<meta charset="utf-8" />\n'
  printf '<meta http-equiv="Content-Security-Policy" content="%s" />\n' "$CSP"
  printf '<meta name="viewport" content="width=device-width, initial-scale=1" />\n'
  printf '<title>cmux Agent</title>\n'
  # pane.js is one classic script (bundle.mjs --classic): V8 serves a classic script from its code cache on a
  # warm load and never an ES module (docs: scripts/measure/pane-compile-ab.mjs). Preload it while the
  # prerendered New Tab boot markup and styles paint; defer executes locales/en.js -> locales/loader.js -> pane.js
  # in order without blocking first paint or #nt-boot-input focus.
  printf '<link rel="preload" as="script" href="%s" />\n' "$PANE_JS"
  printf '%s\n' "$LOADER"
  # The styles are a file, not a <style>: every chat page of the renderer shares one parsed sheet
  # (Blink keeps a linked sheet's parsed rules in its memory cache), where each page parsed its own
  # copy of the whole <style> and kept its text (bench/chat-pages-memory.bench.ts CSS=inline). The id
  # names it for the chat's drawn copy (chatSnapshot/paint.ts), which links data-copy beside it.
  printf '<link rel="stylesheet" id="cmux-pane-styles" href="%s" data-copy="%s" />\n' "$PANE_CSS" "$COPY_CSS"
  printf '<style id="cmux-nt-critical">%s</style>\n' "$NT_CRITICAL_CSS"
  # Prerendered minimal New Tab overlay (#nt-boot, hidden on chat tabs) + external boot script run before
  # deferred pane.js so cold New Tab opens focus and accept typing at HTML parse time. Chat tabs keep
  # __snapshot/chat.js + chat-snapshot.js unchanged.
  printf '</head>\n<body>\n%s\n<script src="%s"></script>\n<main id="root"></main>\n<script async src="__snapshot/chat.js"></script>\n<script src="chat-snapshot.js"></script>\n<script defer src="%s"></script>\n</body>\n</html>\n' "$NT_BOOT_HTML" "$NT_BOOT_JS" "$PANE_JS"
} | perl -pe 's/[ \t]+$//' > "$WORK/index.html"

# KaTeX's rules and fonts load with KaTeX, only when a reply draws math (conversation/Math.tsx,
# katexStylePlugin.mjs): never in the page's pane.css, always in a chunk.
if grep -q 'KaTeX_Main' "$WORK/pane.css"; then
  echo "error: KaTeX's stylesheet reached the page's pane.css; it loads with KaTeX (katexStylePlugin.mjs)" >&2
  exit 1
fi
if ! grep -lq 'KaTeX_Main' "$WORK"/pane/chunks/*.js; then
  echo "error: no chunk carries KaTeX's stylesheet (katexStylePlugin.mjs)" >&2
  exit 1
fi
if find "$WORK/pane/chunks" -maxdepth 2 \( -name '*.css' -o -name '*.css.map' \) | grep -q .; then
  echo "error: stray chunk CSS left in $WORK/pane/chunks (agent-pane/bundle.mjs must drop .css outputs)" >&2
  exit 1
fi
# Settings (ChatFontChunkReader.swift) serves chat UI font previews from agent-pane/chunks/
# instead of bundling a second copy of the 11 .woff2 files in CmuxNextPages.
for font in "$ROOT"/webviews/src/agent-session/acpmux/chatFonts/*.woff2; do
  stem="$(basename "$font" .woff2)"
  if ! grep -lq 'data:font/woff2;base64,' "$WORK"/pane/chunks/"$stem"-*.js 2>/dev/null; then
    echo "error: agent-pane chunks missing chat font chunk for $stem (ChatFontChunkReader relies on it)" >&2
    exit 1
  fi
done

if [ "$MODE" = "--check" ]; then
  echo "agent pane web bundle builds"
  exit 0
fi

mkdir -p "$OUT"
cp "$WORK/index.html" "$OUT/index.html"
cp "$WORK/pane.css" "$OUT/pane.css"
cp "$WORK/pane-copy.css" "$OUT/pane-copy.css"
cp "$WORK/pane/pane.js" "$OUT/pane.js"
rm -rf "$OUT/chunks"
cp -R "$WORK/pane/chunks" "$OUT/chunks"
cp "$WORK/highlight-worker.js" "$OUT/highlight-worker.js"
cp "$WORK/image-worker.js" "$OUT/image-worker.js"
cp "$WORK/chat-snapshot.js" "$OUT/chat-snapshot.js"
cp "$WORK/nt-boot.js" "$OUT/nt-boot.js"
rm -rf "$OUT/locales"
cp -R "$WORK/locales" "$OUT/locales"
echo "wrote $OUT/index.html ($(wc -c < "$OUT/index.html" | tr -d ' ') bytes) pane.js ($(wc -c < "$OUT/pane.js" | tr -d ' ') bytes) and $(ls "$OUT/chunks" | wc -l | tr -d ' ') chunks"
