set +e
cd webviews
T0=$(date +%s); (bun install --frozen-lockfile >/tmp/bi.log 2>&1 || bun install >/tmp/bi.log 2>&1); echo "INSTALL_S $(( $(date +%s)-T0 )) rc=$?"; tail -3 /tmp/bi.log
for f in fast-hotpaths.bench.ts session-store-change.bench.ts edit-turns-stream.bench.ts agent-activity-filter-typing.bench.ts agent-activity-groups.bench.ts agent-activity-scrub.bench.ts live-turn-rows.bench.ts markdown-estimate-lex.bench.ts transcript-view-rows.bench.ts god-length-curve.bench.ts page-row-store.bench.ts state-growth.bench.ts million-event-chat.bench.ts search-engine.bench.ts model-picker-search.bench.ts artifact-version-lookup.bench.ts height-index.bench.ts inline-text-hasmarks.bench.ts intl-formatters.bench.ts older-page-scale.bench.ts; do
  S=$(date +%s%N); timeout 240 bun bench/$f > /tmp/o.txt 2>&1; rc=$?; E=$(( ($(date +%s%N)-S)/1000000 ))
  echo "=== $f ms=$E rc=$rc rows=$(grep -c '^PERF_ROW' /tmp/o.txt)"; grep -v '^PERF_ROW' /tmp/o.txt | tail -6; grep '^PERF_ROW' /tmp/o.txt | head -3
done
