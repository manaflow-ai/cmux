command -v bun >/dev/null || { echo "NO BUN"; exit 97; }; [ -f zoe-own-src.txt ] || { echo "NO PATCH"; exit 98; }
cd cloud-ts; bun install --frozen-lockfile 2>&1 | tail -1
T="test/move-own-folder.test.ts test/cmux-moves.test.ts test/move.test.ts test/move-transcript-restore.test.ts test/move-transcript-symlink.test.ts test/move-steps.test.ts test/move-failure.test.ts test/move-upload.test.ts test/cmux-bridge-acpmux-socket.test.ts"
echo "== with"; bun test $T 2>&1 | grep -E "^\((fail|pass)|^ *[0-9]+ (pass|fail)$|^error|Expected|Received|^ +at .*own-folder"
echo "== types"; node_modules/.bin/tsc --noEmit -p . 2>&1 | grep -E "error" | cut -c1-200
echo "== biome"; (cd ..; B=$(ls node_modules/.bin/biome cloud-ts/node_modules/.bin/biome 2>/dev/null | head -1); [ -n "$B" ] && $B check cloud-ts/test/move-own-folder.test.ts cloud-ts/packages/client/src/move.ts cloud-ts/packages/client/src/move-git.ts cloud-ts/apps/cmux-bridge/src/moves.ts cloud-ts/apps/cmux-bridge/src/acpmux.ts 2>&1 | tail -30 || echo "no biome")
(cd ..; git apply -R zoe-own-src.txt) || exit 98; echo "== without"; bun test test/move-own-folder.test.ts 2>&1 | grep -E "^\((fail|pass)|^ *[0-9]+ (pass|fail)$|^error"
node_modules/.bin/tsc --noEmit -p . 2>&1 | grep -E "error" | grep -v own-folder | cut -c1-200 | sed "s/^/BASE /"
(cd ..; git apply zoe-own-src.txt) || exit 98; echo DONE24
