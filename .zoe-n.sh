set -uo pipefail
cd cmux-tui; export CARGO_TERM_COLOR=never
for i in 1 2 3 4 5 6; do cargo test --profile fast-test --locked -p cmux-tui-core --lib -- lost_fold_journal > /tmp/n.log 2>&1; echo "name-$i exit $?"; grep -aE "^test |^error|panicked at|left:|right:" -A1 /tmp/n.log | cut -c1-200 | head -14; done
exit 0
