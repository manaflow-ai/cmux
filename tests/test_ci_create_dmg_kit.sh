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
entries="$(tar -tzf "$archive")"
printf '%s\n' "$entries" | grep -Fqx './lib/node_modules/create-dmg/cli.js' || {
  echo "FAIL: kit archive has no create-dmg cli" >&2
  exit 1
}
[[ "$(printf '%s\n' "$entries" | grep -c '/lib/node_modules/create-dmg/cli.js$')" == 1 ]] || {
  echo "FAIL: kit archive contains stale or nested create-dmg copies" >&2
  printf '%s\n' "$entries" >&2
  exit 1
}

echo "PASS: repeated packing creates one clean create-dmg kit"

# With no node on PATH the install step must say so, not exit 1 with an empty log (run 49614684103).
# BASH_ENV is cleared for the child bash: CI sets it to a $(...) that runs commands, and under the empty PATH that
# startup file dies before the script runs, with no output (Changed test files, run 49630234603).
empty_path="$work/empty-path"
mkdir -p "$empty_path"
set +e
out="$(BASH_ENV= RUNNER_TEMP="$runner_temp" GITHUB_PATH="$work/github-path" CREATE_DMG_VERSION=0.0.0 PATH="$empty_path" \
  "$BASH" "$ROOT_DIR/scripts/ci/nightly-steps/install-create-dmg.sh" 2>&1)"
status=$?
set -e
[[ "$status" != 0 ]] || { echo "FAIL: install-create-dmg.sh succeeded with no node on PATH" >&2; exit 1; }
printf '%s\n' "$out" | grep -Fq 'no node on PATH' || {
  echo "FAIL: install-create-dmg.sh failed without naming the missing node:" >&2
  printf '%s\n' "$out" >&2
  exit 1
}

# A failing pack names its line and command.
set +e
out="$(BASH_ENV= RUNNER_TEMP="$runner_temp" npm_config_prefix="$prefix" PATH="$empty_path" \
  "$BASH" "$ROOT_DIR/scripts/create-dmg-kit.sh" pack 2>&1)"
status=$?
set -e
[[ "$status" != 0 ]] && printf '%s\n' "$out" | grep -Fq '::error::create-dmg-kit.sh line' || {
  echo "FAIL: create-dmg-kit.sh pack failed silently (status $status):" >&2
  printf '%s\n' "$out" >&2
  exit 1
}

echo "PASS: install and pack name their failure"

# Synced install-create-dmg.sh persistent cache skips repeat npm install for the same version + Node ABI.
cache_work="$work/cache-test"
cache_bin="$cache_work/bin"
cache_dir="$cache_work/cache"
npm_calls="$cache_work/npm.calls"
mkdir -p "$cache_bin" "$cache_work/run1" "$cache_work/run2"
cat > "$cache_bin/node" <<'NEOF'
#!/usr/bin/env bash
if [ "${1:-}" = "-p" ]; then
  printf '%s\n' "127"
  exit 0
fi
printf '%s\n' "ran-cli:$*"
NEOF
cat > "$cache_bin/npm" <<'NEOF'
#!/usr/bin/env bash
if [ "${1:-}" = "config" ]; then
  exit 1
fi
printf '%s\n' "$*" >> "$FAKE_NPM_CALLS"
mkdir -p "$npm_config_prefix/lib/node_modules/create-dmg"
printf '// fake create-dmg\n' > "$npm_config_prefix/lib/node_modules/create-dmg/cli.js"
NEOF
chmod +x "$cache_bin/node" "$cache_bin/npm"

BASH_ENV= RUNNER_TEMP="$cache_work/run1" GITHUB_PATH="$cache_work/run1/gh-path" \
  CREATE_DMG_VERSION="8.0.0" CMUX_DISABLE_RESIDENT_RELEASE_HELPERS=1 \
  CMUX_CREATE_DMG_CACHE_DIR="$cache_dir" FAKE_NPM_CALLS="$npm_calls" \
  PATH="$cache_bin:$PATH" bash "$ROOT_DIR/scripts/ci/nightly-steps/install-create-dmg.sh" >/dev/null
[[ "$(wc -l < "$npm_calls" | tr -d " ")" == 1 ]] || { echo "FAIL: expected 1 npm install on cold cache" >&2; exit 1; }

BASH_ENV= RUNNER_TEMP="$cache_work/run2" GITHUB_PATH="$cache_work/run2/gh-path" \
  CREATE_DMG_VERSION="8.0.0" CMUX_DISABLE_RESIDENT_RELEASE_HELPERS=1 \
  CMUX_CREATE_DMG_CACHE_DIR="$cache_dir" FAKE_NPM_CALLS="$npm_calls" \
  PATH="$cache_bin:$PATH" bash "$ROOT_DIR/scripts/ci/nightly-steps/install-create-dmg.sh" >/dev/null
[[ "$(wc -l < "$npm_calls" | tr -d " ")" == 1 ]] || { echo "FAIL: warm cache should skip npm install" >&2; exit 1; }
[[ -f "$cache_work/run2/npm-global/lib/node_modules/create-dmg/cli.js" ]] || { echo "FAIL: warm cache did not populate npm_config_prefix" >&2; exit 1; }
echo "PASS: create-dmg persistent cache skips repeat npm install on same version and Node ABI"
