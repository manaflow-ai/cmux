#!/bin/bash
set -u
cd cmux-tui
export ACPMUX_DURESS=1 ACPMUX_DURESS_CAP_SECS=120
cargo test -p acpmux --release --test duress_daemon --no-run 2>&1 | tail -3
for off in "" fork resend watch+team outbox gauges readers memoryhigh cpu; do
  echo "=== ABLATE off=[$off]"
  ACPMUX_DURESS_BIGCHAT_OFF="$off" ACPMUX_DURESS_LEGS=bigchat cargo test -p acpmux --release --test duress_daemon -- --ignored --nocapture duress_bench 2>&1 | grep -E "DURESS-SUMMARY|\| bigchat \| (ls|send|status|register)" | cut -c1-700
done
