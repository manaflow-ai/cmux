#!/usr/bin/env bash
# Verify bounded parallel inner codesign in codesign-parallel.sh,
# sign-cmux-bundle-helpers.sh, sign-cef.sh, and remote-browser-host-layout.sh.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/test-codesign-parallel.XXXXXX")"
trap 'rm -rf "$TMP_DIR"' EXIT

fail() { echo "FAIL: $*" >&2; exit 1; }
now_ms() { python3 -c 'import time; print(int(time.monotonic() * 1000))'; }

# 1. Direct helper tests: parallel speedup, deterministic log order, fail-closed, serial mode.
# shellcheck source=../scripts/codesign-parallel.sh
source "$ROOT/scripts/codesign-parallel.sh"

t0="$(now_ms)"
cmux_codesign_parallel_init 6
out="$TMP_DIR/direct.out"
for n in 1 2 3 4 5 6; do
  cmux_codesign_parallel_run "item-$n" bash -c 'sleep 0.35; echo "done-$1"' _ "$n"
done
cmux_codesign_parallel_wait >"$out"
elapsed=$(( $(now_ms) - t0 ))
(( elapsed < 1400 )) || fail "6x0.35s parallel jobs took ${elapsed}ms (expected < 1400ms)"
expected="$(printf 'done-%s\n' 1 2 3 4 5 6)"
[[ "$(cat "$out")" == "$expected" ]] || fail "deterministic output order broken: $(cat "$out")"

# Fail-closed check: one failing job must fail wait and surface stderr.
cmux_codesign_parallel_init 4
cmux_codesign_parallel_run "ok" bash -c 'echo "good"'
cmux_codesign_parallel_run "bad" bash -c 'echo "boom-from-worker" >&2; exit 17'
rc=0
cmux_codesign_parallel_wait >"$TMP_DIR/fail.out" 2>"$TMP_DIR/fail.err" || rc=$?
[[ "$rc" -eq 17 ]] || fail "expected exit 17 from failing worker, got $rc"
grep -q "boom-from-worker" "$TMP_DIR/fail.err" || fail "missing stderr from failing worker"

# Serial mode (CMUX_CODESIGN_JOBS=1).
cmux_codesign_parallel_init 1
cmux_codesign_parallel_run "serial" bash -c 'echo "serial-ok"' >"$TMP_DIR/serial.out"
cmux_codesign_parallel_wait
[[ "$(cat "$TMP_DIR/serial.out")" == "serial-ok" ]] || fail "serial mode failed"

# Shared stub codesign & file tools for script-level tests.
mkdir -p "$TMP_DIR/bin"
cat > "$TMP_DIR/bin/codesign" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
target=""
for a in "$@"; do
  target="$a"
done
if [[ -n "${STUB_FAIL_MATCH:-}" && "$target" == *"$STUB_FAIL_MATCH"* ]]; then
  echo "stub-codesign-error: $target" >&2
  exit 1
fi
sleep "${STUB_SLEEP:-0.30}"
if [[ -n "${STUB_LOG:-}" ]]; then
  printf '%s\n' "$target" >> "$STUB_LOG"
fi
STUB
cat > "$TMP_DIR/bin/file" <<'STUB'
#!/usr/bin/env bash
if [[ "${2:-}" == *non-macho* ]]; then
  echo "POSIX shell script"
else
  echo "Mach-O 64-bit executable arm64"
fi
STUB
chmod +x "$TMP_DIR/bin/codesign" "$TMP_DIR/bin/file"

# 2. sign-cmux-bundle-helpers.sh: 6 Mach-O helpers sign concurrently and fail closed.
APP="$TMP_DIR/helpers/cmux.app"
mkdir -p "$APP/Contents/Resources/bin" "$APP/Contents/Resources/libexec"
cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key><string>com.cmuxterm.app.nightly</string>
  <key>CFBundleName</key><string>cmux NIGHTLY</string>
</dict>
</plist>
PLIST
for h in bin/cmux bin/ghostty bin/optchat-chief bin/cmux-diff-sidecar bin/cmux-mobile-host libexec/cmux-server-helper; do
  printf '#!/bin/sh\n' > "$APP/Contents/Resources/$h"
  chmod +x "$APP/Contents/Resources/$h"
done
printf '#!/bin/sh\n' > "$APP/Contents/Resources/bin/non-macho-script"
chmod +x "$APP/Contents/Resources/bin/non-macho-script"
ln -s cmux "$APP/Contents/Resources/bin/cmux-tui"

STUB_LOG="$TMP_DIR/helpers.log"
t0="$(now_ms)"
CMUX_CODESIGN_TOOL="$TMP_DIR/bin/codesign" \
  CMUX_FILE_TOOL="$TMP_DIR/bin/file" \
  CMUX_BUNDLE_SERVER_HELPER_TOOL=/usr/bin/true \
  CMUX_CODESIGN_TIMESTAMP_URL=none \
  CMUX_CODESIGN_JOBS=6 \
  STUB_LOG="$STUB_LOG" STUB_SLEEP=0.35 \
  "$ROOT/scripts/sign-cmux-bundle-helpers.sh" "$APP" "$ROOT/cmux-helper.entitlements" "Developer ID Application: Test" \
  >"$TMP_DIR/helpers.out" 2>"$TMP_DIR/helpers.err"
