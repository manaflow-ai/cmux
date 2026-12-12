# Usage: bash .cbj-run2.sh base|head  (base: the source before #81320, the tests as here)
cd webviews
if [ "$1" = base ]; then git apply -R ../.cbj-81320.patch || exit 9; fi
st=0
for busy in 0 24; do
  echo "=== $1 busy=$busy"
  FLOW_BUSY=$busy CMUX_BROWSER_TESTS=1 timeout 1500 bun test test/chat-flow-shift-budget-browser.test.ts > /tmp/f.log 2>&1 || st=1
  grep -E "^flow-shift|\(pass\)|\(fail\)" /tmp/f.log | grep -v seeded | grep -vE "stray 0px composer 0px cls (0|0\.000[0-9]+|null) *$" | cut -c1-300
done
exit $st
