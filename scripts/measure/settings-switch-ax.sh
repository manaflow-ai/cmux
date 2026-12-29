#!/usr/bin/env bash
# Whether Settings > General shows "Start Agent from Any App" as a switch to accessibility on the newest NEXT Nightly
# (goal agent-shortcut-found: feature-flow agent-shortcut step 6 "0 elements match AXCheckBox|AXSwitch +labelContains").
# Same launch as onboarding-window-ax.sh; then `settings open general` on the copy's own socket and CuaDriver's
# get_window_state of every window, listing each element whose label names the setting and every role seen.
#   cmux-ci run --class light --label measure --label cua-driver-granted --display --target-worker HOST --pin-strict \
#     --script scripts/measure/settings-switch-ax.sh --ref <sha>
# Prints `SSAX ...` lines; exit 0 when a switch-like element names it, 1 when none does, 3 when it could not read.
set -uo pipefail
# shellcheck source=scripts/measure/nightly-dmg-cache.sh
source "$(cd "$(dirname "$0")" && pwd)/nightly-dmg-cache.sh"
cd "$(dirname "$0")/../.." || exit 3
root="$PWD"
dmg="" looks="5,20,40,80,130"
for arg in "$@"; do
  case "$arg" in
    dmg=https://*) dmg="${arg#dmg=}" ;;
    looks=*) looks="${arg#looks=}" ;;
    *) echo "unknown argument: $arg" >&2; exit 2 ;;
  esac
done
cua=/Applications/CuaDriver.app/Contents/MacOS/cua-driver
[[ -x "$cua" ]] || { echo "SSAX no CuaDriver (schedule with --label cua-driver-granted)"; exit 3; }
if [[ -z "$dmg" ]]; then
  dmg="$(curl -fsSL --retry 3 --retry-all-errors https://files-next.cmux.com/nightly-next/appcast-arm64.xml \
    | grep -oE 'url="https://[^"]+-macos-arm64-[0-9]+\.dmg"' | head -1 | cut -d'"' -f2)"
  [[ "$dmg" == https://* ]] || { echo "SSAX no nightly DMG in the feed"; exit 3; }
fi
echo "SSAX host $(hostname -s) macOS $(sw_vers -productVersion) user $(id -un) console $(stat -f %Su /dev/console) session $(launchctl managername) dmg $dmg"

work="$(mktemp -d "${TMPDIR:-/tmp}/settings-switch-ax.XXXXXX")"
mkdir -p "$work/side" "$work/app"; CMUX_SIDE_ROOT="$(cd "$work/side" && pwd -P)"; export CMUX_SIDE_ROOT
home=""
side="$root/scripts/cmux-next/side-instance.sh"
name="ssax" mnt=""
cleanup() {
  "$side" stop "$name" >/dev/null 2>&1 || true
  "$side" remove "$name" >/dev/null 2>&1 || true
  [[ -n "$mnt" ]] && measure_detach_dmg "$mnt"
  rm -rf "$work" ${home:+"$home"}
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
# The short /private/tmp home is made only once the trap above removes it.
home="$(mktemp -d /private/tmp/ssax-home.XXXXXX)"; mkdir -p "$home/Library/Preferences"

measure_download_nightly_dmg "$dmg" "$work/nightly.dmg" "cmux-measure/1" "SSA" || { echo "SSAX download failed"; exit 3; }
mnt="$work/mnt"; mkdir -p "$mnt"
hdiutil attach -nobrowse -readonly -mountpoint "$mnt" "$work/nightly.dmg" >/dev/null || exit 3
app="$work/app/cmux NIGHTLY.app"
ditto "$(find "$mnt" -maxdepth 1 -name '*.app' | head -1)" "$app" || exit 3
measure_detach_dmg "$mnt" || exit 3
mnt=""
"$side" make "$name" --from "$app" --label "cmux ssax" >"$work/make.log" 2>&1 || { cat "$work/make.log"; exit 3; }
copy="$("$side" path "$name")"
bid="$(/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" "$copy/Contents/Info.plist")"
echo "SSAX app build $(/usr/libexec/PlistBuddy -c "Print :CFBundleVersion" "$copy/Contents/Info.plist") bundle $bid"
start="$(date '+%Y-%m-%d %H:%M:%S')"
CMUX_SIDE_PLACEMENT=shown "$side" launch "$name" --shown --env "HOME=$home" --env "CFFIXED_USER_HOME=$home" \
  >"$work/launch.log" 2>&1 || { cat "$work/launch.log"; exit 3; }
pid=""
for _ in $(seq 60); do pid="$(pgrep -nf "$copy/Contents/MacOS/cmux\$" | head -1)"; [[ -n "$pid" ]] && break; sleep 1; done
[[ -n "$pid" ]] || { echo "SSAX verdict=no-app"; cat "$work/launch.log"; exit 3; }
sock="$("$side" socket "$name")"
python3 -I "$root/scripts/measure/settings-switch-ax.py" "$pid" "$side" "$name"
rc=$?
exit "$rc"
