#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SCRIPT="$ROOT/scripts/ci/host-zig.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

version=0.17.0
store="$TMP/store"
fake_bin="$TMP/bin"
mkdir -p "$fake_bin"
cat > "$fake_bin/zig" <<'EOF'
#!/usr/bin/env bash
[ "${1:-}" = version ] && echo 0.17.0
EOF
chmod +x "$fake_bin/zig"

case "$(uname -s)" in
  Darwin) platform_os=macos ;;
  Linux) platform_os=linux ;;
  *) fail "unsupported test OS $(uname -s)" ;;
esac
case "$(uname -m)" in
  arm64|aarch64) platform_arch=aarch64 ;;
  x86_64) platform_arch=x86_64 ;;
  *) fail "unsupported test architecture $(uname -m)" ;;
esac
platform="$store/$platform_os/$platform_arch"

export CMUX_HOST_ZIG_DIR="$store" GITHUB_OUTPUT="$TMP/output"
out="$(PATH="/usr/bin:/bin" bash "$SCRIPT" find "$version")"
grep -q "found=false" "$TMP/output" || fail "find unexpectedly reused an empty store: $out"
grep -q "$platform_os/$platform_arch" <<<"$out" || fail "find did not report the platform: $out"

PATH="$fake_bin:/usr/bin:/bin" bash "$SCRIPT" keep "$version" >/dev/null
[ -x "$platform/$version/zig" ] || fail "keep did not write the platform-specific store entry"

: > "$TMP/output"
out="$(PATH="/usr/bin:/bin" bash "$SCRIPT" find "$version")"
grep -q "found=true" "$TMP/output" || fail "find did not reuse the stored Zig: $out"
grep -q "$platform/$version/zig" <<<"$out" || fail "find reused the wrong path: $out"

legacy="$store/$version/zig"
mkdir -p "$(dirname "$legacy")"
cp "$platform/$version/zig" "$legacy"
rm -rf "$platform/$version"
: > "$TMP/output"
out="$(PATH="/usr/bin:/bin" bash "$SCRIPT" find "$version")"
grep -q "found=false" "$TMP/output" || fail "find reused the unscoped legacy entry: $out"
echo "PASS host-zig platform-scoped store"
