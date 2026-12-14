#!/usr/bin/env bash
# pin-cmux-tui.sh same-daemon-key: what a warm slot's DEV build (loop.py tree_key_substitute) bundles when
# HEAD's own tree is not published. A lane that added Settings strings and Swift and no Rust has a tree key of
# its own (the key hashes Localizable.xcstrings.d, which cmux-tui reads only in tests), so its slot build failed
# at once on an unpublished tree (lane/wallpaper-finder-picker at 09cffa0094e7, 2026-12-10). It takes the newest
# published tree when only test-time inputs differ; a Rust change gets none (exit 1: the slot builds cargo); a
# published own tree exits 3. Every TEST_ONLY_TREE_INPUTS entry must still be a line of the inputs list.
# No network: a stub curl serves the CDN.
set -euo pipefail
# shellcheck source=scripts/cmux-next/tests/lib/git-fixture.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/git-fixture.sh"  # turns off git's background maintenance in temp repos
ROOT=$(cd "$(dirname "$0")/../../.." && pwd)
TMP=$(mktemp -d); git_fixture_trap_exit 'rm -rf "$TMP"'
git_q() { git -c user.name=t -c user.email=t@example.com -c init.defaultBranch=feat-cmux-next "$@" >/dev/null 2>&1; }
fail() { printf '%s\n' "$@" >&2; exit 1; }
sha() { shasum -a 256 "$1" | awk '{print $1}'; }
bin=cmux-tui-aarch64-apple-darwin

src="$TMP/src"
git_q init "$src"
mkdir -p "$src/cmux-tui" "$src/scripts/cmux-next" "$src/scripts/ci"
cp "$ROOT/scripts/cmux-next/pin-cmux-tui.sh" "$src/scripts/cmux-next/"
cp "$ROOT/scripts/ci/cmux_tui_tree_key.py" "$ROOT/scripts/ci/ci_process_tree.py" "$src/scripts/ci/"
cp "$ROOT/scripts/cmux-next/cmux-tui-tree-inputs.txt" "$src/scripts/cmux-next/"
echo reducer > "$src/scripts/cmux-next/build-layout-reducer-ffi.sh"
"$ROOT/scripts/cmux-next/tests/lib/tree-inputs-fixture.sh" "$src"
echo one > "$src/cmux-tui/a"
git_q -C "$src" add -A
git_q -C "$src" commit -m one
git_q -C "$src" update-index --add --cacheinfo 160000,"$(git -C "$src" rev-parse HEAD)",ghostty-next
git_q -C "$src" commit -m gitlink
commit() { # <file> <content> <message> -> commit sha
  mkdir -p "$(dirname "$src/$1")"; echo "$2" > "$src/$1"; git_q -C "$src" add -A; git_q -C "$src" commit -m "$3"
  git -C "$src" rev-parse HEAD; }
published=$(commit cmux-tui/a two "tui two (published)")
base=$(commit App.swift app "app only (tree published as the same key)")
git_q -C "$src" checkout -b lane
strings=Packages/macOS/CmuxNext/Sources/CmuxNextSettingsWindow/Localizable.xcstrings.d
web=$(commit "$strings/settingsWindow.x.xcstrings" '{}' "a lane head that adds a Settings string and Swift, no Rust")
web2=$(commit scripts/cmux-next/v2-gates.d/fixture "x" "and a v2 gate line")
git_q -C "$src" checkout -b rust
rust=$(commit cmux-tui/a three "a lane head that changes Rust too")
key() { (cd "$src" && python3 scripts/ci/cmux_tui_tree_key.py --version v2 "$1" 2>/dev/null); }

cdn="$TMP/cdn"
k=$(key "$published")
[[ "$(key "$base")" == "$k" ]] || fail "fixture: an app-only commit must keep the tree key"
[[ "$(key "$web")" != "$k" ]] || fail "fixture: a Settings string must move the tree key (the bug's premise)"
mkdir -p "$cdn/tree/$k" "$cdn/$published"
echo "build of $published" > "$cdn/tree/$k/$bin"
sha "$cdn/tree/$k/$bin" > "$cdn/tree/$k/$bin.sha256"
printf '{"key": "%s", "commit": "%s"}\n' "$k" "$published" > "$cdn/tree/$k/source.json"
printf '{"commit": "%s", "binaries": {"%s": "%s"}}\n' "$published" "$bin" "$(sha "$cdn/tree/$k/$bin")" > "$cdn/$published/manifest.json"

mkdir -p "$TMP/bin"
cat > "$TMP/bin/curl" <<STUB
#!/usr/bin/env bash
out="" url="" fail="" wfmt=""
while [[ \$# -gt 0 ]]; do
  case "\$1" in
    -o) out="\$2"; shift 2 ;;
    -w) wfmt=1; shift 2 ;;
    --proto|--retry|--retry-delay|--connect-timeout|--max-time|--retry-max-time) shift 2 ;;
    -f*|-*f*) [[ "\$1" == --* ]] || fail=1; shift ;;
    -*) shift ;;
    *) url="\$1"; shift ;;
  esac
done
path="\${url#https://files.cmux.com/cmux-tui/}"; path="\${path%%\?*}"
if [[ "\$path" == "\$url" || ! -f "$cdn/\$path" ]]; then
  [[ -z "\$wfmt" ]] || printf 404
  [[ -n "\$fail" ]] && exit 22
  exit 0
fi
if [[ -n "\$out" ]]; then cp "$cdn/\$path" "\$out"; else cat "$cdn/\$path"; fi
[[ -z "\$wfmt" ]] || printf 200
STUB
chmod +x "$TMP/bin/curl"

same() { # <commit> -> $out, $status, $err
  git_q -C "$src" checkout --detach "$1"
  status=0
  out=$(cd "$src" && env -u GITHUB_STEP_SUMMARY -u GITHUB_OUTPUT -u CMUX_TUI_TREE_KEY PATH="$TMP/bin:$PATH" \
    bash scripts/cmux-next/pin-cmux-tui.sh same-daemon-key 2>"$TMP/err") \
    || status=$?
  err=$(cat "$TMP/err")
}

same "$web"
[[ "$status" == 0 && "$out" == "$k" ]] || fail "a Settings-strings lane head must bundle the published tree $k (exit $status):" "$out" "$err"
same "$web2"
[[ "$status" == 0 && "$out" == "$k" ]] || fail "a test-time-inputs-only lane head must bundle $k (exit $status):" "$out" "$err"
same "$rust"
[[ "$status" == 1 && -z "$out" ]] || fail "a head that changes cmux-tui must get no tree (exit 1, cargo), got exit $status:" "$out" "$err"
same "$published"
[[ "$status" == 3 && -z "$out" ]] || fail "a head whose own tree is published must exit 3, got exit $status:" "$out" "$err"
# A TEST_ONLY_TREE_INPUTS entry that leaves the inputs list (renamed, moved) would match nothing and keep
# substituting nothing; one that became a compiled input must be taken out by hand. Name them here.
while IFS= read -r spec; do
  grep -qxF "$spec" "$ROOT/scripts/cmux-next/cmux-tui-tree-inputs.txt" \
    || fail "TEST_ONLY_TREE_INPUTS names '$spec', which is not a line of cmux-tui-tree-inputs.txt"
done < <(sed -n '/^TEST_ONLY_TREE_INPUTS=(/,/^)/p' "$ROOT/scripts/cmux-next/pin-cmux-tui.sh" | grep -o '"[^"]*"' | tr -d '"')
echo "pin-cmux-tui-same-daemon-key: ok"
