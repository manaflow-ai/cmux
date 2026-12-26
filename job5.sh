cd cloud-ts; which bun || export PATH=$HOME/.bun/bin:$PATH; bun --version; bun install --frozen-lockfile 2>&1 | tail -2
echo "== types"; bunx tsc --noEmit -p . 2>&1 | head -20
echo "== after"; bun test test/spare-silent.test.ts test/move-spare.test.ts test/pool-not-made.test.ts test/pool-retry.test.ts test/move.test.ts test/move-failure.test.ts test/cmux-moves.test.ts 2>&1 | grep -E "^\(|pass$|fail$|error:|Expected|Received|^ *at .*test" | tail -90
echo "== rest"; bun test 2>&1 | grep -E "^\(fail|pass$|fail$|^Ran" | tail -40
echo DONE5
