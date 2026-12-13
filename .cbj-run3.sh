cd webviews
st=0
for busy in 0 24; do
  echo "=== busy=$busy"
  FLOW_TRACE="clear draft" FLOW_BUSY=$busy CMUX_BROWSER_TESTS=1 timeout 1500 bun test test/chat-flow-shift-budget-browser.test.ts -t "typing|send|attachment|background" > /tmp/f.log 2>&1 || st=1
  grep -E "^flow-shift|\(fail\)|^cls-sources|^trace" /tmp/f.log | grep -v seeded | grep -vE "stray 0px composer 0px cls (0|0\.000[0-9]+|null) *$" | cut -c1-400 | head -150
done
exit $st
