# Temporary: run the send-motion test N times with traces (not committed).
cd webviews
for i in $(seq 1 ${N:-10}); do
  CMUX_WEB_TEST_RETRY_BUDGET=0 CMUX_MOTION_CONTRACT_OUT=/tmp/mc-$i.json CMUX_BROWSER_TESTS=1 CMUX_WEB_TEST_FILES='test/agent-pane-send-motion-contract.test.ts' bash ../scripts/ci/run-webviews-tests.sh > /tmp/run-$i.log 2>&1; echo "RUN $i rc=$?"
  grep -aE '^\(fail\)|^\(pass\)' /tmp/run-$i.log | sed "s/^/RUN $i /" | cut -c1-140
  [ -f /tmp/mc-$i.json ] && bun test/zz-motion-dump.ts /tmp/mc-$i.json | sed "s/^/RUN $i /"
done
