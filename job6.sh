cd cloud-ts; bun install --frozen-lockfile 2>&1 | tail -1
f() { grep -E "^\((pass|fail)\) .*(spare|machine connects|never answers|cut off)|^ *[0-9]+ (pass|fail)|error:|Expected|Received" | tail -45; }
echo "== types after"; node_modules/.bin/tsc --noEmit -p . 2>&1 | grep -E "error TS" | head -20
echo "== after"; bun test test/spare-silent.test.ts test/move-spare.test.ts test/cmux-moves.test.ts test/pool-not-made.test.ts 2>&1 | f
git diff HEAD~1 HEAD -- server/control/src/control.ts server/control/src/features/move.ts > /tmp/z.patch; (cd .. && git apply -R /tmp/z.patch) && echo reversed
sed -i 's/^const SPARE_HOLD_MS/export const SPARE_LINK_MS = 10_000, SPARE_MAKE_MS = 20_000;\nconst SPARE_HOLD_MS/; s/^  poolClock?: PoolClock;/&\n  spareClock?: any;/' server/control/src/control.ts
echo "== types before"; node_modules/.bin/tsc --noEmit -p . 2>&1 | grep -E "error TS" | head -20
echo "== before"; timeout 600 bun test --timeout 70000 test/spare-silent.test.ts test/move-spare.test.ts 2>&1 | f
echo DONE6
