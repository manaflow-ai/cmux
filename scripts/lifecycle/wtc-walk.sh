#!/usr/bin/env bash
# Lifecycle audit part 5 (workspaces, tabs and chats): create, switch, rename, move, close and restore after
# relaunch, walked in a published cmux NEXT NIGHTLY on a fleet Mac, twice: a fresh profile (first launch of a new
# side copy) and an existing profile (the same copy quit and launched again with the state the first walk left).
#   cmux-ci run --class light --display --script scripts/lifecycle/wtc-walk.sh --ref <sha> \
#     [--arg=build=VERSION | --arg=dmg=URL] --artifact .build/wtc-walk/report.tgz --timeout 1800
# Leo, 2026-11-30: "there's prob a lot more lifecycle flows we need to audit and just have down pat for everybody".
# The copy is a side instance (scripts/cmux-next/side-instance.sh): its own bundle id, data and config; the Mac's own
# apps are untouched. Steps are wtc-walk.py's; report.tgz holds results.jsonl, a shot per step, the video and logs.
set -uo pipefail
cd "$(dirname "$0")/../.." || exit 3
root="$PWD"
out="$root/.build/wtc-walk"
rm -rf "$out" && mkdir -p "$out"
dmg="" build=""
for arg in "$@"; do
  case "$arg" in
    dmg=https://*) dmg="${arg#dmg=}" ;;
    build=*) build="${arg#build=}" ;;
    *) echo "unknown argument: $arg" >&2; exit 2 ;;
  esac
done
if [[ -n "$build" ]]; then
  [[ "$build" =~ ^[0-9]+$ ]] || { echo "build=VERSION takes a NIGHTLY build number" >&2; exit 2; }
  dmg="https://files-next.cmux.com/nightly-next/cmux-nightly-next-macos-arm64-$build.dmg"
fi
if [[ -z "$dmg" ]]; then
  dmg="$(curl -fsSL --retry 3 --retry-all-errors https://files-next.cmux.com/nightly-next/appcast-arm64.xml \
    | grep -oE 'url="https://[^"]+-macos-arm64-[0-9]+\.dmg"' | head -1 | cut -d'"' -f2)"
fi
[[ "$dmg" == https://* ]] || { echo "WTC FAIL rig: no nightly DMG in the feed"; exit 3; }
echo "WTC host $(hostname -s) macOS $(sw_vers -productVersion) user $(id -un) dmg $dmg"

work="$(mktemp -d "${TMPDIR:-/tmp}/wtc-walk.XXXXXX")"
mkdir -p "$work/side"; CMUX_SIDE_ROOT="$(cd "$work/side" && pwd -P)"; export CMUX_SIDE_ROOT
side="$root/scripts/cmux-next/side-instance.sh"
name="wtcwalk"
video_pid="" mnt=""
# shellcheck disable=SC2317  # run by the EXIT trap
cleanup() {
  [[ -n "$video_pid" ]] && { kill -INT "$video_pid" 2>/dev/null; wait "$video_pid" 2>/dev/null; }
  "$side" stop "$name" >/dev/null 2>&1 || true
  "$side" remove "$name" >/dev/null 2>&1 || true
  [[ -n "$mnt" ]] && hdiutil detach "$mnt" >/dev/null 2>&1
  tar -czf "$out/report.tgz" -C "$out" --exclude report.tgz . 2>/dev/null || true
  rm -rf "$work"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

curl -fsSL --proto '=https' --retry 3 --retry-all-errors -o "$work/nightly.dmg" "$dmg" || { echo "WTC FAIL rig: download failed"; exit 3; }
mnt="$work/mnt"; mkdir -p "$mnt" "$work/app"
hdiutil attach -nobrowse -readonly -mountpoint "$mnt" "$work/nightly.dmg" >/dev/null || exit 3
ditto "$(find "$mnt" -maxdepth 1 -name '*.app' | head -1)" "$work/app/cmux NIGHTLY.app"
hdiutil detach "$mnt" >/dev/null; mnt=""
pb() { [[ -f "$1/Contents/Info.plist" ]] || return 0; /usr/libexec/PlistBuddy -c "Print :$2" "$1/Contents/Info.plist" 2>/dev/null || true; }
echo "WTC app build $(pb "$work/app/cmux NIGHTLY.app" CFBundleVersion) commit $(pb "$work/app/cmux NIGHTLY.app" CMUXCommit)"
"$side" make "$name" --from "$work/app/cmux NIGHTLY.app" --label "cmux wtc walk" --neutral-shell >"$out/side.log" 2>&1 \
  || { echo "WTC FAIL rig: side make"; cat "$out/side.log"; exit 3; }

screencapture -v -V 1700 -x "$out/walk.mov" >"$out/video.log" 2>&1 &
video_pid=$!

walk() {  # $1: profile (fresh|existing)
  local profile="$1" sock status t0 t1
  mkdir -p "$out/$profile"
  t0="$(python3 -c 'import time; print(time.time())')"
  "$side" launch "$name" --front -- --skip-onboarding >>"$out/side.log" 2>&1 || { echo "WTC FAIL rig: launch ($profile)"; return 3; }
  sock="$("$side" socket "$name")"
  for _ in $(seq 1 90); do [[ -S "$sock" ]] && break; sleep 1; done
  [[ -S "$sock" ]] || { echo "WTC FAIL rig: no control socket ($profile)"; return 3; }
  "$side" agents-ready "$name" --timeout 120 >"$out/$profile/agents-ready.log" 2>&1 \
    || echo "WTC WARN agents-ready ($profile): $(tail -c 300 "$out/$profile/agents-ready.log")"
  t1="$(python3 -c 'import time; print(time.time())')"
  echo "WTC profile=$profile launch_to_ready_s=$(python3 -c "print(round($t1-$t0,1))")"
  sleep 3  # the first window settles
  python3 -I "$root/scripts/lifecycle/wtc-walk.py" --profile "$profile" --side "$side" --name "$name" \
    --socket "$sock" --expect "$out/layout-before-quit.json" --out "$out/$profile" 2>&1 | tee "$out/$profile/run.log"
  status=${PIPESTATUS[0]}
  "$side" stop "$name" >&2 || true
  return "$status"
}

walk fresh; s1=$?
sleep 2
walk existing; s2=$?
kill -INT "$video_pid" 2>/dev/null; wait "$video_pid" 2>/dev/null; video_pid=""
"$side" logs "$name" 2>/dev/null | while read -r f; do cp "$f" "$out/" 2>/dev/null; done
echo "WTC exit fresh=$s1 existing=$s2"
[[ $s1 -eq 0 && $s2 -eq 0 ]] && exit 0
[[ $s1 -eq 3 || $s2 -eq 3 ]] && exit 3
exit 1
