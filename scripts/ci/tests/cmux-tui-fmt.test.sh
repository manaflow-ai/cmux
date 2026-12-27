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
