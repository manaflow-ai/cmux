cd webviews
st=0
for busy in ${BUSY_LIST:-0 24}; do
  echo "=== busy=$busy"
  FLOW_TRACE="${FLOW_TRACE_STEP:-send two hours on}" FLOW_BUSY=$busy CMUX_BROWSER_TESTS=1 timeout 900 bun test test/chat-flow-shift-budget-browser.test.ts -t "${FLOW_ONLY:-timestamp}" > /tmp/f.log 2>&1 || st=1
  grep -E "^flow-shift|\(fail\)|^trace|failed:" /tmp/f.log | grep -v seeded | cut -c1-700 | head -200
  grep -cE "\(pass\)" /tmp/f.log
done
exit $st
