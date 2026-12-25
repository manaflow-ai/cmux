cd cmux-tui && export CARGO_INCREMENTAL=0
echo "system $(uname -s) $(uname -r)"
cargo fmt -p cmux-live-sync -- --check
cargo test --locked -p cmux-live-sync 2>&1; a=$?
for i in 1 2 3 4 5; do cargo test --locked -p cmux-live-sync --test round_races 2>&1 | grep "^test result"; done
[ "$(uname -s)" = Linux ] && cargo clippy --locked -p cmux-live-sync --all-targets 2>&1 | grep -A12 "cmux-live-sync/" | head -60
bash $S/stress.sh fixed 100 4
C=crates/cmux-live-sync/src
cp $C/leader.rs $S/leader.new; cp $S/leader.base.rs $C/leader.rs
echo "=== the leader as on the base, under the new tests"
cargo test --locked -p cmux-live-sync --test round_races 2>&1 | grep -E "^test |panicked|left:|right:|^error"
bash $S/stress.sh leader-as-on-base 100 4
cp $S/leader.new $C/leader.rs; python3 $S/old.py
echo "=== the old write and delete, new leader"
cargo test --locked -p cmux-live-sync --lib put_tests 2>&1 | grep -E "^test |^error"
bash $S/stress.sh write-as-on-base 100 4
cp $S/leader.base.rs $C/leader.rs
bash $S/stress.sh all-as-on-base 100 4
exit $a
