set -o pipefail
cd webviews
M=src/agent-session/acpmux/threadMinimap
rc=0
bunx vp fmt --check $M > /tmp/f.log 2>&1; f=$?; echo "FMT_EXIT=$f"; [ $f = 0 ] || { tail -5 /tmp/f.log; rc=1; }
bun test $M > /tmp/t.log 2>&1; t=$?; echo "TEST_EXIT=$t"; tail -4 /tmp/t.log; [ $t = 0 ] || rc=1
NODE_OPTIONS=--max-old-space-size=8192 bun run typecheck > /tmp/c.log 2>&1; c=$?; echo "TYPECHECK_EXIT=$c"; [ $c = 0 ] || { grep -E "error" /tmp/c.log | head -15; tail -5 /tmp/c.log; rc=1; }
mkdir -p /tmp/mc-out
bun scripts/gallery/capture-states.mjs mc-spec-after.json /tmp/mc-out > /tmp/a.log 2>&1; echo "AFTER_EXIT=$?"; tail -3 /tmp/a.log
cp mc-orig/ThreadMinimap.txt $M/ThreadMinimap.tsx && cp mc-orig/ScrollMap.txt $M/ScrollMap.tsx
bun scripts/gallery/capture-states.mjs mc-spec-before.json /tmp/mc-out > /tmp/b.log 2>&1; echo "BEFORE_EXIT=$?"; tail -3 /tmp/b.log
echo MCB64BEGIN; tar -C /tmp/mc-out -cz . | base64 -w0; echo; echo MCB64END
exit $rc
