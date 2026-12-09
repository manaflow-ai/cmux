#!/usr/bin/env bash
# base-autofix-repair.sh dumps the package with the Swift 6.2 toolchain from scripts/ci/ensure-swift.sh,
# never Docker: the runners lost Docker access (fire 63) and base autofix run 48203340246 failed in its
# CI target graph and autofix jobs with "permission denied while trying to connect to the docker API".
# guard-inputs: scripts/cmux-next/base-autofix-repair.sh
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
script="$here/../base-autofix-repair.sh"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

mkdir -p "$tmp/bin" "$tmp/toolchain" "$tmp/repo/Packages/macOS/CmuxNext"
# Docker is denied the way the runners deny it; the repair must not call it.
cat > "$tmp/bin/docker" <<'DOCKER'
#!/usr/bin/env bash
echo "docker $*" >> "$FAKE_CALLS"
echo 'permission denied while trying to connect to the docker API at unix:///var/run/docker.sock' >&2
exit 1
DOCKER
# A fake toolchain: swift records where and how it ran and prints a package dump.
cat > "$tmp/toolchain/swift" <<'SWIFT'
#!/usr/bin/env bash
echo "swift $* in $PWD" >> "$FAKE_CALLS"
echo '{"name":"CmuxNext"}'
SWIFT
# A fake ensure-swift.sh: progress lines, then the bin directory last (or nothing when FAKE_NO_SWIFT).
cat > "$tmp/ensure" <<'ENSURE'
#!/usr/bin/env bash
echo "Swift 6.2 toolchain: using the tool cache"
[[ -n "${FAKE_NO_SWIFT:-}" ]] && exit 1
echo "$FAKE_BIN"
ENSURE
# The repair itself only records the package dump it was handed.
cat > "$tmp/autofix" <<'AUTOFIX'
#!/usr/bin/env bash
prev=
for a; do [[ "$prev" == --package-dump ]] && cp "$a" "$FAKE_STATE/dump.json"; prev="$a"; done
exit 0
AUTOFIX
chmod +x "$tmp/bin/docker" "$tmp/toolchain/swift" "$tmp/ensure" "$tmp/autofix"

run() {
  rm -rf "$tmp/state"; mkdir -p "$tmp/state"; : > "$tmp/calls"
  PATH="$tmp/bin:$PATH" FAKE_CALLS="$tmp/calls" FAKE_STATE="$tmp/state" FAKE_BIN="$tmp/toolchain" \
    GRAPH=true CMUX_BASE_AUTOFIX_SCRIPT="$tmp/autofix" CMUX_BASE_AUTOFIX_ENSURE_SWIFT="$tmp/ensure" \
    "$script" "$tmp/repo" >"$tmp/out" 2>&1
}

run || { cat "$tmp/out" >&2; fail "the dump with the ensured toolchain should pass"; }
grep -q CmuxNext "$tmp/state/dump.json" || fail "the dump did not reach the repair"
grep -q "^swift package --scratch-path .* dump-package in $tmp/repo/Packages/macOS/CmuxNext\$" "$tmp/calls" \
  || fail "swift dump-package should run in the CmuxNext package: $(cat "$tmp/calls")"
grep -q '^docker' "$tmp/calls" && fail "the repair must not use Docker: $(cat "$tmp/calls")"
[[ -e "$tmp/repo/Packages/macOS/CmuxNext/.build" ]] && fail "the dump should leave no .build in the checkout"

if FAKE_NO_SWIFT=1 run; then fail "no toolchain should fail the repair"; fi
grep -q 'no Swift 6.2 toolchain' "$tmp/out" || fail "the error should say the toolchain is missing"
grep -q '^docker' "$tmp/calls" && fail "no Docker fallback"

echo "ok: base-autofix-repair dumps the package with ensure-swift.sh, no Docker"
