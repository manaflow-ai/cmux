set -eo pipefail; cd cmux-tui && cargo test -p acpmux --test stand_in_tests -- --nocapture --test-threads 1 remote_guard_codex_bridge::start_table
