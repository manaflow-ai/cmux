//! Throwaway: times two Cargo profiles on one commit. Never for merge.
const SCRIPT: &str = r####"set -uo pipefail
cd "$root/cmux-tui"
unset RUSTFLAGS CARGO_ENCODED_RUSTFLAGS CARGO_BUILD_TARGET
  bench_one() { # client|ffi ship|fast
    local out="$root/.build/bench-$1-$2" log="$root/.build/bench.log" t0=$SECONDS rc=0 lto=fat
    rm -rf "$out"; mkdir -p "$out"
    (
      export CARGO_TARGET_DIR="$out" CARGO_INCREMENTAL=0 CARGO_PROFILE_RELEASE_DEBUG=none
      cfg=()
      if [[ "$2" == fast ]]; then
        export CARGO_PROFILE_RELEASE_LTO=off CARGO_PROFILE_RELEASE_CODEGEN_UNITS=16
        while read -r n; do cfg+=(--config "profile.release.package.$n.codegen-units=16"); done \
          < <(sed -n 's/^\[profile\.release\.package\.\([A-Za-z0-9_-]*\)\]$/\1/p' Cargo.toml)
      fi
      set -e
      if [[ "$1" == client ]]; then
        cargo build ${cfg[@]+"${cfg[@]}"} --release --locked -p cmux-tui --bin cmux-tui
        echo "BENCHPART cmux-tui $((SECONDS - t0))"
        cargo build ${cfg[@]+"${cfg[@]}"} --release --locked -p cmux-app-host -p cmux-browser-host
        cd "$root/first-party-apps/cloud/server"; cargo build --release --locked
        cd "$root/cmux-tui/bindings/examples/rust-agent-screen-detection"; cargo build --release --locked
      else
        [[ "$2" == ship ]] || lto=off
        CMUX_APP_FFI_OUT="$out" CMUX_APP_FFI_ARCHS=arm64 CMUX_APP_FFI_LTO=$lto bash "$root/scripts/cmux-next/build-app-ffi.sh"
      fi
    ) >"$log" 2>&1 || rc=$?
    echo "BENCH $1 $2 rc=$rc seconds=$((SECONDS - t0)) mib=$(du -sm "$out" | cut -f1) load=$(sysctl -n vm.loadavg)"
    grep BENCHPART "$log" || true
    [[ "$rc" == 0 ]] || { tail -30 "$log"; bench_rc=1; }
    rm -rf "$out"
  }
  bench_rc=0
  echo "BENCH start cores=$(sysctl -n hw.ncpu) wrapper=$(basename "${RUSTC_WRAPPER:-none}") load=$(sysctl -n vm.loadavg)"
  cargo fetch --locked || true
  order="ship fast"; [[ "$ORDER" != ba ]] || order="fast ship"
  for p in $order; do bench_one client "$p"; bench_one ffi "$p"; done
  exit "$bench_rc"
"####;

fn bench(order: &str) {
    let root = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).ancestors().nth(3).unwrap().to_path_buf();
    let status = std::process::Command::new("bash")
        .args(["-c", SCRIPT])
        .env("root", &root)
        .env("ORDER", order)
        .stdout(std::fs::File::create(root.join(".build/profile-bench.txt")).unwrap())
        .status()
        .unwrap();
    let said = std::fs::read_to_string(root.join(".build/profile-bench.txt")).unwrap();
    // Printed by a failing test only: the numbers are the point of this branch.
    panic!("exit {status}\n{said}");
}

#[test]
fn profile_bench_ab() {
    bench("ab");
}

#[test]
fn profile_bench_ba() {
    bench("ba");
}
