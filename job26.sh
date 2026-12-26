command -v bun >/dev/null || { echo "NO BUN"; exit 97; }; cd cloud-ts; bun install --frozen-lockfile 2>&1 | tail -1; G="^\((fail|pass)|^ *[0-9]+ (pass|fail)$|^error|Expected|Received|timeout"
echo "== with"; bun test test/move-own-folder.test.ts test/cmux-moves.test.ts test/move.test.ts test/move-steps.test.ts 2>&1 | grep -E "$G"
echo "== types"; node_modules/.bin/tsc --noEmit -p . 2>&1 | grep error | cut -c1-110
cp apps/cmux-bridge/src/moves.ts /tmp/m.ts; cp ../zoe-moves-without.ts apps/cmux-bridge/src/moves.ts; echo "== without the ask"; bun test test/move-own-folder.test.ts 2>&1 | grep -E "$G"; cp /tmp/m.ts apps/cmux-bridge/src/moves.ts
echo "== whole"; timeout 1800 bun test > /tmp/zoe-f.$$ 2>&1; grep -E "^\(fail|^ *[0-9]+ (pass|fail)$" /tmp/zoe-f.$$ | sort -u | cut -c1-150; echo DONE26
