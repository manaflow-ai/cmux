#!/usr/bin/env bash
# Lifecycle audit part 2 (docs/lifecycle/accounts-sign-in.md): walk the cmux account flow in a published cmux NEXT
# NIGHTLY on a fleet Mac, twice: a fresh profile (first launch of a new side copy) and an existing profile (the same
# copy relaunched with the state the first walk left). Every step gets a window shot, a desktop shot and the AX outline
# it saw; the fresh walk is recorded through CuaDriver (launch_reveal_record.py).
#   cmux-ci run --class light --display --script scripts/lifecycle/accounts-walk.sh --ref <sha> \
#     [--arg=build=VERSION | --arg=dmg=URL] --artifact .build/accounts-walk/report.tgz --timeout 1800
# Leo, 2026-11-30: "there's prob a lot more lifecycle flows we need to audit and just have down pat for everybody".
# The copy is a side instance (scripts/cmux-next/side-instance.sh): its own bundle id, data and config; the Mac's own
# apps are untouched. No account is used: the walk stops at the hosted sign-in page (step 3), which it shoots and
# reads but never fills in. Prints AW lines; report.tgz holds result.json, the shots, outlines, video and logs.
set -uo pipefail
cd "$(dirname "$0")/../.." || exit 3
root="$PWD"
out="$root/.build/accounts-walk"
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
[[ "$dmg" == https://* ]] || { echo "AW FAIL rig: no nightly DMG in the feed"; exit 3; }
echo "AW host $(hostname -s) macOS $(sw_vers -productVersion) dmg $dmg"
rec_ready="$(python3 scripts/measure/launch_reveal_record.py preflight 2>&1)" || echo "AW WARN recorder: $rec_ready"

work="$(mktemp -d "${TMPDIR:-/tmp}/accounts-walk.XXXXXX")"
mkdir -p "$work/side"; CMUX_SIDE_ROOT="$(cd "$work/side" && pwd -P)"; export CMUX_SIDE_ROOT
side="$root/scripts/cmux-next/side-instance.sh"
name="acctwalk"
rec_pid=""
cleanup() {
  [[ -n "$rec_pid" ]] && kill -TERM "$rec_pid" 2>/dev/null && wait "$rec_pid" 2>/dev/null
  "$side" stop "$name" --force >/dev/null 2>&1 || true
  "$side" remove "$name" --force >/dev/null 2>&1 || true
  [[ -n "${mnt:-}" ]] && hdiutil detach "$mnt" >/dev/null 2>&1
  rm -rf "$work"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

curl -fsSL --proto '=https' --retry 3 --retry-all-errors -o "$work/nightly.dmg" "$dmg" || { echo "AW FAIL rig: download failed"; exit 3; }
mnt="$work/mnt"; mkdir -p "$mnt" "$work/app"
hdiutil attach -nobrowse -readonly -mountpoint "$mnt" "$work/nightly.dmg" >/dev/null || exit 3
ditto "$(find "$mnt" -maxdepth 1 -name '*.app' | head -1)" "$work/app/cmux NIGHTLY.app"
hdiutil detach "$mnt" >/dev/null; mnt=""
/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$work/app/cmux NIGHTLY.app/Contents/Info.plist" \
  | sed 's/^/AW nightly build /'
"$side" make "$name" --from "$work/app/cmux NIGHTLY.app" --label "cmux accounts walk" --neutral-shell >&2 || exit 3
app="$("$side" path "$name")"
eval "$("$side" cli-env "$name")"

start_rec() {  # $1: folder, $2: seconds
  python3 scripts/measure/launch_reveal_record.py record "$1" "$2" >"$1.rec.log" 2>&1 &
  rec_pid=$!
  for _ in $(seq 1 700); do
    grep -q '^READY' "$1.rec.log" 2>/dev/null && return 0
    kill -0 "$rec_pid" 2>/dev/null || break
    sleep 0.1
  done
  echo "AW WARN recorder did not start: $(head -c 300 "$1.rec.log")"; rec_pid=""
}
stop_rec() {  # $1: folder
  [[ -n "$rec_pid" ]] || return 0
  kill -TERM "$rec_pid" 2>/dev/null; wait "$rec_pid" 2>/dev/null; rec_pid=""
  local video; video="$(sed -n 's/^VIDEO //p' "$1.rec.log" | tail -1)"
  if [[ -n "$video" && -s "$video" ]]; then
    [[ "$video" == "$1"/* ]] || cp "$video" "$1/" 2>/dev/null
    echo "AW video $1/$(basename "$video") $(($(stat -f %z "$video") / 1024)) KiB"
  else
    echo "AW video none: $(tail -c 300 "$1.rec.log")"
  fi
}

walk() {  # $1: profile (fresh|existing)
  local profile="$1" t0 status
  mkdir -p "$out/$profile"
  [[ "$profile" == fresh ]] && start_rec "$out/$profile/video" 900
  t0="$(python3 -c 'import time; print(time.time())')"
  # CEF pages (Settings, New Tab) build no AX tree without CMUX_NEXT_ACCESSIBILITY=1. No --skip-onboarding: the
  # first launch a person sees is part of step 1.
  CMUX_NEXT_ACCESSIBILITY=1 "$side" launch "$name" --front >&2 || { echo "AW FAIL rig: launch ($profile)"; return 3; }
  python3 scripts/lifecycle/accounts-walk.py --profile "$profile" --app "$app" \
    --pid-file "$CMUX_SIDE_ROOT/$name/pid" --control-socket "$("$side" socket "$name")" \
    --launched-at "$t0" --out "$out/$profile" 2>&1 | tee "$out/$profile/run.log"
  status=${PIPESTATUS[0]}
  [[ "$profile" == fresh ]] && stop_rec "$out/$profile/video"
  "$side" stop "$name" --force >&2 || true
  return "$status"
}

walk fresh; s1=$?
sleep 2
walk existing; s2=$?
cp "$CMUX_SIDE_ROOT/$name"/*.log "$out/" 2>/dev/null || true
tar -czf "$out/report.tgz" -C "$out" --exclude report.tgz . 2>/dev/null || true
echo "AW exit fresh=$s1 existing=$s2"
[[ $s1 -eq 0 && $s2 -eq 0 ]] && exit 0
[[ $s1 -eq 3 || $s2 -eq 3 ]] && exit 3
exit 1
