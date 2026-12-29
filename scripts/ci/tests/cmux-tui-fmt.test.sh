#!/usr/bin/env bash
# cmux-tui-fmt.sh names the files of an `it` binary for every member of the workspace, and leaves a crate of another
# workspace alone, its own or the one it names: `cargo fmt -p` on it exits 1 and took every repair of the base autofix
# with it. When edition metadata and rustfmt are present, it batches per-edition `rustfmt --edition <ed>` calls
# instead of running N serial `cargo fmt -p` invocations.
set -euo pipefail
script="$(cd "$(dirname "$0")/.." && pwd)/cmux-tui-fmt.sh"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
fail() { echo "FAIL: $*" >&2; cat "$tmp/calls" >&2 || true; cat "$tmp/rustfmt-calls" >&2 || true; exit 1; }

mkdir -p "$tmp/bin" "$tmp/tui/crates/member/tests/it" "$tmp/tui/crates/alone/tests/it" "$tmp/tui/crates/guest/tests/it"
printf '[package]\nname = "member"\n' > "$tmp/tui/crates/member/Cargo.toml"
printf '[package]\nname = "alone"\n\n[workspace]\nmembers = ["."]\n' > "$tmp/tui/crates/alone/Cargo.toml"
printf '[package]\nname = "guest"\nworkspace = "../alone"\n' > "$tmp/tui/crates/guest/Cargo.toml"
for crate in member alone guest; do
  : > "$tmp/tui/crates/$crate/tests/it/main.rs"
  : > "$tmp/tui/crates/$crate/tests/one.rs"
done

# 1. Fallback path (no edition in cargo metadata): invokes cargo fmt -p only for workspace members.
cat > "$tmp/bin/cargo" <<'C'
#!/usr/bin/env bash
if [[ "$1" == metadata ]]; then echo '{"packages": [{"name": "member"}]}'; exit 0; fi
echo "$*" >> "$CALLS"
case " $* " in *" -p alone "* | *" -p guest "*) echo 'that package is not a member of the workspace' >&2; exit 1 ;; esac
C
chmod +x "$tmp/bin/cargo"

(cd "$tmp/tui" && CALLS="$tmp/calls" PATH="$tmp/bin:$PATH" bash "$script" --check) || fail "a crate of another workspace stopped the run"
grep -qx 'fmt --all --check' "$tmp/calls" || fail "the workspace was not formatted"
grep -qx 'fmt -p member --check -- crates/member/tests/one.rs' "$tmp/calls" || fail "a member's test files were not named"
grep -qE 'alone|guest' "$tmp/calls" && fail "a crate outside the workspace was named"

# 2. Fast path (edition metadata + rustfmt on PATH): groups files by edition and skips per-crate cargo fmt -p.
mkdir -p "$tmp/tui/crates/member2021/tests/it"
printf '[package]\nname = "member2021"\n' > "$tmp/tui/crates/member2021/Cargo.toml"
: > "$tmp/tui/crates/member2021/tests/it/main.rs"
: > "$tmp/tui/crates/member2021/tests/old.rs"

: > "$tmp/calls"
: > "$tmp/rustfmt-calls"
cat > "$tmp/bin/cargo" <<'C'
#!/usr/bin/env bash
if [[ "$1" == metadata ]]; then
  echo '{"packages": [{"name": "member", "edition": "2024"}, {"name": "member2021", "edition": "2021"}]}'
  exit 0
fi
echo "$*" >> "$CALLS"
C
chmod +x "$tmp/bin/cargo"

cat > "$tmp/bin/rustfmt" <<'R'
#!/usr/bin/env bash
echo "$*" >> "$RUSTFMT_CALLS"
if [[ "${RUSTFMT_FAIL:-0}" == 1 ]]; then
  echo "Diff in $*" >&2
  exit 1
fi
R
chmod +x "$tmp/bin/rustfmt"

(cd "$tmp/tui" && CALLS="$tmp/calls" RUSTFMT_CALLS="$tmp/rustfmt-calls" PATH="$tmp/bin:$PATH" bash "$script" --check) \
  || fail "fast edition-grouped rustfmt path failed"
grep -qx 'fmt --all --check' "$tmp/calls" || fail "fast path did not run cargo fmt --all --check"
grep -q 'fmt -p' "$tmp/calls" && fail "fast path should not invoke cargo fmt -p"
grep -qx -- '--edition 2021 --check crates/member2021/tests/old.rs' "$tmp/rustfmt-calls" \
  || fail "2021 crate test files not grouped under --edition 2021"
