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
# A control: an existing gallery browser test on the same worker.
CMUX_BROWSER_TESTS=1 bun test test/composer-hat-right-column.browser.test.ts > "$OUT/control.log" 2>&1
echo "control exit $?"; tail -15 "$OUT/control.log"
# The failing import, fetched directly from a fresh server, to see its error.
./node_modules/.bin/vp dev --config vite.config.gallery-dev.ts --port 5792 --host 127.0.0.1 --strictPort > "$OUT/vite-probe.log" 2>&1 &
P=$!
for _ in $(seq 1 90); do curl -sf http://127.0.0.1:5792/gallery/ > /dev/null && break; sleep 1; done
curl -s -o /dev/null -w "agentPane.ts %{http_code}\n" http://127.0.0.1:5792/gallery/src/gallery/frame/agentPane.ts
curl -s http://127.0.0.1:5792/gallery/src/gallery/frame/agentPane.ts | head -c 600; echo
tail -20 "$OUT/vite-probe.log"
kill $P 2> /dev/null; wait $P 2> /dev/null
serve() {
  ./node_modules/.bin/vp dev --config vite.config.gallery-dev.ts --port 5791 --host 127.0.0.1 --strictPort > "$OUT/vite-$1.log" 2>&1 &
  VITE=$!
  for _ in $(seq 1 120); do curl -sf http://127.0.0.1:5791/gallery/ > /dev/null && return 0; sleep 1; done
  echo "gallery server did not start"; return 1
}
if [ "${SHOTS:-1}" = 1 ]; then serve after && bun .cn-scratch/gallery.mjs shoot "$OUT" after 5791 | tail -2
kill "$VITE" 2> /dev/null; wait "$VITE" 2> /dev/null
fi
# Before: the base's sources, keeping the gallery fixture (the long-run state) and the new, then-unused files.
mkdir -p /tmp/cn-base && tar -xzf .cn-scratch/base.tgz -C /tmp/cn-base && cp -R /tmp/cn-base/webviews/src/. src/
git status --short src | head -20
serve before && bun .cn-scratch/gallery.mjs shoot "$OUT" before 5791 | tail -2
kill "$VITE" 2> /dev/null; wait "$VITE" 2> /dev/null
bun .cn-scratch/gallery.mjs sheet "$OUT"
ls -R "$OUT" | head -60
echo "TEST_STATUS=$status"; exit 0
