#!/usr/bin/env bash
# Run the real platform passkey path on webauthn.io in a tagged DEV app on a CI-fleet Mac.
# Usage: cmux-ci run --class light --measurement --display \
#   --script scripts/measure/passkey-platform-macos.sh --ref SHA \
#   --arg build=JOB --artifact .build/passkey-platform/report.tgz
# Add --arg launch=1 for two fresh Chromium launches without a passkey dialog.
set -uo pipefail
cd "$(dirname "$0")/../.." || exit 3
root="$PWD"
out="$root/.build/passkey-platform"
[[ ! -e "$out" ]] || mine-trash "$out"
mkdir -p "$out"
source_arg=""
launch=0
for arg in "$@"; do
  case "$arg" in
    build=*) source_arg="${arg#build=}" ;;
    launch=1) launch=1 ;;
    *) echo "unknown argument: $arg" >&2; exit 2 ;;
  esac
done
[[ -n "$source_arg" ]] || { echo "passkey-platform: build=JOB or build=here is required" >&2; exit 2; }
work="$(mktemp -d "${TMPDIR:-/tmp}/passkey-platform.XXXXXX")"
mkdir -p "$work/side" && export CMUX_SIDE_ROOT="$(cd "$work/side" && pwd -P)"
side="$root/scripts/cmux-next/side-instance.sh"
name="passkey-platform"
app=""
cleanup() { "$side" remove "$name" >/dev/null 2>&1 || true; [[ ! -e "$work" ]] || mine-trash "$work"; }
trap cleanup EXIT
mkdir -p "$work/app"
if [[ "$source_arg" == here ]]; then
  tag="passkey-platform-$(git rev-parse --short=10 HEAD)"
  for sub in ghostty ghostty-next; do
    [[ -e "$sub/.git" ]] || git submodule update --init --depth 1 "$sub" || exit 1
  done
  [[ -f GhosttyKit.xcframework/Info.plist ]] || ./scripts/download-prebuilt-ghosttykit.sh || exit 1
  CMUX_DEV_BACKEND_MODE=local ./scripts/reload.sh --tag "$tag" 2>&1 | tee "$out/reload.log"
  built="$(sed -n '/^App path:/{n;s/^ *//;p;}' "$out/reload.log" | tail -n 1)"
  [[ -d "$built" ]] || { echo "passkey-platform: no app path" >&2; exit 1; }
  app="$work/app/$(basename "$built")"
  ditto "$built" "$app" || exit 3
else
  ci="$(command -v cmux-ci || true)"; ci="${ci:-$HOME/.local/bin/cmux-ci}"
  # The build worker's HOME contains the step id, which can make lane-gh's
  # broker socket exceed macOS's AF_UNIX path limit. Keep this helper's cache
  # under the already-short per-step temp directory while retaining the
  # worker's controller environment. The worker mounts the real broker at the
  # long HOME path, so expose it through a short symlink before invoking ci.
  export XDG_CACHE_HOME="$work/ci-cache"
  mkdir -p "$XDG_CACHE_HOME"
  broker="${LANE_GH_SOCKET:-$HOME/.cache/lane-gh/broker.sock}"
  mkdir -p "$work/lane-gh"
  ln -s "$broker" "$work/lane-gh/broker.sock"
  export LANE_GH_SOCKET="$work/lane-gh/broker.sock"
  "$ci" artifact "$source_arg" "$work/app.zip" || exit 3
  ditto -x -k "$work/app.zip" "$work/app" || exit 3
  app="$(find "$work/app" -maxdepth 3 -name '*.app' -prune -print | head -1)"
fi
[[ -f "$app/Contents/Info.plist" ]] || { echo "passkey-platform: no app bundle" >&2; exit 3; }
echo "PASSKEY_PLATFORM macOS=$(sw_vers -productVersion) model=$(sysctl -n hw.model) build=$source_arg"
if [[ "$launch" == 1 ]]; then
  printf '%s\n' '{"browser":{"defaultEngine":"chromium"}}' >"$work/chromium.json"
  rc=0
  for arm in a b; do
    name="passkey-launch-$arm"
    "$side" make "$name" --fresh --from "$app" --label "$name" >&2 || exit 3
    sock="$("$side" socket "$name")"
    start="$(python3 -c 'import time; print(int(time.time()*1000))')"
    SIDE_INSTANCE_CLI_WAIT_S=0 "$side" launch "$name" --shown \
      --env "CMUX_NEXT_CONFIG_FILE=$work/chromium.json" -- --skip-onboarding >&2 || exit 3
    pid="$(cat "$CMUX_SIDE_ROOT/$name/pid")" || exit 3
    python3 scripts/cmux-next/passkeys-roaming-e2e.py --socket "$sock" --pid "$pid" \
      --launch-start-ms "$start" --out "$out/$arm" 2>&1 | tee "$out/$arm.log"
    [[ "${PIPESTATUS[0]}" == 0 ]] || rc=1
    "$side" remove "$name" || exit 3
    printf '{"pid":%s,"start_epoch_ms":%s}\n' "$pid" "$start" | \
      python3 scripts/measure/launch-ready-cef.py | tee "$out/$arm-cef.json" || rc=1
  done
  tar -czf "$out/report.tgz" -C "$out" --exclude report.tgz . || exit 3
  exit "$rc"
fi
xcrun swift -e '
import LocalAuthentication
let context = LAContext()
_ = context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil)
print("PASSKEY_PLATFORM touchID=\(context.biometryType == .touchID)")
' || exit 3
"$side" make "$name" --from "$app" --label "passkey platform" >&2 || exit 3
"$side" launch "$name" --front -- --skip-onboarding >&2 || exit 3
sock="$("$side" socket "$name")"
python3 scripts/cmux-next/passkeys-roaming-e2e.py --socket "$sock" --site https://webauthn.io \
  --platform --platform-seconds 90 --transports '' --no-dialogs --out "$out" 2>&1 | tee "$out/run.log"
rc=${PIPESTATUS[0]}
tar -czf "$out/report.tgz" -C "$out" --exclude report.tgz . || exit 3
echo "PASSKEY_PLATFORM exit=$rc"
exit "$rc"
