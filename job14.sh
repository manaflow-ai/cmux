python3 -B -m unittest scripts/cmux-next/test_cmux_platform_prod_logs.py 2>&1 | tail -4
cd cloud-ts; bun install --frozen-lockfile 2>&1 | tail -1
bun test test/spare-silent.test.ts test/move-spare.test.ts test/cmux-moves.test.ts 2>&1 | grep -E "^\(|^ *[0-9]+ (pass|fail)|^error|Expected|Received"
echo "== types"; node_modules/.bin/tsc --noEmit -p . 2>&1 | grep -E "control.ts|move.ts|spare|team.ts"
B=node_modules/.bin/biome; [ -x $B ] && $B check $(cd ..; git diff HEAD~1 --name-only 2>/dev/null) server/control/src/control.ts server/edge/src/team.ts server/control/src/features/move.ts test/spare-silent.test.ts test/move-spare.test.ts 2>&1 | tail -15
(cd ..; git apply -R zoe-fu-src.txt) && echo "== without the change" && bun test test/spare-silent.test.ts test/move-spare.test.ts 2>&1 | grep -E "^\(fail|^ *[0-9]+ (pass|fail)"; (cd ..; git apply zoe-fu-src.txt); echo "== whole"; timeout 900 bun test 2>&1 | grep -E "^\(fail|^ *[0-9]+ (pass|fail)"; echo DONE11
