set -uo pipefail
cd cmux-tui; export CARGO_TERM_COLOR=never
show() { grep -aE "^test .*(FAILED|revok)|^test result|^error|panicked at" -A1 $1 | cut -c1-200 | head -24; }
cu() { cargo test --profile fast-test --locked -p cmux-computer-use --lib > /tmp/c.log 2>&1; echo "$1 exit $?"; show /tmp/c.log; }
core() { cargo test --profile fast-test --locked -p cmux-tui-core --lib -- computer_use_host > /tmp/k.log 2>&1; echo "$1 exit $?"; show /tmp/k.log; }
cu cu-fixed; core core-fixed
for i in 1 2 3 4 5; do cargo test --profile fast-test --locked -p cmux-tui-core --lib -- revoke_sessions_and_restart > /tmp/k.log 2>&1; echo "core-again-$i exit $?"; done
sed -i 's/^        self.leases.release_all();$//' crates/cmux-computer-use/src/engine_lease.rs
cu cu-without; core core-without
exit 0
