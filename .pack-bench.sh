set -euo pipefail
cd cmux-tui
export RUSTFLAGS="--cfg acpmux_tests_hub"
cargo test -p acpmux --lib reuse_tests 2>&1 | grep -E "^test |test result|panicked|left:|right:|assert" | head -60
for mode in 0 1; do
  echo "=== ACPMUX_PACK_REUSE=$mode"
  ACPMUX_PACK_REUSE=$mode ACPMUX_PACK_BENCH_RECORDS=20000 cargo test -p acpmux --lib reuse_tests::bench_repeated_packs -- --ignored --nocapture --test-threads 1 2>&1 | grep -E "BENCH|counters|test result|panicked"
done
