#!/usr/bin/env bash
# Regression test for create-dmg kit packing on persistent runners.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf -- "$work"' EXIT

runner_temp="$work/runner-temp"
prefix="$work/npm-global"
fake_bin="$work/bin"
mkdir -p "$runner_temp" "$prefix/lib/node_modules/create-dmg" "$fake_bin"

cat > "$fake_bin/node" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "fake-node"
EOF
chmod +x "$fake_bin/node"

printf '%s\n' old > "$prefix/lib/node_modules/create-dmg/cli.js"
RUNNER_TEMP="$runner_temp" npm_config_prefix="$prefix" PATH="$fake_bin:$PATH" \
  bash "$ROOT_DIR/scripts/create-dmg-kit.sh" pack

printf '%s\n' new > "$prefix/lib/node_modules/create-dmg/cli.js"
RUNNER_TEMP="$runner_temp" npm_config_prefix="$prefix" PATH="$fake_bin:$PATH" \
  bash "$ROOT_DIR/scripts/create-dmg-kit.sh" pack

archive="$runner_temp/live-code-variant/create-dmg-kit.tar.gz"
mapfile -t entries < <(tar -tzf "$archive")
[[ "${entries[*]}" == *"./lib/node_modules/create-dmg/cli.js"* ]] || {
  echo "FAIL: kit archive has no create-dmg cli" >&2
  exit 1
}
[[ "$(printf '%s\n' "${entries[@]}" | grep -c '/lib/node_modules/create-dmg/cli.js$')" == 1 ]] || {
  echo "FAIL: kit archive contains stale or nested create-dmg copies" >&2
  printf '%s\n' "${entries[@]}" >&2
  exit 1
}

echo "PASS: repeated packing creates one clean create-dmg kit"
