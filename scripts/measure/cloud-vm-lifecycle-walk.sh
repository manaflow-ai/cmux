#!/usr/bin/env bash
# Lifecycle p4 walk: a Cloud machine created, opened, paused, resumed, deleted, and resumed after delete (the failure),
# driven in a cmux NEXT NIGHTLY side instance on a fleet Mac while CuaDriver records the display. Two passes: "fresh"
# (the copy's first launch, empty config and data) and "existing" (the same copy relaunched, its profile now holding
# the first pass's history). Built on cloud-mvp-nightly-readback.sh (side instance, step keychain, agent sign-in).
#   cmux-ci run --class light --os macos --display --sign-in agent \
#     --script scripts/measure/cloud-vm-lifecycle-walk.sh --ref <sha> \
#     --artifact .build/cloud-vm-lifecycle-walk/report.tgz --timeout 3000
# Leo, 2026-11-30 02:12Z: "there's prob a lot more lifecycle flows we need to audit and just have down pat for everybody"
# Prints CVW lines with seconds per step, then CLOUD_VM_WALK {json}; report.tgz holds result.json, shots, outlines,
# the video and the copy's log. Exit 0 all steps as expected, 1 a product failure, 3 the rig could not run it.
# Every machine it makes is deleted at the end, whatever happened.
set -uo pipefail
# shellcheck source=scripts/measure/nightly-dmg-cache.sh
source "$(cd "$(dirname "$0")" && pwd)/nightly-dmg-cache.sh"
cd "$(dirname "$0")/../.." || exit 3
root="$PWD"
out="$root/.build/cloud-vm-lifecycle-walk"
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
[[ "$dmg" == https://* ]] || { echo "no nightly DMG in the feed" >&2; exit 3; }
echo "CVW host macOS $(sw_vers -productVersion) dmg $dmg"
# No session (a submitter without the agent account): the run still goes, signed out, and reads the app up to the
# Cloud gate; its chats then stop at "Sign In to Use Cloud", which is the rig's (exit 3), not the product's.
[[ -n "${CMUX_CI_SIGNIN_FILE:-}" ]] || echo "CVW SKIP sign-in: no CMUX_CI_SIGNIN_FILE (send the step with --sign-in agent); running signed out"
rec_ready="$(python3 scripts/measure/launch_reveal_record.py preflight 2>&1)" \
  || { echo "CVW FAIL rig: cannot record: $rec_ready"; exit 3; }
echo "CVW recorder: $rec_ready"

work="$(mktemp -d "${TMPDIR:-/tmp}/cloud-vm-walk.XXXXXX")"
mkdir -p "$work/side" "$work/chat"; CMUX_SIDE_ROOT="$(cd "$work/side" && pwd -P)"; export CMUX_SIDE_ROOT
side="$root/scripts/cmux-next/side-instance.sh"
name="cloudvmwalk"
rec_pid=""
cleanup() {
  [[ -f "$out/made-machines" ]] && python3 "$root/scripts/measure/cloud-vm-lifecycle-walk.py" sweep --out "$out" --control-socket "$("$side" socket "$name" 2>/dev/null)" 2>&1 | tail -5
  [[ -n "$rec_pid" ]] && kill -TERM "$rec_pid" 2>/dev/null && wait "$rec_pid" 2>/dev/null
  "$side" stop "$name" >/dev/null 2>&1 || true
  # The copy's own keychain (prepare made it) goes before the copy's folder, the step HOME's list and default back.
  [[ -n "${app:-}" ]] && { python3 "$root/scripts/measure/cloud-mvp-nightly-readback.py" keychain-end --app "$app" \
    --config "${config:-$work}" --out "$out" || echo "CVW keychain: the copy's keychain was not put back" >&2; }
  "$side" remove "$name" >/dev/null 2>&1 || true
  [[ -n "${mnt:-}" ]] && measure_detach_dmg "$mnt"
  rm -rf "$work"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

measure_download_nightly_dmg "$dmg" "$work/nightly.dmg" "cmux-measure/1" "CVLW" || { echo "CVW FAIL rig: download failed"; exit 3; }
mnt="$work/mnt"; mkdir -p "$mnt" "$work/app"
hdiutil attach -nobrowse -readonly -mountpoint "$mnt" "$work/nightly.dmg" >/dev/null || exit 3
ditto "$(find "$mnt" -maxdepth 1 -name '*.app' | head -1)" "$work/app/cmux NIGHTLY.app"
measure_detach_dmg "$mnt"; mnt=""
"$side" make "$name" --from "$work/app/cmux NIGHTLY.app" --label "cmux cloud vm walk" --neutral-shell >&2 || exit 3
app="$("$side" path "$name")"
config="$CMUX_SIDE_ROOT/$name/config"

# The copy's install key (MacInstallStore.enclave: a NIGHTLY copy is no debug build) goes into the login keychain of
# the HOME the app runs with, the step's own (work/steps/ID/home on a fleet worker). Run 46226940184 on cmux11s found
# that keychain locked in the app's session: the mint answered keychain(-25308) and the machine list never loaded, so
# AutoCloud stayed off. The step gets a keychain of its own in that HOME, empty password, no auto-lock, unlocked here
# in the step's console session (the one `open` starts the copy in), as fresh_home_launch_smoke.login_keychain does.
# Every `security` call is scoped to the step's HOME and CFFIXED_USER_HOME, so the worker account's own keychain, its
# default and its search list are untouched; the step HOME and this keychain go with the step.
step_keychain() {
  local home="${HOME:?}" kc scoped
  scoped=(env -i HOME="$home" CFFIXED_USER_HOME="${CFFIXED_USER_HOME:-$home}" USER="${USER:-}" PATH=/usr/bin:/bin:/usr/sbin:/sbin)
  if "${scoped[@]}" security show-keychain-info >/dev/null 2>&1; then
    echo "CVW keychain: the step HOME's default keychain is unlocked"; return 0
  fi
  # Only a step's own HOME: on the account's real home this would replace a person's default keychain.
  if [[ "$(cd "$home" && pwd -P)" == "$(cd "$(python3 -c 'import os, pwd; print(pwd.getpwuid(os.getuid()).pw_dir)')" 2>/dev/null && pwd -P)" ]]; then
    echo "CVW keychain: HOME is the account's own and its keychain is locked; not replacing it" >&2; return 1
  fi
  kc="$home/Library/Keychains/cmux-readback.keychain-db"
  mkdir -p "$home/Library/Keychains"
  [[ -e "$kc" ]] || "${scoped[@]}" security create-keychain -p "" "$kc" || return 1
  "${scoped[@]}" security unlock-keychain -p "" "$kc" || return 1
  "${scoped[@]}" security set-keychain-settings "$kc" || return 1
  "${scoped[@]}" security list-keychains -d user -s "$kc" || return 1
  "${scoped[@]}" security default-keychain -d user -s "$kc" || return 1
  "${scoped[@]}" security show-keychain-info "$kc" >/dev/null 2>&1 || return 1
  echo "CVW keychain: the step's own, unlocked in this session ($kc)"
}
step_keychain || { echo "CVW FAIL rig: could not make the step's own unlocked keychain in $HOME"; exit 3; }

# Settings and sign-in before the first launch, in the copy's own config and token store only.
python3 scripts/measure/cloud-mvp-nightly-readback.py prepare --app "$app" --config "$config" --out "$out" || exit 3

python3 scripts/measure/launch_reveal_record.py record "$out/video" 2700 >"$out/rec.log" 2>&1 &
rec_pid=$!
for _ in $(seq 1 700); do
  grep -q '^READY' "$out/rec.log" 2>/dev/null && break
  kill -0 "$rec_pid" 2>/dev/null || break
  sleep 0.1
done
grep -q '^READY' "$out/rec.log" || { echo "CVW FAIL rig: recorder did not start: $(head -c 300 "$out/rec.log")"; exit 3; }
# The New Tab page, its composer and its Runs On control are a CEF page, which builds no accessibility tree unless
# the app is launched with CMUX_NEXT_ACCESSIBILITY=1 (run 46142896615 read 0 nodes and called the control missing).
eval "$("$side" cli-env "$name")"  # the copy's CLI at the copy, not the runner's acpmux
status=0
for pass in fresh existing; do
  CMUX_NEXT_ACCESSIBILITY=1 "$side" launch "$name" --front -- --skip-onboarding >&2 || exit 3
  python3 scripts/measure/cloud-vm-lifecycle-walk.py run --pass "$pass" --pid-file "$CMUX_SIDE_ROOT/$name/pid" \
    --control-socket "$("$side" socket "$name")" --out "$out" --dmg "$dmg" --app "$app" 2>&1 | tee -a "$out/run.log"
  s=${PIPESTATUS[0]}; (( s > status )) && status=$s
  "$side" stop "$name" >&2 || true
  sleep 3
done
kill -TERM "$rec_pid" 2>/dev/null; wait "$rec_pid" 2>/dev/null; rec_pid=""
video="$(sed -n 's/^VIDEO //p' "$out/rec.log" | tail -1)"
if [[ -n "$video" && -s "$video" ]]; then
  [[ "$video" == "$out"/* ]] || cp "$video" "$out/video/" 2>/dev/null
  echo "CVW video $(basename "$video") $(($(stat -f %z "$video") / 1024)) KiB"
else
  echo "CVW video none: $(tail -c 300 "$out/rec.log")"
fi
"$side" stop "$name" >&2 || true
tar -czf "$out/report.tgz" -C "$out" --exclude report.tgz . 2>/dev/null || true
echo "CVW exit=$status"
exit "$status"