elapsed=$(( $(now_ms) - t0 ))
(( elapsed < 1500 )) || fail "6 helpers took ${elapsed}ms (expected < 1500ms in parallel)"
signed_count="$(wc -l < "$STUB_LOG" | tr -d ' ')"
[[ "$signed_count" -eq 6 ]] || fail "expected 6 signed helpers, got $signed_count"

if CMUX_CODESIGN_TOOL="$TMP_DIR/bin/codesign" \
  CMUX_FILE_TOOL="$TMP_DIR/bin/file" \
  CMUX_BUNDLE_SERVER_HELPER_TOOL=/usr/bin/true \
  CMUX_CODESIGN_TIMESTAMP_URL=none \
  CMUX_CODESIGN_JOBS=6 \
  STUB_SLEEP=0.05 STUB_FAIL_MATCH="ghostty" \
  "$ROOT/scripts/sign-cmux-bundle-helpers.sh" "$APP" "$ROOT/cmux-helper.entitlements" "Developer ID Application: Test" \
  >"$TMP_DIR/helpers-fail.out" 2>"$TMP_DIR/helpers-fail.err"; then
  fail "sign-cmux-bundle-helpers.sh succeeded despite failing helper codesign"
fi
grep -q "stub-codesign-error:" "$TMP_DIR/helpers-fail.err" || fail "missing failing helper stderr"

# 3. rbh_sign: 5 helpers sign concurrently BEFORE the enclosing host app.
RBH="$TMP_DIR/rbh/cmux-remote-browser-host.app"
for suffix in "" " (GPU)" " (Renderer)" " (Plugin)" " (Alerts)"; do
  mkdir -p "$RBH/Contents/Frameworks/cmux-remote-browser-host Helper${suffix}.app"
done
RBH_LOG="$TMP_DIR/rbh.log"
t0="$(now_ms)"
(
  export CMUX_CODESIGN_TOOL="$TMP_DIR/bin/codesign"
  export CMUX_CODESIGN_TIMESTAMP_URL=none
  export CMUX_CODESIGN_JOBS=5
  export STUB_LOG="$RBH_LOG"
  export STUB_SLEEP=0.35
  # shellcheck source=../scripts/cmux-next/remote-browser-host-layout.sh
  source "$ROOT/scripts/cmux-next/remote-browser-host-layout.sh"
  rbh_sign "$RBH" "Developer ID Application: Test"
) >"$TMP_DIR/rbh.out" 2>"$TMP_DIR/rbh.err"
elapsed=$(( $(now_ms) - t0 ))
# 5 helpers in parallel (0.35s) + enclosing host app (0.35s) = ~0.7s vs 2.1s serial.
(( elapsed < 1600 )) || fail "rbh_sign took ${elapsed}ms (expected < 1600ms)"
[[ "$(wc -l < "$RBH_LOG" | tr -d ' ')" -eq 6 ]] || fail "expected 6 rbh_sign targets"
[[ "$(tail -n 1 "$RBH_LOG")" == "$RBH" ]] || fail "enclosing host app must be signed LAST (got $(tail -n 1 "$RBH_LOG"))"

# 4. sign-cef.sh: shim + 5 helpers sign concurrently after framework.
CEF_APP="$TMP_DIR/cef/cmux.app"
mkdir -p "$CEF_APP/Contents/Frameworks/Chromium Embedded Framework.framework/Versions/A/Libraries"
touch "$CEF_APP/Contents/Frameworks/libcmux_cef_shim.dylib"
for suffix in "" " (GPU)" " (Renderer)" " (Plugin)" " (Alerts)"; do
  mkdir -p "$CEF_APP/Contents/Frameworks/cmux Helper${suffix}.app"
done
CEF_LOG="$TMP_DIR/cef.log"
t0="$(now_ms)"
CMUX_CODESIGN_TOOL="$TMP_DIR/bin/codesign" \
  CMUX_CODESIGN_TIMESTAMP_URL=none \
  CMUX_CODESIGN_JOBS=6 \
  STUB_LOG="$CEF_LOG" STUB_SLEEP=0.35 \
  "$ROOT/scripts/cmux-next/sign-cef.sh" "$CEF_APP" "Developer ID Application: Test" \
  >"$TMP_DIR/cef.out" 2>"$TMP_DIR/cef.err"
elapsed=$(( $(now_ms) - t0 ))
# framework (0.35s) + 6 post-framework targets in parallel (0.35s) = ~0.7s vs 2.45s serial.
(( elapsed < 1700 )) || fail "sign-cef.sh took ${elapsed}ms (expected < 1700ms)"
[[ "$(wc -l < "$CEF_LOG" | tr -d ' ')" -eq 7 ]] || fail "expected 7 sign-cef.sh targets, got $(wc -l < "$CEF_LOG")"
[[ "$(head -n 1 "$CEF_LOG")" == *"Chromium Embedded Framework.framework" ]] || fail "CEF framework must be signed before helpers"

echo "PASS: parallel inner codesign tests"
