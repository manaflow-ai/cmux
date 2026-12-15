set -euo pipefail
export ACPMUX_TEST_SHARD=hub CARGO_PROFILE_FAST_TEST_OPT_LEVEL=1
M=cmux-tui/Cargo.toml
BIN=$(cargo test --manifest-path $M -p acpmux --profile fast-test --lib --no-run --message-format=json \
  | python3 -c 'import sys,json
for l in sys.stdin:
    try: m=json.loads(l)
    except Exception: continue
    if m.get("reason")=="compiler-artifact" and m.get("executable") and m["target"]["name"]=="acpmux" and "lib" in m["target"]["kind"]: print(m["executable"])' | tail -1)
echo "bin=$BIN nproc=$(nproc)"
"$BIN" hub::evict hub::create_key hub::page_first hub::soft_delete hub::new_request --test-threads=4 2>&1 | grep -E '^test result|FAILED|panicked' 
LOADPIDS=""
for i in $(seq 1 $(nproc)); do ( while :; do :; done ) & LOADPIDS="$LOADPIDS $!"; done
trap 'kill $LOADPIDS 2>/dev/null || true' EXIT
for r in 1 2 3 4 5; do
  echo "--- round $r (under load)"
  "$BIN" hub::evict::ivm_tests::evicted_index_same_harness_bench --ignored --nocapture --test-threads=1 2>&1 | grep -E 'N=|before p50|test result'
done
