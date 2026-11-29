cd cmux-tui; export ACPMUX_DURESS=1 ACPMUX_DURESS_CAP_SECS=120
cargo test -p acpmux --release --test duress_daemon --no-run
for off in "" "" fork readers gauges resend watch+team outbox; do
  echo "== off=$off"
  ACPMUX_DURESS_BIGCHAT_OFF="$off" ACPMUX_DURESS_LEGS=bigchat cargo test -p acpmux --release --test duress_daemon -- --ignored --nocapture duress_bench | grep -E "DURESS-SUMMARY"
done
