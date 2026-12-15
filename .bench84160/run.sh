set -uo pipefail
cd webviews && bun install --frozen-lockfile >/dev/null 2>&1
bun test src/pages/artifacts/lineDiff.test.ts 2>&1 | tail -15
echo "== lint/fmt"; ./node_modules/.bin/vp lint src/pages/artifacts/lineDiff.ts src/pages/artifacts/lineDiff.test.ts 2>&1 | tail -2; ./node_modules/.bin/vp fmt --check src/pages/artifacts/lineDiff.ts src/pages/artifacts/lineDiff.test.ts 2>&1 | tail -2
echo "== typecheck"; bun run protocol:codegen >/dev/null 2>&1; ./node_modules/.bin/vp check --no-fmt --no-lint > /tmp/tc.log 2>&1; echo "typecheck exit $?"; tail -1 /tmp/tc.log
cd ../.bench84160; cp ../webviews/src/pages/artifacts/lineDiff.ts ./final.ts
echo "== fuzz base vs final"; bun fuzz.ts ./base.ts ./final.ts
echo "== randomized vs pr head before"; bun dbg.ts
nproc; uptime
for round in 1 2 3 4 5 6 7; do for f in base.ts final.ts; do echo "== round $round $f"; bun bench.ts ./$f 5; done; done
uptime
