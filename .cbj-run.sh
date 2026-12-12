cd webviews
for busy in 0 24; do
  echo "=== busy=$busy"
  FLOW_BUSY=$busy CMUX_BROWSER_TESTS=1 timeout 1500 bun test test/chat-flow-shift-budget-browser.test.ts > /tmp/f.log 2>&1
  grep -E "^flow-shift|\(pass\)|\(fail\)|error:" /tmp/f.log | grep -v seeded | cut -c1-300
  grep -E "\(fail\)" /tmp/f.log | head -3
  tail -5 /tmp/f.log
done
exit 0
