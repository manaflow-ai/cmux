#!/usr/bin/env bash
# cmux-tui-fmt.sh names the files of an `it` binary for every member of the workspace, and leaves a crate that is a
# workspace of its own alone: `cargo fmt -p` on it exits 1 and took every repair of the base autofix with it.
set -euo pipefail
script="$(cd "$(dirname "$0")/.." && pwd)/cmux-tui-fmt.sh"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
fail() { echo "FAIL: $*" >&2; cat "$tmp/calls" >&2 || true; exit 1; }

mkdir -p "$tmp/bin" "$tmp/tui/crates/member/tests/it" "$tmp/tui/crates/alone/tests/it"
printf '[package]\nname = "member"\n' > "$tmp/tui/crates/member/Cargo.toml"
printf '[package]\nname = "alone"\n\n[workspace]\nmembers = ["."]\n' > "$tmp/tui/crates/alone/Cargo.toml"
for crate in member alone; do
  : > "$tmp/tui/crates/$crate/tests/it/main.rs"
  : > "$tmp/tui/crates/$crate/tests/one.rs"
done
# cargo fmt as it is: a package outside the workspace ends it with 1.
cat > "$tmp/bin/cargo" <<'C'
#!/usr/bin/env bash
echo "$*" >> "$CALLS"
case " $* " in *" -p alone "*) echo 'package `alone` is not a member of the workspace' >&2; exit 1 ;; esac
C
chmod +x "$tmp/bin/cargo"

(cd "$tmp/tui" && CALLS="$tmp/calls" PATH="$tmp/bin:$PATH" bash "$script" --check) || fail "a crate that is its own workspace stopped the run"
grep -qx 'fmt --all --check' "$tmp/calls" || fail "the workspace was not formatted"
grep -qx 'fmt -p member --check -- crates/member/tests/one.rs' "$tmp/calls" || fail "a member's test files were not named"
grep -q 'alone' "$tmp/calls" && fail "a crate outside the workspace was named"
echo "cmux-tui-fmt: ok"