grep -qx -- '--edition 2024 --check crates/member/tests/one.rs' "$tmp/rustfmt-calls" \
  || fail "2024 crate test files not grouped under --edition 2024"
grep -qE 'alone|guest' "$tmp/rustfmt-calls" && fail "non-workspace crate leaked into rustfmt fast path"

# 3. Failure propagation: rustfmt non-zero exit must fail cmux-tui-fmt.sh.
if (cd "$tmp/tui" && CALLS="$tmp/calls" RUSTFMT_CALLS="$tmp/rustfmt-calls" RUSTFMT_FAIL=1 PATH="$tmp/bin:$PATH" bash "$script" --check >/dev/null 2>&1); then
  fail "rustfmt failure was swallowed"
fi

echo "cmux-tui-fmt: ok"

# 4. Full parallel --check fast path (packages include targets + edition + per-crate rustfmt.toml):
# skips serial `cargo fmt --all --check`, runs rustfmt grouped by (edition, rustfmt.toml dir), and
# falls back to `cargo fmt --all` in write mode (no --check) and under CMUX_TUI_FMT_FORCE_CARGO=1.
mkdir -p "$tmp/tui/crates/member/src" "$tmp/tui/crates/member2021/src" "$tmp/tui/crates/customcfg/src"
: > "$tmp/tui/crates/member/src/lib.rs"
: > "$tmp/tui/crates/member2021/src/lib.rs"
: > "$tmp/tui/crates/customcfg/src/lib.rs"
printf 'max_width = 100\n' > "$tmp/tui/crates/customcfg/rustfmt.toml"

cat > "$tmp/bin/cargo" <<C
#!/usr/bin/env bash
if [[ "\$1" == metadata ]]; then
  cat <<JSON
{"workspace_root": "$tmp/tui", "packages": [
  {"name": "member", "edition": "2024", "targets": [{"src_path": "$tmp/tui/crates/member/src/lib.rs", "edition": "2024"}]},
  {"name": "member2021", "edition": "2021", "targets": [{"src_path": "$tmp/tui/crates/member2021/src/lib.rs", "edition": "2021"}]},
  {"name": "customcfg", "edition": "2024", "targets": [{"src_path": "$tmp/tui/crates/customcfg/src/lib.rs", "edition": "2024"}]}
]}
JSON
  exit 0
fi
echo "\$*" >> "\$CALLS"
C
chmod +x "$tmp/bin/cargo"

: > "$tmp/calls"
: > "$tmp/rustfmt-calls"
(cd "$tmp/tui" && CALLS="$tmp/calls" RUSTFMT_CALLS="$tmp/rustfmt-calls" PATH="$tmp/bin:$PATH" bash "$script" --check) \
  || fail "full parallel target-root check path failed"
[[ ! -s "$tmp/calls" ]] || fail "full parallel check path should skip serial cargo fmt --all: $(cat "$tmp/calls")"
grep -qE "^--edition 2024 --check .*crates/member/src/lib\.rs .*crates/member/tests/one\.rs$" "$tmp/rustfmt-calls" \
  || fail "member lib.rs and tests/one.rs not batched together under 2024: $(cat "$tmp/rustfmt-calls")"
grep -qE "^--edition 2024 --check .*/crates/customcfg/src/lib\.rs$" "$tmp/rustfmt-calls" \
  || fail "crate with its own rustfmt.toml was not isolated in its own rustfmt call: $(cat "$tmp/rustfmt-calls")"
grep -qE "^--edition 2021 --check .*crates/member2021/src/lib\.rs .*crates/member2021/tests/old\.rs$" "$tmp/rustfmt-calls" \
  || fail "2021 targets and tests not batched under --edition 2021: $(cat "$tmp/rustfmt-calls")"
grep -qE 'alone|guest' "$tmp/rustfmt-calls" && fail "non-workspace crate leaked into parallel check path"

if (cd "$tmp/tui" && CALLS="$tmp/calls" RUSTFMT_CALLS="$tmp/rustfmt-calls" RUSTFMT_FAIL=1 PATH="$tmp/bin:$PATH" bash "$script" --check >/dev/null 2>&1); then
  fail "full parallel check path swallowed rustfmt failure"
fi

# Write mode (no --check) still uses cargo fmt --all to avoid concurrent writes across overlapping modules.
: > "$tmp/calls"
: > "$tmp/rustfmt-calls"
(cd "$tmp/tui" && CALLS="$tmp/calls" RUSTFMT_CALLS="$tmp/rustfmt-calls" PATH="$tmp/bin:$PATH" bash "$script") \
  || fail "write mode failed"
