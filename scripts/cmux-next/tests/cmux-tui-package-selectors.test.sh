#!/usr/bin/env bash
# Regression guard for historical cmux-tui probe commits whose workspace predates one of the current crates.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/../../.." && pwd)
workflow="$ROOT/.github/workflows/cmux-tui-spec.yml"
judge="$ROOT/.github/workflows/cmux-next-post-merge.yml"
fail() { echo "FAIL: $*" >&2; exit 1; }

grep -q 'cargo metadata --locked --no-deps --format-version 1' "$workflow" \
  || fail "acpmux tests do not inspect the checked-out workspace"
grep -q 'workspace_packages\["\$package"\]=1' "$workflow" \
  || fail "workspace package names are not retained"
grep -q 'omitted_packages+=("\$package")' "$workflow" \
  || fail "missing -p selectors are not reported"
grep -Fq "container: \${{ '' }}" "$judge" \
  || fail "post-merge judge has no explicit host-native container declaration"

# The filtering loop must cover every package selector before the derived pkgs array is built.  This catches a
# future edit that adds a new -p entry below the guard and reintroduces the historical-probe failure.
metadata_line=$(grep -n 'cargo metadata --locked --no-deps --format-version 1' "$workflow" | head -1 | cut -d: -f1)
pkgs_line=$(grep -n '^          pkgs=() targets=()' "$workflow" | head -1 | cut -d: -f1)
(( metadata_line < pkgs_line )) || fail "package filtering runs after pkgs are derived"

# Execute the workflow block against a fixture workspace that predates acpmux-sandbox.  This uses the checked-in
# block itself, rather than a second implementation in the test, so a stale selector cannot quietly return.
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/bin"
cat > "$tmp/bin/cargo" <<'CARGO'
#!/usr/bin/env bash
[[ "$1" == metadata ]] || { echo "unexpected cargo invocation: $*" >&2; exit 1; }
cat <<'JSON'
{"packages":[{"name":"acpmux"},{"name":"acpmux-book"}]}
JSON
CARGO
chmod +x "$tmp/bin/cargo"
# Include the assignment immediately above the metadata command so the extracted block is runnable under set -u.
start=$((metadata_line - 1))
end=$(grep -n '# transfer_cli holds' "$workflow" | head -1 | cut -d: -f1)
sed -n "${start},$((end - 1))p" "$workflow" | sed 's/^          //' > "$tmp/filter.sh"
cat > "$tmp/harness.sh" <<'HARNESS'
#!/usr/bin/env bash
set -euo pipefail
suites=(--locked -p acpmux -p acpmux-sandbox --lib --test hub_integration)
RUNNER_TEMP="$1"
GITHUB_STEP_SUMMARY="$1/summary"
source "$1/filter.sh"
printf '%s\n' "${suites[@]}"
HARNESS
chmod +x "$tmp/harness.sh"
test_bash=${BASH:-bash}
for candidate in /opt/homebrew/bin/bash /usr/local/bin/bash; do
  if [[ -x "$candidate" ]]; then
    test_bash="$candidate"
    break
  fi
done
output=$(PATH="$tmp/bin:$PATH" "$test_bash" "$tmp/harness.sh" "$tmp") || fail "filter block refused fixture workspace"
grep -qxF acpmux < <(printf '%s\n' "$output") || fail "existing package was dropped: $output"
! grep -qxF acpmux-sandbox < <(printf '%s\n' "$output") || fail "stale package selector survived: $output"
grep -q 'acpmux-sandbox' "$tmp/summary" || fail "omitted package was not reported"

echo "cmux-tui package selector regression: PASS"
