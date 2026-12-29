#!/usr/bin/env bash
# Harness lifecycle walk (lifecycle-flows audit, part 1) on a fleet Mac: the newest NEXT Nightly as a fresh side
# instance, and its own acpmux CLI walking each harness through install, detect, sign in, switch account, a damaged
# token, upgrade, sign out and uninstall, twice: on a fresh profile (the step's own empty HOME), then on the
# existing profile the first pass left. Each step is timed and pictured (CuaDriver's desktop shot, with the side
# app's Settings open), and the shots are joined into walk.mp4 (ffmpeg, else the frames stay as they are).
# Leo, 2026-11-30 02:12Z: "there's prob a lot more lifecycle flows we need to audit and just have down pat for
# everybody". Flow page: docs/lifecycle/harness-lifecycle.md.
#   cmux-ci run --class exclusive --label measure --label cua-driver-granted --display \
#     --script scripts/measure/harness-lifecycle-walk.sh --ref <sha> [--arg=harnesses=claude,antigravity,codex] \
#     [--arg=dmg=URL] --artifact .build/harness-lifecycle-walk/report.tgz --timeout 2400
# Prints `HLW profile=fresh|existing harness=ID step=STEP ok=0|1 ms=MS detail=...` per step, then `HLW exit=N`
# (0: every step answered as the flow page says; 1: a step did not; 3: the walk could not run).
# A real sign-in needs a person's account, which a fleet Mac has none of: sign in and switch write the token files the
# CLI writes (the shapes agent_login::signed_in_at reads) and read the state back through the CLI and the app.
set -uo pipefail
# shellcheck source=scripts/measure/nightly-dmg-cache.sh
source "$(cd "$(dirname "$0")" && pwd)/nightly-dmg-cache.sh"
cd "$(dirname "$0")/../.." || exit 3
root="$PWD"
out="$root/.build/harness-lifecycle-walk"
rm -rf "$out" && mkdir -p "$out/shots"
dmg="" harnesses="claude,antigravity,codex"
for arg in "$@"; do
  case "$arg" in
    dmg=https://*) dmg="${arg#dmg=}" ;;
    harnesses=*) harnesses="${arg#harnesses=}" ;;
    *) echo "unknown argument: $arg" >&2; exit 2 ;;
  esac
done
if [[ -z "$dmg" ]]; then
  dmg="$(curl -fsSL --retry 3 --retry-all-errors https://files-next.cmux.com/nightly-next/appcast-arm64.xml \
    | grep -oE 'url="https://[^"]+-macos-arm64-[0-9]+\.dmg"' | head -1 | cut -d'"' -f2)"
  [[ "$dmg" == https://* ]] || { echo "HLW no nightly DMG in the feed"; exit 3; }
fi
echo "HLW host $(hostname -s) macOS $(sw_vers -productVersion) HOME=$HOME dmg=$dmg"

work="$(mktemp -d "${TMPDIR:-/tmp}/harness-lifecycle-walk.XXXXXX")"
mkdir -p "$work/side"; CMUX_SIDE_ROOT="$(cd "$work/side" && pwd -P)"; export CMUX_SIDE_ROOT
side="$root/scripts/cmux-next/side-instance.sh"
name="hlwalk" mnt=""
cleanup() {
  "$side" stop "$name" >/dev/null 2>&1 || true
  "$side" remove "$name" >/dev/null 2>&1 || true
  [[ -n "$mnt" ]] && measure_detach_dmg "$mnt"
  rm -rf "$work"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

measure_download_nightly_dmg "$dmg" "$work/nightly.dmg" "cmux-measure/1" "HLW" || { echo "HLW download failed"; exit 3; }
mnt="$work/mnt"; mkdir -p "$mnt" "$work/app"
hdiutil attach -nobrowse -readonly -mountpoint "$mnt" "$work/nightly.dmg" >/dev/null || exit 3
app="$work/app/cmux NIGHTLY.app"
ditto "$(find "$mnt" -maxdepth 1 -name '*.app' | head -1)" "$app" || exit 3
measure_detach_dmg "$mnt" || exit 3
mnt=""
pb() { [[ -f "$1/Contents/Info.plist" ]] || return 0; /usr/libexec/PlistBuddy -c "Print :$2" "$1/Contents/Info.plist" 2>/dev/null || true; }
echo "HLW app version $(pb "$app" CFBundleShortVersionString) build $(pb "$app" CFBundleVersion) commit $(pb "$app" CMUXCommit)"

"$side" make "$name" --from "$app" --label "cmux hlw" >"$out/side.log" 2>&1 || { echo "HLW side make failed"; exit 3; }
copy="$("$side" path "$name")"; bid="$(pb "$copy" CFBundleIdentifier)"
eval "$("$side" cli-env "$name")"
acpmux="$(find "$copy/Contents" -type f \( -name 'cmux-tui-acpmux' -o -name 'acpmux' \) -perm -u+x | head -1)"
[[ -x "$acpmux" ]] || { echo "HLW no acpmux CLI in the app"; find "$copy/Contents" -maxdepth 3 -type f -perm -u+x | head -20; exit 3; }
echo "HLW acpmux $acpmux"
"$side" launch "$name" --front -- --skip-onboarding >>"$out/side.log" 2>&1 || { echo "HLW side launch failed"; exit 3; }
sleep 8

cua="$root/scripts/measure/first-run-setup-walk-cua.py"
frame=0
shot() { # shot LABEL: a numbered desktop picture (the video's frames) and a named copy for the step
  frame=$((frame + 1))
  local f; f="$(printf '%s/shots/%04d-%s.png' "$out" "$frame" "$1")"
  if [[ -x /Applications/CuaDriver.app/Contents/MacOS/cua-driver ]]; then
    "$cua" "$bid" shot "$f" >/dev/null 2>&1 || true
  else
    screencapture -x "$f" 2>/dev/null || true
  fi
}
open_settings() { # the side app's Settings, where the harness rows are
  "$cua" "$bid" press "Settings" "Settings…" >/dev/null 2>&1 || osascript -e "tell application id \"$bid\" to activate" \
    -e 'tell application "System Events" to keystroke "," using command down' >/dev/null 2>&1 || true
  sleep 2
}
now_ms() { python3 -c 'import time; print(int(time.time()*1000))'; }
fails=0
# step PROFILE HARNESS STEP EXPECT CMD...: runs CMD, times it, pictures the app, and judges EXPECT
# (ok: exit 0; fail: exit non-0; any: no judgement, a reading).
step() {
  local profile="$1" h="$2" st="$3" expect="$4"; shift 4
  local t0 t1 rc text ok=1
  t0="$(now_ms)"
  text="$("$@" 2>&1)"; rc=$?
  t1="$(now_ms)"
  printf '%s\n' "== $profile $h $st rc=$rc" "$text" >>"$out/steps.log"
  case "$expect" in ok) [[ $rc == 0 ]] || ok=0 ;; fail) [[ $rc != 0 ]] || ok=0 ;; esac
  [[ $ok == 1 ]] || fails=$((fails + 1))
  shot "$profile-$h-$st"
  local detail; detail="$(printf '%s' "$text" | tr '\n' ' ' | cut -c1-200)"
  echo "HLW profile=$profile harness=$h step=$st ok=$ok rc=$rc ms=$((t1 - t0)) detail=$detail"
}
store_of() { case "$1" in claude) echo "$HOME/.claude" ;; codex) echo "$HOME/.codex" ;; antigravity) echo "$HOME/.gemini" ;; esac; }
write_token() { # write_token HARNESS ACCOUNT: the sign-in file the CLI writes
  local s; s="$(store_of "$1")"; mkdir -p "$s"
  case "$1" in
    claude) printf '{"claudeAiOauth":{"accessToken":"at-%s","expiresAt":1}}' "$2" >"$s/.credentials.json" ;;
    codex) printf '{"tokens":{"id_token":"id-%s"}}' "$2" >"$s/auth.json" ;;
    antigravity) mkdir -p "$s/antigravity-cli"; printf '{"token":"%s"}' "$2" >"$s/antigravity-cli/antigravity-oauth-token" ;;
  esac
}
damage_token() {
  local s; s="$(store_of "$1")"
  case "$1" in
    claude) printf '{' >"$s/.credentials.json" ;;
    codex) printf '{' >"$s/auth.json" ;;
    antigravity) printf '{' >"$s/antigravity-cli/antigravity-oauth-token" ;;
  esac
}
bin_of() { case "$1" in antigravity) echo agy ;; *) echo "$1" ;; esac; }
uninstall() { # what a person does by hand: there is no `acpmux harness uninstall`
  local b; b="$(bin_of "$1")"
  rm -f "$HOME/.local/bin/$b"
  [[ "$1" == codex ]] && rm -rf "$HOME/.acpmux/managed-codex" "${ACPMUX_HOME:-$HOME/.acpmux}/managed-codex"
  ! command -v "$b" >/dev/null 2>&1 && [[ ! -e "$HOME/.local/bin/$b" ]]
}