grep -qx 'fmt --all' "$tmp/calls" || fail "write mode did not run cargo fmt --all: $(cat "$tmp/calls")"

# 5. Per-module parallel splitting with skip_children=true: expands static mod graphs, honors
# #[rustfmt::skip] and #[path = "..."], bails per-node on include!, and leaves ignore configs unsplit.
mkdir -p "$tmp/tui/crates/big/src/sub" "$tmp/tui/crates/ignored/src"
cat > "$tmp/tui/crates/big/src/lib.rs" <<'RS'
mod alpha;
#[path = "custom_beta.rs"]
mod beta;
#[rustfmt::skip]
mod skipped_mod;
mod has_inc;
RS
cat > "$tmp/tui/crates/big/src/alpha.rs" <<'RS'
pub fn a() {}
RS
cat > "$tmp/tui/crates/big/src/custom_beta.rs" <<'RS'
pub fn b() {}
RS
cat > "$tmp/tui/crates/big/src/skipped_mod.rs" <<'RS'
pub fn s() {}
RS
cat > "$tmp/tui/crates/big/src/has_inc.rs" <<'RS'
include!("gen.rs");
RS
cat > "$tmp/tui/crates/ignored/rustfmt.toml" <<'TOML'
ignore = ["src/gen.rs"]
TOML
cat > "$tmp/tui/crates/ignored/src/lib.rs" <<'RS'
mod one;
mod two;
mod three;
RS
: > "$tmp/tui/crates/ignored/src/one.rs"
: > "$tmp/tui/crates/ignored/src/two.rs"
: > "$tmp/tui/crates/ignored/src/three.rs"

cat > "$tmp/bin/cargo" <<C
#!/usr/bin/env bash
if [[ "\$1" == metadata ]]; then
  cat <<JSON
{"workspace_root": "$tmp/tui", "packages": [
  {"name": "big", "edition": "2024", "targets": [{"src_path": "$tmp/tui/crates/big/src/lib.rs", "edition": "2024"}]},
  {"name": "ignored", "edition": "2024", "targets": [{"src_path": "$tmp/tui/crates/ignored/src/lib.rs", "edition": "2024"}]}
]}
JSON
  exit 0
fi
echo "\$*" >> "\$CALLS"
C
chmod +x "$tmp/bin/cargo"

cat > "$tmp/bin/rustfmt" <<'R'
#!/usr/bin/env bash
if [[ " $* " == *" --version "* ]]; then
  echo "rustfmt 1.9.0-stable"
  exit 0
fi
echo "BS=${RUSTC_BOOTSTRAP:-0} $*" >> "$RUSTFMT_CALLS"
if [[ "${RUSTFMT_FAIL:-0}" == 1 ]]; then
  echo "Diff in $*" >&2
  exit 1
fi
R
chmod +x "$tmp/bin/rustfmt"

: > "$tmp/calls"
: > "$tmp/rustfmt-calls"
(cd "$tmp/tui" && CALLS="$tmp/calls" RUSTFMT_CALLS="$tmp/rustfmt-calls" CMUX_TUI_FMT_SPLIT_MIN_FILES=3 PATH="$tmp/bin:$PATH" bash "$script" --check) \
  || fail "module-split parallel check path failed"
grep -qE "^BS=1 --config unstable_features=true,skip_children=true --edition 2024 --check .*alpha\.rs.*custom_beta\.rs.*lib\.rs" "$tmp/rustfmt-calls" \
  || fail "clean modules were not split with skip_children=true: $(cat "$tmp/rustfmt-calls")"
grep -q "skipped_mod.rs" "$tmp/rustfmt-calls" \
  && fail "#[rustfmt::skip] module must not be passed to skip_children rustfmt: $(cat "$tmp/rustfmt-calls")"
grep -qE "^BS=0 --edition 2024 --check .*has_inc\.rs" "$tmp/rustfmt-calls" \
  || fail "include! node did not bail per-node to recursive rustfmt: $(cat "$tmp/rustfmt-calls")"
grep -qE "^BS=0 --edition 2024 --check .*crates/ignored/src/lib\.rs" "$tmp/rustfmt-calls" \
  || fail "crate with rustfmt.toml ignore= was not kept unsplit: $(cat "$tmp/rustfmt-calls")"

echo "cmux-tui-fmt (all 5 cases): ok"
