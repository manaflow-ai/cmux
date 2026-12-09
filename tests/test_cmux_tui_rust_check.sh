#!/usr/bin/env bash
# Behavior test for scripts/ci/cmux-tui-rust-check.sh with fake rustup and
# cargo: the step installs clippy and rustfmt before any cargo command (a
# step's own RUSTUP_HOME auto-installed the pinned toolchain without them on
# 2026-10-05, and `cargo fmt` failed with "no such command"), prints the
# toolchain, and fails loudly when the component install fails.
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
  component) [[ "$2" == list ]] && echo "rustfmt-aarch64-apple-darwin"; exit "${RUSTUP_RC:-0}" ;;
  show) echo "1.95.0-aarch64-apple-darwin (overridden by rust-toolchain.toml)" ;;
  which) echo "$TOOLCHAIN_BIN/$2" ;;
esac
S
cat >"$work/bin/cargo" <<'S'
#!/usr/bin/env bash
echo "path-cargo $*" >>"$CALLS"
S
# The pinned toolchain's own bin dir (cargo, cargo-fmt, cargo-clippy). A cargo
# that is not the rustup proxy finds `cargo-fmt` only on PATH (2026-10-05:
# step fafed265 on cmux7 had rustfmt installed and still got "no such command").
mkdir -p "$work/toolchain/bin"
cat >"$work/toolchain/bin/cargo" <<'S'
#!/usr/bin/env bash
echo "cargo $*" >>"$CALLS"
echo "toolchain=${RUSTUP_TOOLCHAIN:-unset} cargo $*" >>"$CALLS.env"
# The duress bench writes its report; the step refuses an empty one.
[[ " $* " != *" duress_bench "* ]] || echo '{}' >"$FAST_CHECKS_OUT/duress-bench.json"
S
# The step's checkout has empty submodules (2026-10-05, step ee99e05f:
# ghostty-vt-sys found no build.zig in ghostty-next).
cat >"$work/bin/git" <<'S'
#!/usr/bin/env bash
echo "git $*" >>"$CALLS"
exit "${GIT_RC:-0}"
S
# The pinned rustc (warm_target_guard runs rustc -vV): never the host's rustup
# proxy, which would auto-install the toolchain RUSTUP_TOOLCHAIN names.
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

run "$script" fmt
[[ $rc -eq 0 ]] || fail "fmt: rc=$rc"
add_line="$(grep -n "^rustup component add clippy rustfmt$" "$work/calls" | cut -d: -f1)"
first_cargo="$(grep -n "^cargo " "$work/calls" | head -1 | cut -d: -f1)"
[[ -n "$add_line" && "$add_line" -lt "$first_cargo" ]] || fail "components not installed before cargo"
grep -q "^cargo fmt --all --check$" "$work/calls" || fail "cargo fmt not run with the toolchain's own cargo"
! grep -q "^path-cargo" "$work/calls" || fail "a cargo from PATH ran instead of the toolchain's"
grep -q "1.95.0-aarch64-apple-darwin" <<<"$out" || fail "active toolchain not printed"
sub_line="$(grep -n "^git -C $work/src submodule update --init --depth 1 ghostty-next$" "$work/calls" | cut -d: -f1)"
cargo_line="$(grep -n "^cargo " "$work/calls" | head -1 | cut -d: -f1)"
[[ -n "$sub_line" && "$sub_line" -lt "$cargo_line" ]] || fail "submodules not initialized before cargo"

GIT_RC=1 run "$script" fmt
[[ $rc -ne 0 ]] || fail "a failed submodule update must fail the step"
! grep -q "cargo " "$work/calls" || fail "cargo ran after a failed submodule update"

RUSTUP_RC=1 run "$script" fmt
[[ $rc -ne 0 ]] || fail "a failed component install must fail the step"
! grep -q "cargo " "$work/calls" || fail "cargo ran after a failed component install"

# optchat-chief has no rust-toolchain.toml of its own: its cargo-clippy and
# cargo-fmt proxies must resolve the pinned toolchain the component add
# covered, never the step RUSTUP_HOME's default (2026-10-29, step 7a7dfb66 on
# a fleet host: default `stable` had no clippy or rustfmt; both failed in 0 s).
mkdir -p "$work/src/Native/OptChat/optchat-chief"
run "$script" optchat-chief
[[ $rc -eq 0 ]] || fail "optchat-chief: rc=$rc"
for sub in "clippy --all-targets -- -D warnings" "fmt --check"; do
  grep -qxF "toolchain=1.95.0-aarch64-apple-darwin cargo $sub" "$work/calls.env" ||
    fail "optchat-chief cargo $sub did not run under the pinned toolchain: $(cat "$work/calls.env")"
done
# cmux-tui itself keeps selecting its toolchain through its toolchain file.
run "$script" fmt
grep -qxF "toolchain=unset cargo fmt --all --check" "$work/calls.env" || fail "cmux-tui fmt: $(cat "$work/calls.env")"

# acpmux-hot runs the crate's bench.sh (a fleet Mac's hot-module proof), its outputs in the step's
# artifacts folder; it takes no TEST_FILTER.
mkdir -p "$work/src/cmux-tui/crates/acpmux-hot"
printf '#!/usr/bin/env bash\necho "bench out=$FAST_CHECKS_OUT" >>"$CALLS"\n' \
  >"$work/src/cmux-tui/crates/acpmux-hot/bench.sh"
run "$script" acpmux-hot
[[ $rc -eq 0 ]] || fail "acpmux-hot: rc=$rc"
grep -qxF "bench out=$work/src/.build/artifacts/acpmux-hot" "$work/calls" || fail "acpmux-hot did not run bench.sh"
run "$script" acpmux-hot some_filter
[[ $rc -eq 2 ]] || fail "acpmux-hot with a filter: rc=$rc"
! grep -q "^bench " "$work/calls" || fail "acpmux-hot ran bench.sh with a filter"

# duress takes LEGS: none keeps the drill's pair, `default` passes no legs= word (the bench's own
# set, every leg the OS runs: RFD 0124's full round), a comma list passes it, anything else is refused.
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
