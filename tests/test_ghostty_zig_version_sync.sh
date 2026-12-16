#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
VERSION_HELPER="$ROOT_DIR/scripts/ghostty-zig-version.sh"

if [[ ! -f "$VERSION_HELPER" ]]; then
  echo "missing shared Ghostty Zig version helper: $VERSION_HELPER" >&2
  exit 1
fi

# shellcheck source=/dev/null
source "$VERSION_HELPER"

# This guard also runs through the controller's land-gates step, where the
# shell guard may outlive the job wrapper that prepended CI_TOOLS/bin to PATH.
# Resolve the repository's pinned workflow-guard interpreter here so the
# workflow parser always has its declared PyYAML and bashlex dependencies.
guard_python="$(bash "$ROOT_DIR/scripts/ci/car-guard-python.sh")"

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

# The routed shell guard only needs the manifest from the pinned submodule.
manifest_root="$ROOT_DIR"
if [[ ! -f "$manifest_root/ghostty/build.zig.zon" ]]; then
  ghostty_commit="$(git -C "$ROOT_DIR" rev-parse --verify HEAD:ghostty)"
  manifest_root="$TMP_DIR"
  mkdir "$manifest_root/ghostty"
  curl --fail --silent --show-error --location --connect-timeout 5 --max-time 20 --retry 2 \
    --output "$manifest_root/ghostty/build.zig.zon" \
    "https://raw.githubusercontent.com/manaflow-ai/ghostty/$ghostty_commit/build.zig.zon"
fi

expected="$(
  sed -nE 's/^[[:space:]]*\.minimum_zig_version[[:space:]]*=[[:space:]]*"([^"]+)".*/\1/p' \
    "$manifest_root/ghostty/build.zig.zon" | head -1
)"
actual="$(ghostty_minimum_zig_version "$manifest_root")"

if [[ -z "$expected" || "$actual" != "$expected" ]]; then
  echo "Ghostty Zig version mismatch: expected '$expected', helper returned '$actual'" >&2
  exit 1
fi

for compatible_version in \
  "$actual" \
  "${actual%.*}.$((10#${actual##*.} + 1))" \
  "${actual}-dev.1+test"; do
  if ! ghostty_zig_version_is_compatible "$compatible_version" "$actual"; then
    echo "Ghostty-compatible Zig version rejected: $compatible_version >= $actual" >&2
    exit 1
  fi
done

IFS=. read -r actual_major actual_minor actual_patch <<< "$actual"
incompatible_versions=(
  "$((10#$actual_major + 1)).${actual_minor}.${actual_patch}"
  "${actual_major}.$((10#$actual_minor + 1)).${actual_patch}"
)
if (( 10#$actual_patch > 0 )); then
  incompatible_versions+=("${actual_major}.${actual_minor}.$((10#$actual_patch - 1))")
fi
incompatible_versions+=("invalid")
for incompatible_version in "${incompatible_versions[@]}"; do
  if ghostty_zig_version_is_compatible "$incompatible_version" "$actual"; then
    echo "Incompatible Zig version accepted: $incompatible_version for $actual" >&2
    exit 1
  fi
done

cat > "$TMP_DIR/zig" <<EOF
#!/usr/bin/env bash
printf '%s\n' '$actual'
EOF
chmod +x "$TMP_DIR/zig"

guard_output="$(PATH="$TMP_DIR:$PATH" ghostty_require_compatible_zig "$manifest_root")"
if [[ "$guard_output" != *"zig $actual found at $TMP_DIR/zig"* ]]; then
  echo "shared Zig guard did not validate the active compatible binary: $guard_output" >&2
  exit 1
fi

cat > "$TMP_DIR/zig" <<EOF
#!/usr/bin/env bash
printf '%s\n' '${actual_major}.$((10#$actual_minor + 1)).${actual_patch}'
EOF
chmod +x "$TMP_DIR/zig"
if PATH="$TMP_DIR:$PATH" ghostty_require_compatible_zig "$manifest_root" >/dev/null 2>&1; then
  echo "shared Zig guard accepted an incompatible active binary" >&2
  exit 1
fi

for consumer in \
  "$ROOT_DIR/scripts/install-zig-ci.sh" \
  "$ROOT_DIR/scripts/build-ghostty-cli-helper.sh" \
  "$ROOT_DIR/cmux-tui/apps/macos/TerminalBytesDemo/run-demo.sh"; do
  if ! grep -Eq 'ghostty_minimum_zig_version[[:space:]]+' "$consumer"; then
    echo "$(basename "$consumer") does not use the shared Ghostty Zig version" >&2
    exit 1
  fi
done

# Every workflow command that reads Ghostty's Zig manifest must initialize the
# submodule earlier in the same job. Scan all workflows so a new consumer is
# covered automatically instead of maintaining a list of job names.
"$guard_python" "$ROOT_DIR/tests/test_check_ghostty_zig_workflows.py"

"$guard_python" \
  "$ROOT_DIR/tests/check_ghostty_zig_workflows.py" \
  --require-setup-zig \
  "$ROOT_DIR/.github/workflows"

"$ROOT_DIR/tests/test_ghostty_cli_helper_cache.sh"

for consumer in "$ROOT_DIR/scripts/setup.sh" "$ROOT_DIR/scripts/ensure-ghosttykit.sh"; do
  if ! grep -Fq 'source "$SCRIPT_DIR/ghostty-zig-version.sh"' "$consumer" ||
     ! grep -Fq 'ghostty_require_compatible_zig "$PROJECT_DIR"' "$consumer"; then
    echo "$(basename "$consumer") does not enforce the manifest-derived Ghostty Zig version" >&2
    exit 1
  fi
done

if ! awk '
  /^  workflow-guard-tests:$/ { in_job = 1; next }
  in_job && /^  [[:alnum:]_-]+:$/ { exit }
  in_job && index($0, "scripts/ci/init-submodule.sh ghostty") { found = 1 }
  END { exit !found }
' "$ROOT_DIR/.github/workflows/ci-guards.yml"; then
  echo "workflow-guard-tests does not initialize Ghostty before reading its Zig manifest" >&2
  exit 1
fi

if GHOSTTY_ZIG_SOURCE=ghostty-fork ghostty_minimum_zig_version "$manifest_root" >/dev/null 2>&1; then
  echo "GHOSTTY_ZIG_SOURCE accepted an unknown source directory" >&2
  exit 1
fi

# cmux-tui builds libghostty-vt from the ghostty-next submodule. When it is
# checked out, the override must read that manifest, not the Mac app fork's.
next_manifest="$ROOT_DIR/ghostty-next/build.zig.zon"
if [[ -f "$next_manifest" ]]; then
  next_expected="$(
    sed -nE 's/^[[:space:]]*\.minimum_zig_version[[:space:]]*=[[:space:]]*"([^"]+)".*/\1/p' \
      "$next_manifest" | head -1
  )"
  next_actual="$(GHOSTTY_ZIG_SOURCE=ghostty-next ghostty_minimum_zig_version "$ROOT_DIR")"
  if [[ -z "$next_expected" || "$next_actual" != "$next_expected" ]]; then
    echo "ghostty-next Zig version mismatch: expected '$next_expected', helper returned '$next_actual'" >&2
    exit 1
  fi
fi

echo "PASS: cmux build scripts use Ghostty's declared Zig version ($actual)"
