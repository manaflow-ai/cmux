set -uo pipefail
export GHOSTTY_ZIG_SOURCE=ghostty-next CMUX_GHOSTTY_SRC="" CMUX_GHOSTTY_VT_ZIG_CPU=baseline
root=$PWD
[ -f ghostty-next/build.zig ] || bash scripts/ci/init-submodule.sh ghostty-next > /tmp/sub.log 2>&1 || tail -3 /tmp/sub.log
command -v zig > /dev/null || ./scripts/install-zig-ci.sh > /tmp/zig.log 2>&1 || tail -3 /tmp/zig.log
echo "cores $(nproc) mem $(awk '/MemTotal/{print int($2/1048576)}' /proc/meminfo)G rustc $(cd cmux-tui && rustc -V) target ${CARGO_TARGET_DIR:-unset} home ${CARGO_HOME:-unset}"
( cd cmux-tui && cargo fetch --locked > /tmp/fetch.log 2>&1 || tail -2 /tmp/fetch.log )
step() { # step PROFILE NAME command...
  local p=$1 n=$2 s e rc; shift 2; s=$(date +%s); timeout 1500 "$@" > "/tmp/step.log" 2>&1; rc=$?; e=$(date +%s)
  echo "STEP $p | $n | $((e - s)) s | exit $rc | compiled $(grep -c '^ *Compiling' /tmp/step.log) crates"; [ $rc = 0 ] || grep -E '^error|panicked' /tmp/step.log | head -3 | cut -c1-300
}
series() { # series PROFILE-LABEL [cargo profile args]
  local p=$1; shift; export CARGO_TARGET_DIR=$root/target-$p
  cd "$root/cmux-tui"
  step $p "ABI surface (cmux-api-compat)" cargo run "$@" --locked -p cmux-api-compat --bin api-compat-check -- --write
  step $p "acpmux protocol IR" env ACPMUX_PROTOCOL_BLESS=1 cargo test "$@" --locked -p acpmux --lib -- protocol::
  step $p "wire manifest acpmux" env CMUX_UPDATE_WIRE_MANIFEST=1 cargo test "$@" --locked -p acpmux --test wire_lockstep -- --exact manifest_is_current
  step $p "wire manifest remote-protocol" env CMUX_UPDATE_WIRE_MANIFEST=1 cargo test "$@" --locked -p cmux-remote-protocol --lib -- --exact wire_lockstep::wire_lockstep_manifest_is_current
  step $p "wire manifest transport" env CMUX_UPDATE_WIRE_MANIFEST=1 cargo test "$@" --locked -p cmux-transport --test wire_lockstep -- --exact wire_lockstep_manifest_is_current
  step $p "CLI request fixture (cmux-tui-lib)" env CMUX_UPDATE_CLI_ACTION_REQUESTS=1 cargo test "$@" --locked -p cmux-tui-lib --lib action_argument_contract::the_cli_request_fixture_is_what_the_cli_encodes
  cd "$root"
}
P=${1:?dev or fast}; ARGS=(); [ "$P" = fast ] && ARGS=(--profile fast-test)
all() { # all LABEL
  local s; s=$(date +%s); echo "ROUND $1 commit $2"
  series $P "${ARGS[@]}"
  step $P "iPhone FFI bindings" bash "$root/scripts/ios-ffi-bindings.sh"
  echo "TOTAL $1 $P $(($(date +%s) - s)) s, tree $(du -sxk "$CARGO_TARGET_DIR" | awk '{printf "%.1f GiB", $1/1048576}')"
  echo "changed:"; git status --short --ignore-submodules=all | grep -v '^??' | grep -v ' scripts/ci/' | head -12
}
git apply --whitespace=nowarn .e8f6-older.patch || exit 9
all cold older
# the next run's checkout: only the files that changed between the two commits get a new time
git checkout -q -- . ; all warm newer
echo DONE
