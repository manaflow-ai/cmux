#!/usr/bin/env bash
# scripts/ci/tests/package-test-lane-virtual-display.test.sh: a display step with CMUX_CI_VIRTUAL_DISPLAY holds the
# bench's 120 Hz virtual display (scripts/ci/frame-pacing/vdisplay.m) for its suites and stops it when the step ends,
# passing or failing; without the variable, or off a display step, it starts none; a mode other than main or mirror
# is refused.
#
# 2026-12-23: display steps reported their test window not visible (occlusion without .visible), so the Sidebar Metal
# spinner and theme-blend tests could not run in CI; a window on the bench's virtual display shows. The test fakes
# clang (the built VDisplay prints its ready line and records its arguments and its stop), codesign, osascript (one
# screen) and swift.
# guard-inputs: scripts/ci/ scripts/cmux-next/stale-pcm-retry-needed.sh
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/../../.." && pwd)
tmp=$(mktemp -d)
trap 'pkill -f "$tmp/" 2>/dev/null || true; rm -rf "$tmp"' EXIT
repo="$tmp/repo"
mkdir -p "$repo/scripts/ci" "$repo/scripts/cmux-next" "$repo/Packages/macOS/Fake" "$tmp/bin"
# The lane and everything under scripts/ci it sources, imports or runs by path (see package-test-lane-sdkroot.test.sh).
cp -R "$ROOT/scripts/ci/." "$repo/scripts/ci/"
cp "$ROOT/scripts/cmux-next/stale-pcm-retry-needed.sh" "$repo/scripts/cmux-next/"
printf '// swift-tools-version:5.9\nimport PackageDescription\nlet package = Package(name: "Fake")\n' \
  > "$repo/Packages/macOS/Fake/Package.swift"
dev="$tmp/Xcode_27.2.app/Contents/Developer"
mkdir -p "$dev/Platforms/MacOSX.platform/Developer/SDKs/MacOSX27.2.sdk"
cat > "$tmp/bin/xcrun" <<'SH'
#!/usr/bin/env bash
for a in "$@"; do
  if [ "$a" = --show-sdk-path ]; then echo "$DEVELOPER_DIR/Platforms/MacOSX.platform/Developer/SDKs/MacOSX27.2.sdk"; exit 0; fi
done
if [ "${1:-}" = clang ]; then
  out=""; while [ "$#" -gt 0 ]; do [ "$1" = -o ] && out="$2"; shift; done
  [ -n "$out" ] || exit 1
  cat > "$out" <<'VD'
#!/usr/bin/env bash
echo "$*" > "$FAKE_VD_ARGS"
trap 'echo stopped > "$FAKE_VD_STOP"; exit 0' TERM
echo "ready 7 8.33 main=7 size=2880x1800 visible=1440x900 scale=2 drawn=0.10 maxfps=120"
for _ in $(seq 600); do sleep 0.1; done
VD
  chmod +x "$out"; exit 0
fi
exit 1
SH
cat > "$tmp/bin/swift" <<'SH'
#!/usr/bin/env bash
case "$1" in
  build) echo "Build complete!"; exit 0 ;;
  test)
    if [ "${2:-}" = list ]; then echo "FakeTests.FakeSuite/one()"; exit 0; fi
    if [ "$FAKE_MODE" = fail ]; then echo "✘ Test run with 1 test in 1 suite failed after 0.1 seconds with 1 issue."; exit 1; fi
    echo "✔ Test run with 1 test in 1 suite passed after 0.1 seconds."; exit 0 ;;
