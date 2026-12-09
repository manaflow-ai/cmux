#!/usr/bin/env bash
# Scratch CI job (not committed): the new browser test, then a before/after dark gallery of both composer surfaces.
set -uo pipefail
cd webviews
OUT="${FAST_CHECKS_OUT:-/tmp/cn-out}"
mkdir -p "$OUT"
bun run protocol:codegen > /dev/null 2>&1
node scripts/pages/gen-strings.mjs > /dev/null 2>&1
CMUX_BROWSER_TESTS=1 bun test test/composer-narrow-no-overlap.browser.test.ts > "$OUT/test.log" 2>&1
status=$?
tail -60 "$OUT/test.log"
serve() {
  ./node_modules/.bin/vp dev --config vite.config.gallery-dev.ts --port 5791 --host 127.0.0.1 --strictPort > "$OUT/vite-$1.log" 2>&1 &
  VITE=$!
  for _ in $(seq 1 120); do curl -sf http://127.0.0.1:5791/gallery/ > /dev/null && return 0; sleep 1; done
  echo "gallery server did not start"; return 1
}
serve after && bun .cn-scratch/gallery.mjs shoot "$OUT" after 5791 | tail -2
kill "$VITE" 2> /dev/null; wait "$VITE" 2> /dev/null
# Before: the base's sources, keeping the gallery fixture (the long-run state) and the new, then-unused files.
mkdir -p /tmp/cn-base && tar -xzf .cn-scratch/base.tgz -C /tmp/cn-base && cp -R /tmp/cn-base/webviews/src/. src/
git status --short src | head -20
serve before && bun .cn-scratch/gallery.mjs shoot "$OUT" before 5791 | tail -2
kill "$VITE" 2> /dev/null; wait "$VITE" 2> /dev/null
bun .cn-scratch/gallery.mjs sheet "$OUT"
ls -R "$OUT" | head -60
exit $status
