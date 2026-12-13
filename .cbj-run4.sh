FLOW_TRACE_STEP="${FLOW_TRACE_STEP:-clear draft}"
cd webviews
st=0
for busy in 0 24; do
  echo "=== busy=$busy"
  FLOW_TRACE="${FLOW_TRACE_STEP:-}" FLOW_BUSY=$busy CMUX_BROWSER_TESTS=1 timeout 1500 bun test test/chat-flow-shift-budget-browser.test.ts > /tmp/f.log 2>&1 || st=1
  grep -E "^flow-shift|\(fail\)|^trace|^ +\+|^ +-|failed:" /tmp/f.log | grep -v seeded | grep -vE "stray 0px composer 0px cls (0|0\.000[0-9]+|null) *$" | cut -c1-500 | head -120
  grep -cE "\(pass\)" /tmp/f.log
  if grep -q "(unnamed)" /tmp/f.log; then grep -inE "error|timed out|timeout|hook" /tmp/f.log | head -25 | cut -c1-400; fi
done
exit $st
