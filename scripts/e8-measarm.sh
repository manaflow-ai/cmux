set -uo pipefail
HEAD_SHA=1f0198afed5ae1568221d1da5c69d02a45f55e3a BASE_SHA=80ccc6ca6aa9d27062a42c19fdea973bb0b0005a
order=$1; root=$PWD; T="${RUNNER_TEMP:-$(mktemp -d)}/e8p"; mkdir -p "$T"; export RUNNER_TEMP="$T"
cp scripts/e8-uc.py "$T/uc.py"
say() { echo "MEAS $(date -u +%T) $*"; }
git fetch -q --depth 1 https://github.com/manaflow-ai/cmux "$HEAD_SHA" "$BASE_SHA" || { say fetch failed; exit 2; }
git checkout -q -f "$HEAD_SHA" || exit 2
cp "$T/uc.py" scripts/ci/cmux_tui_unit_checks.py
say commit "$(git rev-parse --short=12 HEAD)" base "${BASE_SHA:0:12}" order "$order" host "$(hostname)" cores "$(nproc)" wrapper "${RUSTC_WRAPPER:-none}"
unset RUSTC_WRAPPER CARGO_BUILD_RUSTC_WRAPPER CARGO_TARGET_DIR
command -v cargo >/dev/null || ./scripts/install-rust-ci.sh >/dev/null; export PATH="$HOME/.cargo/bin:$PATH"
export CARGO_INCREMENTAL=0 GHOSTTY_ZIG_SOURCE=ghostty-next CMUX_GHOSTTY_SRC="" CMUX_GHOSTTY_VT_ZIG_CPU=baseline CARGO_NET_RETRY=10 CI_WARNINGS=soft GITHUB_WORKSPACE="$root"
bash scripts/ci/init-submodule.sh ghostty-next >/dev/null 2>&1 || git submodule update --init --depth 1 ghostty-next >/dev/null 2>&1
GITHUB_ENV="$T/env" GITHUB_PATH=/dev/null ZIG_FORCE_LOCAL_INSTALL=1 ./scripts/install-zig-ci.sh >"$T/zig.log" 2>&1 || { say zig failed; tail -3 "$T/zig.log"; exit 2; }
export "$(grep '^CMUX_ZIG=' "$T/env" | tail -1)"
far=$(( $(date +%s) + 86400 )); export CARGO_TARGET_DIR="$T/tests"
strip() { (cd cmux-tui && cargo metadata --no-deps --format-version 1 --locked > "$T/meta.json"); python3 -I scripts/ci/cargo_target_strip.py "$T/tests" --cargo-metadata "$T/meta.json" > "$T/strip.log" 2>&1 || { say strip failed; tail -3 "$T/strip.log"; exit 2; }; }
own() { grep -cE '^ *Compiling .*\(/' "$1"; }
one() { local n=$1 s=$SECONDS; shift; (cd cmux-tui && cargo test --locked "$@") > "$T/$n.log" 2>&1; local rc=$?; say "$n rc=$rc s=$((SECONDS-s)) own=$(own "$T/$n.log") $(grep -hoE 'test result: .* passed; [0-9]+ failed' "$T/$n.log" | tail -1)"; }
clippy() { local n=$1 s=$SECONDS d="$root/.build/cmux-tui-clippy-target"; rm -rf "$d"
  bash scripts/ci/clippy-base-seed.sh cargo-home-prepare > "$T/home.log" 2>&1
  bash scripts/ci/clippy-base-seed.sh restore "$d" > "$T/seed-$n.log" 2>&1; say "$n seed s=$((SECONDS-s)) $(tail -1 "$T/seed-$n.log")"; s=$SECONDS
  CMUX_CLIPPY_SEED_MARKER_KEEP=1 CARGO_TARGET_DIR="$d" python3 .github/scripts/cmux-tui-clippy-changed.py --repo "$root" --base "$BASE_SHA" > "$T/clippy-$n.log" 2>&1; say "$n clippy rc=$? s=$((SECONDS-s)) checked=$(grep -cE '^ *(Checking|Compiling) ' "$T/clippy-$n.log")"; }
before() { local s=$SECONDS; one before-acpmux -p acpmux-tui --lib frame_work; one before-lib -p cmux-tui-lib --lib frame_work; local m=$SECONDS
  python3 -I scripts/ci/cmux_tui_lib_changed_tests.py --repo "$root" --base "$BASE_SHA" --deadline $far > "$T/bm.log" 2>&1; say "before-modules rc=$? s=$((SECONDS-m))"; one before-host -p cmux-host --lib identity; say "before tests total s=$((SECONDS-s))"; }
after() { local s=$SECONDS p; rm -f "$T/state.json"; for p in frame-work changed-modules host-identity; do local m=$SECONDS; python3 -I scripts/ci/cmux_tui_unit_checks.py --step $p --state "$T/state.json" --repo "$root" --base "$BASE_SHA" --event pull_request --deadline $far > "$T/after-$p.log" 2>&1; say "after-$p rc=$? s=$((SECONDS-m)) own=$(own "$T/after-$p.log") $(grep -hE '^(frame work|cmux-tui-lib tests|Cloud host).*(pass|red|no verdict)' "$T/after-$p.log" | tr '\n' ' ')"; done; say "after tests total s=$((SECONDS-s))"; }
# Third-party crates of every selection first, as a base's saved build holds them; our own are stripped as the job does.
export CARGO_BUILD_JOBS=4; s=$SECONDS
sels=("-p acpmux-tui" "-p cmux-tui-lib" "-p cmux-host"); [[ $order == after ]] && sels=("-p acpmux-tui -p cmux-tui-lib -p cmux-host")
for sel in "${sels[@]}"; do (cd cmux-tui && cargo test --locked --no-run $sel --lib) > "$T/warm.log" 2>&1 || { say "warm failed: $sel"; tail -5 "$T/warm.log"; }; say "warm $sel at $((SECONDS-s)) s"; done
export CARGO_BUILD_JOBS=2
for arm in $order; do strip; clippy "$arm"; "$arm"; done
say done