esac
exit 0
SH
printf '#!/usr/bin/env bash\necho 1\n' > "$tmp/bin/osascript"
printf '#!/usr/bin/env bash\nexit 0\n' > "$tmp/bin/codesign"
chmod +x "$tmp/bin/xcrun" "$tmp/bin/swift" "$tmp/bin/osascript" "$tmp/bin/codesign"
ln -s "$(python3 -c 'import sys; print(sys.executable)')" "$tmp/bin/python3"
fails=0
lane() {
  local mode="$1" out status=0
  rm -f "$tmp/vd-args" "$tmp/vd-stop"
  out=$(cd "$repo" && env ${LANE_ENV:-} PATH="$tmp/bin:$PATH" DEVELOPER_DIR="$dev" TMPDIR="$tmp" \
    FAKE_MODE="$mode" FAKE_VD_ARGS="$tmp/vd-args" FAKE_VD_STOP="$tmp/vd-stop" RUNNER_TEMP="$tmp" \
    CMUX_PACKAGE_LANE_TEST_OS=Darwin \
    CMUX_SWIFT_TEST_STALL_SECONDS=30 CMUX_SWIFT_PACKAGE_TEST_TIMEOUT_SECONDS=60 \
    bash scripts/ci/package-test-lane.sh suite Packages/macOS/Fake FakeTests 2>&1) || status=$?
  LANE_OUT="$out"; LANE_STATUS=$status
  # The stop is the trap's last act before the lane exits; give the fake's TERM handler a moment to write.
  for _ in $(seq 30); do [ -f "$tmp/vd-stop" ] || [ ! -f "$tmp/vd-args" ] && break; sleep 0.1; done
}
for mode in ok fail; do
  LANE_ENV="CMUX_CI_DISPLAY_ROUTED=1 CMUX_CI_VIRTUAL_DISPLAY=mirror" lane "$mode"
  want=0; [ "$mode" = fail ] && want=1
  if [ "$LANE_STATUS" -ne "$want" ]; then
    printf "FAIL: a %s suite with the virtual display exited %s (want %s):\n%s\n" "$mode" "$LANE_STATUS" "$want" "$LANE_OUT" >&2; fails=$((fails + 1))
  fi
  if [[ "$LANE_OUT" != *"display step: virtual display (mirror): ready 7 "* ]]; then
    printf "FAIL: the %s step did not report its virtual display ready:\n%s\n" "$mode" "$LANE_OUT" >&2; fails=$((fails + 1))
  fi
  if [ "$(cat "$tmp/vd-args" 2>/dev/null)" != "120 2400 mirror 1440x900 hidpi" ]; then
    echo "FAIL: the virtual display started with '$(cat "$tmp/vd-args" 2>/dev/null)', not '120 2400 mirror 1440x900 hidpi'" >&2; fails=$((fails + 1))
  fi
  if [ ! -f "$tmp/vd-stop" ]; then
    echo "FAIL: the $mode step left its virtual display running" >&2; fails=$((fails + 1))
  fi
done
LANE_ENV="CMUX_CI_DISPLAY_ROUTED=1" lane ok
if [ -f "$tmp/vd-args" ] || [[ "$LANE_OUT" == *"virtual display"* ]]; then
  echo "FAIL: a display step without CMUX_CI_VIRTUAL_DISPLAY started a virtual display: $LANE_OUT" >&2; fails=$((fails + 1))
fi
LANE_ENV="CMUX_CI_VIRTUAL_DISPLAY=mirror" lane ok
if [ -f "$tmp/vd-args" ]; then
  echo "FAIL: a step off the display route started a virtual display" >&2; fails=$((fails + 1))
fi
LANE_ENV="CMUX_CI_DISPLAY_ROUTED=1 CMUX_CI_VIRTUAL_DISPLAY=sideways" lane ok
if [ "$LANE_STATUS" -ne 2 ] || [[ "$LANE_OUT" != *"CMUX_CI_VIRTUAL_DISPLAY takes main or mirror"* ]]; then
  echo "FAIL: an unknown virtual display mode gave exit $LANE_STATUS: $LANE_OUT" >&2; fails=$((fails + 1))
fi
if [ "$fails" -ne 0 ]; then exit 1; fi
echo "package-test-lane virtual display: ok"