walk() {
  local p="$1" h
  open_settings
  shot "$p-start"
  step "$p" all detect-before any "$acpmux" harness list --json
  for h in ${harnesses//,/ }; do
    step "$p" "$h" install ok "$acpmux" harness install "$h" --json
    step "$p" "$h" detect ok "$acpmux" harness list --json
    step "$p" "$h" version ok "$HOME/.local/bin/$(bin_of "$h")" --version
    step "$p" "$h" status-signed-out any "$acpmux" harness login "$h" --status
    write_token "$h" alice
    step "$p" "$h" sign-in ok "$acpmux" harness login "$h" --status
    step "$p" "$h" accounts any "$acpmux" account list
    write_token "$h" bob
    step "$p" "$h" switch-account ok "$acpmux" harness login "$h" --status
    damage_token "$h"
    step "$p" "$h" damaged-token fail "$acpmux" harness login "$h" --status
    write_token "$h" bob
    step "$p" "$h" upgrade any "$acpmux" harness install "$h" --json
    step "$p" "$h" doctor any "$acpmux" harness doctor "$h" --no-prompt --timeout 60
    step "$p" "$h" uninstall ok uninstall "$h"
    step "$p" "$h" detect-after-uninstall any "$acpmux" harness list --json
    open_settings
  done
}

walk fresh
# The existing profile: what the fresh pass left (profiles, tokens, a restarted app), walked again.
"$side" stop "$name" >>"$out/side.log" 2>&1; "$side" launch "$name" --front -- --skip-onboarding >>"$out/side.log" 2>&1; sleep 8
walk existing

if command -v ffmpeg >/dev/null 2>&1 && ls "$out"/shots/*.png >/dev/null 2>&1; then
  ffmpeg -y -v error -framerate 1 -pattern_type glob -i "$out/shots/*.png" -vf 'scale=trunc(iw/4)*2:trunc(ih/4)*2' \
    -pix_fmt yuv420p "$out/walk.mp4" && echo "HLW video walk.mp4 $(du -h "$out/walk.mp4" | cut -f1)"
else
  echo "HLW video none (no ffmpeg): shots/ holds the frames in order"
fi
tar -C "$out" -czf "$out/report.tgz" --exclude report.tgz . 2>/dev/null
echo "HLW exit=$((fails > 0 ? 1 : 0)) fails=$fails"
exit $((fails > 0 ? 1 : 0))
