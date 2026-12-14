set -u
cd Native/OptChat/optchat-chief
cargo test -q --test subagent_waiting --test kept_session_after_cancel --no-run 2>&1 | tail -3
fails=0; runs=0
for i in $(seq 1 ${ROUNDS:-12}); do
  for k in $(seq 1 ${PAR:-8}); do
    ( cargo test -q --test subagent_waiting --test kept_session_after_cancel > /tmp/stress-$i-$k.log 2>&1 || echo FAIL > /tmp/stress-$i-$k.fail ) &
  done
  wait
  for k in $(seq 1 ${PAR:-8}); do runs=$((runs+2)); if [ -e /tmp/stress-$i-$k.fail ]; then fails=$((fails+1)); grep -E "panicked|^test .* FAILED|---- " /tmp/stress-$i-$k.log | head -6; fi; done
done
echo "STRESS runs=$runs failed_invocations=$fails"
[ $fails -eq 0 ]
