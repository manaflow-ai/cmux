set -euo pipefail
export GHOSTTY_ZIG_SOURCE=ghostty-next CMUX_GHOSTTY_SRC= CMUX_GHOSTTY_VT_ZIG_CPU=baseline CARGO_INCREMENTAL=0 ACPMUX_BUILD_OVERRIDE=clippy-seed CMUX_TUI_BUILD_COMMIT=clippy-seed CMUX_TUI_BUILD_TIME=0
echo step-submodule; bash scripts/ci/init-submodule.sh ghostty-next 2>&1 | tail -3 || git submodule update --init --depth 1 ghostty-next 2>&1 | tail -3
echo step-zig; ./scripts/install-zig-ci.sh 2>&1 | tail -3
export RUSTUP_HOME="$PWD/.rustup-clippy" CARGO_HOME="$PWD/.cargo-clippy"
curl -fsSL https://sh.rustup.rs | sh -s -- -y --no-modify-path --default-toolchain none --profile minimal 2>&1 | tail -2
tcv=$(sed -n 's/^channel *= *"\(.*\)"/\1/p' cmux-tui/rust-toolchain.toml 2>/dev/null || true); tcv=${tcv:-1.95.0}
"$CARGO_HOME/bin/rustup" toolchain install "$tcv" --profile minimal -c clippy 2>&1 | tail -2
tc="$(ls -d "$RUSTUP_HOME"/toolchains/"$tcv"-*)"
echo "toolchain $tcv"
cd cmux-tui
set +e
PATH="$tc/bin:$PATH" RUSTC="$tc/bin/rustc" "$tc/bin/cargo" clippy --workspace --exclude cmux-holder-v3 --all-targets --locked --keep-going -- -D warnings > /tmp/clippy.out 2>&1
rc=$?
set -e
PATH="$tc/bin:$PATH" RUSTC="$tc/bin/rustc" "$tc/bin/cargo" clippy --workspace --exclude cmux-holder-v3 --all-targets --locked --keep-going --message-format=short -- -D warnings 2>&1 | grep -E ": (error|warning)" | sort -u > /tmp/clippy.short || true
wc -l < /tmp/clippy.short
cat /tmp/clippy.short
grep -cE "^error" /tmp/clippy.out || true
echo "CLIPPY_EXIT=$rc"
exit $rc
