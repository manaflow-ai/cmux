#!/bin/bash
# Bigchat ablation, one variant per part turned off. Fails loudly if the build fails.
set -uo pipefail
cd cmux-tui
out=${FAST_CHECKS_OUT:-/tmp/ablate-out}; mkdir -p "$out"
if ! cargo test --locked --profile gate -p acpmux --test duress_daemon --no-run >"$out/build.log" 2>&1; then
  echo "BUILD-FAILED"; grep -E "^error|error:|signal|Killed|memory" "$out/build.log" | head -40; tail -40 "$out/build.log"; exit 1
fi
echo BUILD-OK
fail=0
for off in none cpu readers memoryhigh fork resend outbox watch+team gauges; do
  o=$off; [ "$off" = none ] && o=
  echo "=== off=$off"
  d="$out/off-$off"; mkdir -p "$d"
  FAST_CHECKS_OUT="$d" ACPMUX_DURESS=1 ACPMUX_DURESS_BIGCHAT_OFF="$o" ACPMUX_DURESS_LEGS=bigchat \
    timeout 420 cargo test --locked --profile gate -p acpmux --test duress_daemon -- --ignored --nocapture duress_bench legs=bigchat >"$d/run.log" 2>&1 || { echo "RUN-FAILED off=$off rc=$?"; fail=1; }
  grep -E "DURESS-SUMMARY|panicked" "$d/run.log" | head -5
  [ -f "$d/duress-bench.json" ] && echo "JSON off=$off $(base64 -w0 < "$d/duress-bench.json" | wc -c)B" && \
    python3 -c "import json,sys;r=json.load(open(sys.argv[1]));print('ROWS',json.dumps([{k:l.get(k) for k in ('leg','summary')} for l in r.get('legs',[])])[:1500])" "$d/duress-bench.json" 2>&1 | head -3
done
[ -f "$out/off-none/duress-bench.json" ] && { echo BENCH-JSON-BEGIN; cat "$out/off-none/duress-bench.json"; echo BENCH-JSON-END; }
echo ABLATE-DONE
exit $fail
