set -o pipefail
cd cmux-tui
cargo fmt -p cmux-tui-lib
echo "=== FMT DIFF BEGIN"
git diff -- crates/cmux-tui/src/cli
echo "=== FMT DIFF END"
cargo test -p cmux-tui-lib --lib -- cli::chat_send cli::agent_move_v2 2>&1 | tail -30
cargo clippy -p cmux-tui-lib --lib --tests -- -D warnings 2>&1 | tail -60
