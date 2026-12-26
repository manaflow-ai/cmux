cd cloud-ts; bun install --frozen-lockfile 2>&1 | tail -1
bun test test/spare-silent.test.ts test/move-spare.test.ts test/cmux-moves.test.ts 2>&1 | grep -E "^\((pass|fail)|^ *[0-9]+ (pass|fail)|^error|Expected|Received"
node_modules/.bin/tsc --noEmit -p . 2>&1 | grep -E "control.ts|move.ts|spare-silent|move-spare" ; echo "== whole"
bun test 2>&1 | grep -E "^\(fail|^ *[0-9]+ (pass|fail)"; echo DONE9
