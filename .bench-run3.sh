set -euo pipefail
export ACPMUX_TEST_SHARD=hub CARGO_PROFILE_FAST_TEST_OPT_LEVEL=1
M=cmux-tui/Cargo.toml
build() { cargo test --manifest-path $M -p acpmux --profile fast-test --lib --no-run --message-format=json 2>/dev/null \
  | python3 -c 'import sys,json
for l in sys.stdin:
    try: m=json.loads(l)
    except Exception: continue
    if m.get("reason")=="compiler-artifact" and m.get("executable") and m["target"]["name"]=="acpmux" and "lib" in m["target"]["kind"]: print(m["executable"])' | tail -1; }
H=$(build); cp "$H" /tmp/ivm-head
echo "== head create_key"
set +e
/tmp/ivm-head hub::create_key --test-threads=1 2>&1 | grep -vE '^\s*$' | tail -40
hc=${PIPESTATUS[0]}
set -e
for f in $(cd .bench-base && find . -type f); do cp ".bench-base/$f" "cmux-tui/crates/acpmux/src/hub/$f"; done
rm -f cmux-tui/crates/acpmux/src/hub/evict_index.rs cmux-tui/crates/acpmux/src/hub/evict_ivm_tests.rs
B=$(build); cp "$B" /tmp/ivm-base
echo "== base create_key"
set +e
/tmp/ivm-base hub::create_key --test-threads=1 2>&1 | grep -vE '^\s*$' | tail -15
bc=${PIPESTATUS[0]}
set -e
echo "head_exit=$hc base_exit=$bc"
echo "== head evict/page_first/soft_delete/new_request/lifecycle"
/tmp/ivm-head hub::evict hub::page_first hub::soft_delete hub::new_request --test-threads=4 2>&1 | grep -E '^test result|FAILED|panicked'
LOADPIDS=""
for i in $(seq 1 16); do ( while :; do :; done ) & LOADPIDS="$LOADPIDS $!"; done
trap 'kill $LOADPIDS 2>/dev/null || true' EXIT
for r in 1 2 3 4 5; do
  echo "--- round $r (16 busy loops alongside)"
  /tmp/ivm-head hub::evict::ivm_tests::evicted_index_same_harness_bench --ignored --nocapture --test-threads=1 2>&1 | grep -E 'N=|before p50|test result'
done
exit $hc
