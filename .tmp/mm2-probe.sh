#!/bin/bash
# probe SHA: make a wt worktree at SHA, install, run default-wave; print verdict line
export TMPDIR=/mnt/lane-data/checkouts/cmux/lane--ci14-web-react-reds/.tmp
sha=$1; s=${sha:0:10}
dir=/mnt/lane-data/checkouts/cmux/lane--ci14-mm2-p-$s
[ -d $dir ] || wt new cmux lane/ci14-mm2-p-$s --topic mm2-probe --from $sha > $TMPDIR/mm2-p-$s.wt.log 2>&1
cd $dir/webviews || { echo "$s NOWT"; exit; }
head=$(git rev-parse --short=10 HEAD)
[ -d node_modules/jsdom ] || bun install --frozen-lockfile > /dev/null 2>&1
out=$(timeout 300 bun test --timeout 60000 test/thread-minimap-default-wave.test.tsx 2>&1)
echo "$out" > $TMPDIR/mm2-p-$s.log
echo "$s head=$head $(echo "$out" | grep -E '^ *[0-9]+ (pass|fail)' | tr '\n' ' ') $(echo "$out" | grep -c '(fail) the wave moves no row')"
