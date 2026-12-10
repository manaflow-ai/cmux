#!/bin/sh
# Builds cmux.com/next's chat demo (web/public/next/live/chat/) from feat-cmux-next's real agent pane.
# The live demo (app/[locale]/(landing)/next/live-demo/chat-frame.tsx) frames it.
#
#   build.sh CHECKOUT OUT        # e.g. build.sh ~/src/cmux-pin web/public/next/live/chat
#
# CHECKOUT is a full checkout of manaflow-ai/cmux at the pinned commit (PIN beside this script),
# with webviews/node_modules installed (bun install --frozen-lockfile). The entry (main.ts,
# trajectory.ts) goes in as webviews/src/next-live-demo/, then the app's own pane build
# (scripts/cmux-next/build-agent-pane-web.sh --entry) writes the page; this script changes only what
# a static page with no host needs, as build-web-host.sh does for the web client:
# - web-theme.js: WebTheme.swift's bootstrap script (the app injects it at document start), before pane.js.
# - no __snapshot/chat.js (a path only the app's page host answers).
set -eu
HERE="$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)"
ROOT="$(CDPATH='' cd -- "$1" && pwd)"
case "$2" in /*) OUT="$2" ;; *) OUT="$PWD/$2" ;; esac
PIN="$(cat "$HERE/PIN")"
[ "$(git -C "$ROOT" rev-parse HEAD)" = "$PIN" ] || { echo "error: $ROOT is not at $PIN" >&2; exit 1; }

mkdir -p "$ROOT/webviews/src/next-live-demo"
cp "$HERE/main.ts" "$HERE/trajectory.ts" "$ROOT/webviews/src/next-live-demo/"
rm -rf "$OUT"
"$ROOT/scripts/cmux-next/build-agent-pane-web.sh" --entry "$ROOT/webviews/src/next-live-demo/main.ts" --out "$OUT"

(cd "$ROOT/webviews" && bun -e 'import { readWebThemeBootstrap } from "./dev-server/galleryHost.ts"; process.stdout.write(readWebThemeBootstrap())') > "$OUT/web-theme.js"
# The demo's words are English: the locale loader takes the app's language over the browser's.
printf '\nwindow.__cmuxAppLanguage = "en";\n' >> "$OUT/web-theme.js"
INDEX="$OUT/index.html"
grep -q '<script async src="__snapshot/chat.js"></script>' "$INDEX" || { echo "error: no __snapshot/chat.js script to drop" >&2; exit 1; }
perl -0pi -e '
  s{<script async src="__snapshot/chat.js"></script>\n}{};
  s{<title>cmux Agent</title>}{<title>cmux</title>\n<script src="web-theme.js"></script>};
' "$INDEX"
# Keep only what the page loads (KEEP beside this script: every file a Chromium run of the page
# requested, the turn played and at its end), so the site ships the files the demo uses, not
# every locale and chunk. A file KEEP names that the build no longer writes fails the build: run
# the page again and record KEEP anew. Without KEEP the whole build stays.
if [ -f "$HERE/KEEP" ]; then
  (cd "$OUT" && find . -type f | sed 's#^./##' | while IFS= read -r file; do
    grep -qxF "$file" "$HERE/KEEP" || rm "$file"
  done && find . -type d -empty -delete)
  while IFS= read -r file; do [ -f "$OUT/$file" ] || { echo "error: $file is gone from the build; record KEEP again" >&2; exit 1; }; done < "$HERE/KEEP"
fi
echo "chat demo: $OUT ($(du -sh "$OUT" | cut -f1))"
