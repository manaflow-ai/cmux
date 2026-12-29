#!/usr/bin/env bash
# Behavior test for scripts/ci/cmux-tui-rust-check.sh with fake rustup and
# cargo: the step installs only the missing components needed for the mode
# before any cargo command, skips ghostty-next submodule init for fmt, prints
# the toolchain, and fails loudly when component install or submodule init fails.
set -euo pipefail
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
script="$root/scripts/ci/cmux-tui-rust-check.sh"
work="$(cd "$(mktemp -d)" && pwd -P)"
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/bin" "$work/src/cmux-tui"
cat >"$work/bin/rustup" <<'S'
#!/usr/bin/env bash
echo "rustup $*" >>"$CALLS"
case "$1" in
  component)
    if [[ "$2" == list ]]; then
      if [[ "${INSTALLED_COMPONENTS+set}" == set ]]; then
        [[ -z "$INSTALLED_COMPONENTS" ]] || printf '%s\n' "$INSTALLED_COMPONENTS"
      else
        echo "rustfmt-aarch64-apple-darwin"
      fi
    fi
    exit "${RUSTUP_RC:-0}"
    ;;
  show) echo "1.95.0-aarch64-apple-darwin (overridden by rust-toolchain.toml)" ;;
  which) echo "$TOOLCHAIN_BIN/$2" ;;
esac
S
cat >"$work/bin/cargo" <<'S'
#!/usr/bin/env bash
echo "path-cargo $*" >>"$CALLS"
S
mkdir -p "$work/toolchain/bin"
cat >"$work/toolchain/bin/cargo" <<'S'
#!/usr/bin/env bash
echo "cargo $*" >>"$CALLS"
echo "toolchain=${RUSTUP_TOOLCHAIN:-unset} cargo $*" >>"$CALLS.env"
[[ " $* " != *" duress_bench "* ]] || echo '{}' >"$FAST_CHECKS_OUT/duress-bench.json"
[[ "${1:-}" != metadata ]] || echo '{"packages":[]}'
S
cat >"$work/bin/git" <<'S'
#!/usr/bin/env bash
echo "git $*" >>"$CALLS"
exit "${GIT_RC:-0}"
S
printf '#!/usr/bin/env bash\necho "rustc 1.95.0 (stub)"\n' >"$work/toolchain/bin/rustc"
chmod +x "$work/bin/"* "$work/toolchain/bin/cargo" "$work/toolchain/bin/rustc"
export TOOLCHAIN_BIN="$work/toolchain/bin"
run() { # rc out
  : >"$work/calls"
  : >"$work/calls.env"
  set +e
  out="$(cd "$work/src" && CALLS="$work/calls" PATH="$work/bin:$PATH" CMUX_CI_STEP_KEY=test "$@" 2>&1)"
  rc=$?
  set -e
}
fail() { echo "FAIL: $*" >&2; echo "$out" >&2; cat "$work/calls" >&2; exit 1; }

# Warm host with rustfmt already installed: fmt skips rustup component add and ghostty-next init.
run "$script" fmt
[[ $rc -eq 0 ]] || fail "fmt (warm): rc=$rc"
! grep -q "^rustup component add " "$work/calls" || fail "fmt ran rustup component add despite rustfmt already installed"
! grep -q "^path-cargo" "$work/calls" || fail "a cargo from PATH ran instead of the toolchain's"
grep -q "1.95.0-aarch64-apple-darwin" <<<"$out" || fail "active toolchain not printed"
! grep -q "submodule update --init" "$work/calls" || fail "fmt initialized ghostty-next unnecessarily"

# Cold host missing rustfmt: fmt installs rustfmt before running.
INSTALLED_COMPONENTS="" run "$script" fmt
[[ $rc -eq 0 ]] || fail "fmt (cold): rc=$rc"
grep -q "^rustup component add rustfmt$" "$work/calls" || fail "cold fmt did not install missing rustfmt"

# Mode that needs ghostty-next fails when submodule update fails.
GIT_RC=1 run "$script" clippy
[[ $rc -ne 0 ]] || fail "a failed submodule update must fail the step"
! grep -q "cargo " "$work/calls" || fail "cargo ran after a failed submodule update"

INSTALLED_COMPONENTS="" RUSTUP_RC=1 run "$script" fmt
[[ $rc -ne 0 ]] || fail "a failed component install must fail the step"
! grep -q "cargo " "$work/calls" || fail "cargo ran after a failed component install"

# optchat-chief has no rust-toolchain.toml of its own: its cargo-clippy and
# cargo-fmt proxies must resolve the pinned toolchain.
mkdir -p "$work/src/Native/OptChat/optchat-chief"
run "$script" optchat-chief
[[ $rc -eq 0 ]] || fail "optchat-chief: rc=$rc"
for sub in "clippy --all-targets -- -D warnings" "fmt --check"; do
  grep -qxF "toolchain=1.95.0-aarch64-apple-darwin cargo $sub" "$work/calls.env" ||
    fail "optchat-chief cargo $sub did not run under the pinned toolchain: $(cat "$work/calls.env")"
done

# acpmux-hot runs the crate bench.sh, its outputs in the step artifacts folder; no TEST_FILTER.
mkdir -p "$work/src/cmux-tui/crates/acpmux-hot"
printf '#!/usr/bin/env bash\necho "bench out=$FAST_CHECKS_OUT" >>"$CALLS"\n' \
  >"$work/src/cmux-tui/crates/acpmux-hot/bench.sh"
run "$script" acpmux-hot
[[ $rc -eq 0 ]] || fail "acpmux-hot: rc=$rc"
grep -qxF "bench out=$work/src/.build/artifacts/acpmux-hot" "$work/calls" || fail "acpmux-hot did not run bench.sh"
run "$script" acpmux-hot some_filter
[[ $rc -eq 2 ]] || fail "acpmux-hot with a filter: rc=$rc"
! grep -q "^bench " "$work/calls" || fail "acpmux-hot ran bench.sh with a filter"

# duress takes LEGS.
mkdir -p "$work/src/cmux-tui/crates/cmux-tailnet"
echo 1.27.1 >"$work/src/cmux-tui/crates/cmux-tailnet/go-version"
printf '#!/usr/bin/env bash\necho "go $*" >>"$CALLS"\n' >"$work/bin/go"
chmod +x "$work/bin/go"
bench_line() { grep "^cargo test --locked --release -p acpmux --test duress_daemon -- " "$work/calls" || true; }
run "$script" duress
[[ $rc -eq 0 ]] || fail "duress: rc=$rc"
[[ "$(bench_line)" == *" duress_bench legs=baseline,rfd0050" ]] || fail "duress with no LEGS: $(bench_line)"
run "$script" duress default
[[ $rc -eq 0 ]] || fail "duress default: rc=$rc"
[[ "$(bench_line)" == *" --ignored --nocapture duress_bench" ]] || fail "duress default passed legs: $(bench_line)"
run "$script" duress cpu,fork,relay
[[ $rc -eq 0 ]] || fail "duress cpu,fork,relay: rc=$rc"
[[ "$(bench_line)" == *" duress_bench legs=cpu,fork,relay" ]] || fail "duress legs: $(bench_line)"
run "$script" duress 'cpu;rm'
[[ $rc -eq 2 ]] || fail "duress with a bad LEGS: rc=$rc"
! grep -q "^cargo " "$work/calls" || fail "cargo ran for a bad LEGS"

echo "ok: 8 rust-check cases"
