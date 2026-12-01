#!/bin/bash
# bisect probe: thread-minimap-default-wave "the wave moves no row" and "Previous Turn" cases
export TMPDIR=/mnt/lane-data/checkouts/cmux/lane--ci14-web-react-reds/.tmp
cd /mnt/lane-data/checkouts/cmux/lane--ci14-minimap-reds-2/webviews || exit 125
out=$(timeout 240 bun test test/thread-minimap-default-wave.test.tsx 2>&1)
echo "$out" | grep -E '^\((pass|fail)\)' | sed "s/^/[$(git rev-parse --short HEAD)] /" >> $TMPDIR/mm2-bisect.log
echo "$out" | grep -qE '^ *[0-9]+ pass' || exit 125
echo "$out" | grep -q '(fail) the wave moves no row' && exit 1
echo "$out" | grep -q '(fail) a long chat with no experiment override' && exit 1
exit 0
