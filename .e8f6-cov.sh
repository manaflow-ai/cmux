# which repository files run when each generator writes its file (instrumented test binaries)
set -uo pipefail
export GHOSTTY_ZIG_SOURCE=ghostty-next CMUX_GHOSTTY_SRC="" CMUX_GHOSTTY_VT_ZIG_CPU=baseline
root=$PWD
[ -f ghostty-next/build.zig ] || bash scripts/ci/init-submodule.sh ghostty-next > /tmp/sub.log 2>&1 || tail -3 /tmp/sub.log
command -v zig > /dev/null || ./scripts/install-zig-ci.sh > /tmp/zig.log 2>&1 || tail -3 /tmp/zig.log
cd cmux-tui
rustup component add llvm-tools > /tmp/llvm.log 2>&1 || { tail -3 /tmp/llvm.log; echo "NO LLVM TOOLS"; exit 3; }
B=$(dirname "$(find "$(rustc --print sysroot)" -name llvm-cov -type f | head -1)"); [ -x "$B/llvm-cov" ] || { echo "NO LLVM COV"; exit 3; }
export CARGO_TARGET_DIR=$root/target-cov
one() { # NAME filter-env -- cargo args -- test args
  local n=$1 e=$2 pkg=$3 tgt=$4 t=$5 bin
  echo "== $n"
  RUSTFLAGS="-C instrument-coverage" LLVM_PROFILE_FILE=/dev/null cargo test --profile fast-test --locked -p "$pkg" $tgt --no-run --message-format=json 2>/tmp/b.err > /tmp/b.json || { grep -E '^error' /tmp/b.err | head -5; return 1; }
  bin=$(python3 -c "
import json
b=[m['executable'] for m in map(json.loads,open('/tmp/b.json')) if m.get('reason')=='compiler-artifact' and m.get('executable') and m['profile']['test']]
print(b[-1])")
  ( cd crates/$pkg && env $e LLVM_PROFILE_FILE=/tmp/$n.profraw CARGO_MANIFEST_DIR=$PWD "$bin" --exact $t 2>&1 | grep -E '^test |panicked' | head -5 )
  "$B/llvm-profdata" merge -sparse /tmp/$n.profraw -o /tmp/$n.profdata && "$B/llvm-cov" export --summary-only -instr-profile=/tmp/$n.profdata "$bin" 2>/dev/null > /tmp/$n.cov.json
  python3 - "$n" "$root" <<'P'
import json,sys
n,root=sys.argv[1:]
d=json.load(open(f'/tmp/{n}.cov.json'))['data'][0]['files']
for f in sorted(d,key=lambda f:f['filename']):
    c=f['summary']['functions']['covered']
    if c and f['filename'].startswith(root) and '/target-cov/' not in f['filename']: print('RAN',n,c,f['filename'][len(root)+1:])
P
  # data files compiled in (include_str! and friends) of the workspace crates in this binary
  cat "$CARGO_TARGET_DIR"/fast-test/deps/*.d 2>/dev/null | grep -oE '[^ ]+\.(json|txt|toml|md|yml)' | sort -u | grep -v '^/.*registry' | sed "s#^$root/##; s/^/DATA $n /" | head -60
}
one cli CMUX_UPDATE_CLI_ACTION_REQUESTS=1 cmux-tui-lib --lib "$(cargo test --help >/dev/null; echo cli::tests::action_argument_contract::the_cli_request_fixture_is_what_the_cli_encodes)"
one ir ACPMUX_PROTOCOL_BLESS=1 acpmux --lib "protocol::tests::protocol_ir_is_current"
one wire CMUX_UPDATE_WIRE_MANIFEST=1 acpmux "--test wire_lockstep" manifest_is_current
one remote CMUX_UPDATE_WIRE_MANIFEST=1 cmux-remote-protocol --lib wire_lockstep::wire_lockstep_manifest_is_current
one relay CMUX_UPDATE_WIRE_MANIFEST=1 cmux-transport "--test wire_lockstep" wire_lockstep_manifest_is_current
echo "written:"; git -C "$root" status --short --ignore-submodules=all | grep -v '^??' | grep -v scripts/ci/ | head
echo DONE
