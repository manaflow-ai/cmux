#!/usr/bin/env bash
# Whether Make cmux Yours' window (NSWindow identifier cmux.onboarding) shows its page to accessibility on a shipped
# first launch, read on a fleet Mac the way cmuxterm-hq's onboarding walk reads it (goal agent-shortcut-found, row
# shortcut/listed: "onboarding window AX tree empty ... holds only its title bar", every walk from 2026-11-29).
# The newest NEXT Nightly (or dmg=URL) as a fresh side instance (scripts/cmux-next/side-instance.sh), launched as the
# walk launches it: `open -g -n`, no flag, a throwaway HOME and CFFIXED_USER_HOME. Then, at each of LOOKS seconds after
# the launch, CuaDriver's get_window_state of that window (the walk's own depth and time budgets) and the window's
# CGWindow alpha, on-screen flag and layer. At the end, the app's onboarding, pages and WebKit log lines.
#   cmux-ci run --class light --label measure --label cua-driver-granted --display --target-worker HOST --pin-strict \
#     --script scripts/measure/onboarding-window-ax.sh --ref <sha> [--arg=dmg=URL] [--arg=looks=5,20,40,80,130]
# Prints `OWAX t=S content=N webarea=0|1 alpha=A onscreen=0|1 ...` per look and `OWAX verdict=...`; exit 0 when every
# look after the first shows page content, 1 when a look holds only the title bar, 3 when it could not read.
# It changes no default and no account state: the copy has its own bundle id and the home is a temp folder.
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
[[ -x "$cua" ]] || { echo "OWAX no CuaDriver (schedule with --label cua-driver-granted)"; exit 3; }
if [[ -z "$dmg" ]]; then
  dmg="$(curl -fsSL --retry 3 --retry-all-errors https://files-next.cmux.com/nightly-next/appcast-arm64.xml \
    | grep -oE 'url="https://[^"]+-macos-arm64-[0-9]+\.dmg"' | head -1 | cut -d'"' -f2)"
  [[ "$dmg" == https://* ]] || { echo "OWAX no nightly DMG in the feed"; exit 3; }
fi
echo "OWAX host $(hostname -s) macOS $(sw_vers -productVersion) user $(id -un) console $(stat -f %Su /dev/console) session $(launchctl managername) dmg $dmg"

work="$(mktemp -d "${TMPDIR:-/tmp}/onboarding-window-ax.XXXXXX")"
mkdir -p "$work/side" "$work/app"; CMUX_SIDE_ROOT="$(cd "$work/side" && pwd -P)"; export CMUX_SIDE_ROOT
home=""
side="$root/scripts/cmux-next/side-instance.sh"
name="owax" mnt=""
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
home="$(mktemp -d /private/tmp/owax-home.XXXXXX)"; mkdir -p "$home/Library/Preferences"

measure_download_nightly_dmg "$dmg" "$work/nightly.dmg" "cmux-measure/1" "OWAX" || { echo "OWAX download failed"; exit 3; }
mnt="$work/mnt"; mkdir -p "$mnt"
hdiutil attach -nobrowse -readonly -mountpoint "$mnt" "$work/nightly.dmg" >/dev/null || exit 3
app="$work/app/cmux NIGHTLY.app"
ditto "$(find "$mnt" -maxdepth 1 -name '*.app' | head -1)" "$app" || exit 3
measure_detach_dmg "$mnt" || exit 3
mnt=""
"$side" make "$name" --from "$app" --label "cmux owax" >"$work/make.log" 2>&1 || { cat "$work/make.log"; exit 3; }
copy="$("$side" path "$name")"
bid="$(/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" "$copy/Contents/Info.plist")"
echo "OWAX app build $(/usr/libexec/PlistBuddy -c "Print :CFBundleVersion" "$copy/Contents/Info.plist") bundle $bid"
start="$(date '+%Y-%m-%d %H:%M:%S')"
CMUX_SIDE_PLACEMENT=shown "$side" launch "$name" --shown --env "HOME=$home" --env "CFFIXED_USER_HOME=$home" \
  >"$work/launch.log" 2>&1 || { cat "$work/launch.log"; exit 3; }
pid=""
for _ in $(seq 60); do pid="$(pgrep -nf "$copy/Contents/MacOS/cmux\$" | head -1)"; [[ -n "$pid" ]] && break; sleep 1; done
[[ -n "$pid" ]] || { echo "OWAX verdict=no-app"; cat "$work/launch.log"; exit 3; }
python3 -I "$root/scripts/measure/onboarding-window-ax.py" "$pid" "$looks"
rc=$?
echo "OWAX log (pid ${pid:-none})"
[[ -n "$pid" ]] && /usr/bin/log show --start "$start" --style compact --info --predicate \
  "processID == $pid AND (category == \"onboarding\" OR category CONTAINS[c] \"page\" OR category CONTAINS[c] \"window\" OR category CONTAINS[c] \"activation\")" \
  2>/dev/null | tail -120
/usr/bin/log show --start "$start" --style compact --predicate \
  'process == "com.apple.WebKit.WebContent" AND (eventMessage CONTAINS[c] "suspend" OR eventMessage CONTAINS[c] "crash" OR eventMessage CONTAINS[c] "terminat" OR eventMessage CONTAINS[c] "accessib")' \
  2>/dev/null | tail -40
exit "$rc"
