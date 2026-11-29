cd cmux-tui; export ACPMUX_DURESS=1 ACPMUX_DURESS_CAP_SECS=120
cargo test -p acpmux --release --test duress_daemon --no-run
for i in 1 2 3; do
  ACPMUX_DURESS_LEGS=bigchat cargo test -p acpmux --release --test duress_daemon -- --ignored --nocapture duress_bench | grep -E "DURESS-SUMMARY|\| bigchat \| (ls|send|status|register)"
done
