#!/usr/bin/env bash
# The Auto/Cloud MVP read back in the app on a published cmux NEXT NIGHTLY, on a fleet Mac with a console session.
# The NIGHTLY DMG is copied into a side instance (its own bundle id, data, daemon and config folder; the Mac's own
# apps are untouched), signed in with the step's own agent session (cmux-ci run --sign-in agent: its refresh token
# goes into the copy's own token store file, never argv, environment or logs), with the Settings > Machines
# enrollment and placement gates on, plus experiments.cloudToggle for the full journey, in the copy's own settings
# only, and launched in front while CuaDriver records the display
# (launch_reveal_record.py: fleet steps hold no `screencapture -v` grant). scripts/measure/cloud-mvp-nightly-readback.py
# then drives the copy the way a person does (through the accessibility tree CuaDriver reports): a Claude chat on a
# small folder with Auto, one with Cloud, submit-to-first-reply timed, the place control's labels read as they go,
# and a running chat moved with Only in Cloud (its Moved to Cloud line and Undo).
#   cmux-ci run --class light --display --target-worker HOST --pin-strict --sign-in agent \
#     --script scripts/measure/cloud-mvp-nightly-readback.sh --ref <sha> \
#     [--arg=build=VERSION | --arg=dmg=URL] \
#     --artifact .build/cloud-mvp-nightly-readback/report.tgz --timeout 2400
#   build=VERSION  a NIGHTLY's build number (CFBundleVersion, e.g. 4592220755201): its DMG on files-next.cmux.com
#   dmg=URL        any NIGHTLY DMG (default: the newest in the NEXT feed)
#   proof=first-send-reconnect  drive one Cloud first send after the isolated agent socket drops.
#                  Requires build=VERSION, source=SHA, and the display step's delivered sign-in.
#                  Archives only the receipt.
#   proof=cloud-start-timing  measure New Tab, Cloud selection, folder setup and first reply with the Cloud v2 picker.
#                  Requires the display step's delivered sign-in. Archives only the receipt.
#   proof=managed-first-send  use Settings' Start New Chats In=Cloud default and send without opening a picker.
#                  Requires the display step's delivered sign-in. Archives only the receipt.
# Leo, 2026-11-26 (ask-bcaf32b275): "austin was also really wanting to have a demo of the auto/hybrid cloud thing.
# and have it in the nightly. can we put our mvp in?"
# Prints CMR PASS/FAIL lines with numbers, then the receipt (CLOUD_MVP_READBACK {json}); report.tgz holds result.json,
# the shots, the video and the copy's log. Exit 0 when every product step passed, 1 on a product failure, 3 when the
# rig could not run it (no recorder, no session, no download). The copy and its sign-in are removed at the end.
set -uo pipefail
if [[ -f "$(dirname "${BASH_SOURCE[0]}")/nightly-dmg-cache.sh" ]]; then
  # shellcheck source=scripts/measure/nightly-dmg-cache.sh
  . "$(dirname "${BASH_SOURCE[0]}")/nightly-dmg-cache.sh"
fi
cd "$(dirname "$0")/../.." || exit 3
root="$PWD"
out="$root/.build/cloud-mvp-nightly-readback"
dmg="" build="" source_sha="" proof=mvp
for arg in "$@"; do
  case "$arg" in
    dmg=https://*) dmg="${arg#dmg=}" ;;
    build=*) build="${arg#build=}" ;;
    source=*) source_sha="${arg#source=}" ;;
    proof=first-send-reconnect|proof=cloud-start-timing|proof=managed-first-send) proof="${arg#proof=}" ;;
    *) echo "unknown argument: $arg" >&2; exit 2 ;;
  esac
done
if [[ "$proof" == first-send-reconnect ]]; then
  if [[ ! "$build" =~ ^[0-9]{6,20}$ || ! "$source_sha" =~ ^[0-9a-f]{40}$ || -n "$dmg" ]]; then
    echo "CMR FAIL rig: first-send-reconnect needs build=VERSION and source=SHA from the NIGHTLY publication" >&2
    exit 2
  fi
elif [[ -n "$source_sha" ]]; then
  echo "source=SHA requires proof=first-send-reconnect" >&2
  exit 2
fi
if [[ "$proof" != mvp && ( -z "${CMUX_CI_STEP_KEY:-}" || ! -r "${CMUX_CI_SIGNIN_FILE:-}" ) ]]; then
  echo "CMR FAIL rig: $proof needs a display step with a delivered agent session" >&2
  exit 3
fi
rm -rf "$out" && mkdir -p "$out" || exit 3
if [[ -n "$build" ]]; then
  [[ "$build" =~ ^[0-9]+$ ]] || { echo "build=VERSION takes a NIGHTLY build number" >&2; exit 2; }
  dmg="https://files-next.cmux.com/nightly-next/cmux-nightly-next-macos-arm64-$build.dmg"
fi
if [[ -z "$dmg" ]]; then
  dmg="$(curl -fsSL --retry 3 --retry-all-errors https://files-next.cmux.com/nightly-next/appcast-arm64.xml \
    | grep -oE 'url="https://[^"]+-macos-arm64-[0-9]+\.dmg"' | head -1 | cut -d'"' -f2)"
fi
[[ "$dmg" == https://* ]] || { echo "no nightly DMG in the feed" >&2; exit 3; }
echo "CMR host macOS $(sw_vers -productVersion) dmg $dmg"
# No session (a submitter without the agent account): the run still goes, signed out, and reads the app up to the
# Cloud gate; its chats then stop at "Sign In to Use Cloud", which is the rig's (exit 3), not the product's.
[[ -n "${CMUX_CI_SIGNIN_FILE:-}" ]] || echo "CMR SKIP sign-in: no CMUX_CI_SIGNIN_FILE (send the step with --sign-in agent); running signed out"
if [[ "$proof" == mvp ]]; then
  rec_ready="$(python3 scripts/measure/launch_reveal_record.py preflight 2>&1)" \
    || { echo "CMR FAIL rig: cannot record: $rec_ready"; exit 3; }
  echo "CMR recorder: $rec_ready"
fi

work="$(mktemp -d "${TMPDIR:-/tmp}/cloud-mvp-readback.XXXXXX")" || exit 3
mkdir -p "$work/side" "$work/chat" || exit 3
CMUX_SIDE_ROOT="$(cd "$work/side" && pwd -P)" || exit 3
export CMUX_SIDE_ROOT
# LaunchServices and the fleet shell can use different homes. Give the copy and its CLI the same state root.
CMUX_NEXT_STATE_ROOT="$CMUX_SIDE_ROOT/state"
mkdir -m 700 "$CMUX_NEXT_STATE_ROOT" || exit 3
export CMUX_NEXT_STATE_ROOT
side="$root/scripts/cmux-next/side-instance.sh"
# cmux#79237 (2026-12-10) closed Cloud behind the cloud-environments-release gate in every NIGHTLY until the flag
# server opens it, so the copy's New Tab picker had no Cloud row ("the composer never showed Cloud", run 48799655116).
# This read-back proves Cloud itself, so its copy opens that one gate (CMUX_FEATURE_FLAGS overrides in every build).
# The composer also has a bundle-level visibility flag. side-instance's --bundle-env sets it before the copy is
# sealed because the bundle's LSEnvironment wins over values passed to `open --env`.
gate_env=(--env CMUX_FEATURE_FLAGS=cloud-environments-release=true --env CLOUD_ENVIRONMENTS_ENABLED=true)
name="cloudmvp"
rec_pid=""
# The copy's daemons can outlive `side stop` by a moment and keep writing under its state root
# (state/Library/Application Support/cmux-next/builds), so a single rm -rf answered "Directory not empty" and every
# signed run ended "isolated copy cleanup failed" (runs 49036782935, 49061035355, 49076594830). Stop what still runs
# from this run's own folder (its path is in their command lines), then retry the removal for a few seconds.
remove_work() {
  local dir="$1" try
  [[ -n "$dir" && -e "$dir" ]] || return 0
  for try in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
    pkill -TERM -f -- "$dir/" 2>/dev/null
    rm -rf "$dir" 2>/dev/null && [[ ! -e "$dir" ]] && return 0
    sleep 0.5
  done
  pkill -KILL -f -- "$dir/" 2>/dev/null
  sleep 0.5
  rm -rf "$dir"
}
cleanup() {
  local cleanup_status=0
  if [[ -n "$rec_pid" ]]; then
    kill -TERM "$rec_pid" 2>/dev/null
    wait "$rec_pid" 2>/dev/null
  fi
  if [[ -n "${app:-}" ]]; then
    "$side" stop "$name" --force >/dev/null 2>&1 || cleanup_status=1
    # Restore the step's keychain state before removing the copy that owns it.
    python3 "$root/scripts/measure/cloud-mvp-nightly-readback.py" keychain-end --app "$app" \
      --config "${config:-$work}" --out "$out" || cleanup_status=1
    "$side" remove "$name" --force >/dev/null 2>&1 || cleanup_status=1
  fi
  if [[ -n "${mnt:-}" ]]; then
    hdiutil detach "$mnt" >/dev/null 2>&1 || cleanup_status=1
  fi
  remove_work "$work" || cleanup_status=1
  return "$cleanup_status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

if declare -F measure_download_nightly_dmg >/dev/null 2>&1; then
  measure_download_nightly_dmg "$dmg" "$work/nightly.dmg" cmux-cloud-mvp-nightly/1 "CMR" || { echo "CMR FAIL rig: download failed"; exit 3; }
else
  curl -fsSL --proto '=https' --retry 3 --retry-all-errors -o "$work/nightly.dmg" "$dmg" || { echo "CMR FAIL rig: download failed"; exit 3; }
fi
mnt="$work/mnt"; mkdir -p "$mnt" "$work/app"
hdiutil attach -nobrowse -readonly -mountpoint "$mnt" "$work/nightly.dmg" >/dev/null || exit 3
ditto "$(find "$mnt" -maxdepth 1 -name '*.app' | head -1)" "$work/app/cmux NIGHTLY.app"
hdiutil detach "$mnt" >/dev/null; mnt=""
"$side" make "$name" --from "$work/app/cmux NIGHTLY.app" --label "cmux cloud mvp" --neutral-shell \
  --bundle-env CLOUD_ENVIRONMENTS_ENABLED=true \
  --bundle-env CMUX_FEATURE_FLAGS=cloud-environments-release=true \
  --bundle-env "CMUX_NEXT_STATE_ROOT=$CMUX_NEXT_STATE_ROOT" >&2 || exit 3
app="$("$side" path "$name")"
config="$CMUX_SIDE_ROOT/$name/config"

# The small folder the chats work in: two files, a git repo, nothing of the Mac's own.
folder="$work/chat/cloud-mvp-demo"
mkdir -p "$folder"
printf '# cloud mvp demo\n\nA small folder for the Auto/Cloud read-back.\n' >"$folder/README.md"
printf 'def add(a, b):\n    return a + b\n' >"$folder/calc.py"
git -C "$folder" init -q && git -C "$folder" add -A \
  && git -C "$folder" -c user.name=readback -c user.email=readback@example.invalid commit -qm init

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
    echo "CMR keychain: the step HOME's default keychain is unlocked"; return 0
  fi
  # Only a step's own HOME: on the account's real home this would replace a person's default keychain.
  if [[ "$(cd "$home" && pwd -P)" == "$(cd "$(python3 -c 'import os, pwd; print(pwd.getpwuid(os.getuid()).pw_dir)')" 2>/dev/null && pwd -P)" ]]; then
    echo "CMR keychain: HOME is the account's own and its keychain is locked; not replacing it" >&2; return 1
  fi
  kc="$home/Library/Keychains/cmux-readback.keychain-db"
  mkdir -p "$home/Library/Keychains"
  [[ -e "$kc" ]] || "${scoped[@]}" security create-keychain -p "" "$kc" || return 1
  "${scoped[@]}" security unlock-keychain -p "" "$kc" || return 1
  "${scoped[@]}" security set-keychain-settings "$kc" || return 1
  "${scoped[@]}" security list-keychains -d user -s "$kc" || return 1
  "${scoped[@]}" security default-keychain -d user -s "$kc" || return 1
  "${scoped[@]}" security show-keychain-info "$kc" >/dev/null 2>&1 || return 1
  echo "CMR keychain: the step's own, unlocked in this session ($kc)"
}
step_keychain || { echo "CMR FAIL rig: could not make the step's own unlocked keychain in $HOME"; exit 3; }

# Settings and sign-in before the first launch, in the copy's own config and token store only.
python3 scripts/measure/cloud-mvp-nightly-readback.py prepare --app "$app" --config "$config" --out "$out" \
  --build "$build" --source "$source_sha" --proof "$proof" || exit 3

if [[ "$proof" != mvp ]]; then
  # source the copy's environment only after prepare consumed the delivered session file
  eval "$("$side" cli-env "$name")"
  CMUX_NEXT_ACCESSIBILITY=1 "$side" launch "$name" --front "${gate_env[@]}" -- --skip-onboarding >&2 || exit 3
  driver=scripts/measure/cloud-mvp-nightly-readback.py
  python3 "$driver" run --app "$app" --pid-file "$CMUX_SIDE_ROOT/$name/pid" \
    --control-socket "$("$side" socket "$name")" --config "$config" --folder "$folder" --dmg "$dmg" \
    --build "$build" --source "$source_sha" --proof "$proof" --out "$out"
  status=$?
  removed=false
  if cleanup; then
    removed=true
  else
    echo 'CMR FAIL rig: isolated copy cleanup failed' >&2
    status=3
  fi
  trap - EXIT
  rm -f -- "$out/token-store-path" "$out/stack-project"
  python3 -I - "$out/result.json" "$removed" "$status" <<'PY' || exit 3
import json
import sys
from pathlib import Path

path = Path(sys.argv[1])
result = json.loads(path.read_text())
result["local_copy_removed"] = sys.argv[2] == "true"
result["status"] = int(sys.argv[3])
path.write_text(json.dumps(result, indent=2) + "\n")
print("CLOUD_FIRST_SEND_READBACK " + json.dumps(result))
PY
  report=(result.json)
  for kept in "$out"/outline-*.txt; do [[ -e "$kept" ]] && report+=("${kept##*/}"); done
  tar -czf "$out/report.tgz" -C "$out" "${report[@]}" || exit 3
  exit "$status"
fi

python3 scripts/measure/launch_reveal_record.py record "$out/video" 1500 >"$out/rec.log" 2>&1 &
rec_pid=$!
for _ in $(seq 1 700); do
  grep -q '^READY' "$out/rec.log" 2>/dev/null && break
  kill -0 "$rec_pid" 2>/dev/null || break
  sleep 0.1
done
grep -q '^READY' "$out/rec.log" || { echo "CMR FAIL rig: recorder did not start: $(head -c 300 "$out/rec.log")"; exit 3; }
# The New Tab page, its composer and its Runs On control are a CEF page, which builds no accessibility tree unless
# the app is launched with CMUX_NEXT_ACCESSIBILITY=1 (run 46142896615 read 0 nodes and called the control missing).
eval "$("$side" cli-env "$name")"  # the copy's CLI at the copy, not the runner's acpmux
CMUX_NEXT_ACCESSIBILITY=1 "$side" launch "$name" --front "${gate_env[@]}" -- --skip-onboarding >&2 || exit 3
# Fail fast when the copy's bundled CLI can't reach the copy's daemon (exit 2: the step's environment, the rig's).
# A sentinel-only model catalog is also a rig precondition failure: without a usable model, the readback cannot
# exercise a normal chat and any later UI failure would be misleading. Other app-health failures still go through
# the readback so the product-specific gate can name them.
ready=0; (eval "$("$side" cli-env "$name")" && "$side" agents-ready "$name" --timeout 120) 2>&1 \
  | tee "$out/agents-ready.log" >&2 || ready=${PIPESTATUS[0]}
if [[ "$ready" == 2 || ( "$ready" != 0 && $(grep -c 'models\.empty' "$out/agents-ready.log" 2>/dev/null || true) -gt 0 ) ]]; then
  if [[ -f "$CMUX_SIDE_ROOT/$name/app-health.json" ]]; then
    cp "$CMUX_SIDE_ROOT/$name/app-health.json" "$out/app-health.json"
  fi
  if [[ "$ready" == 2 ]]; then
    reason="the copy's CLI dials a daemon the copy did not start"
  else
    reason="the copy has no usable agent model"
  fi
  echo "CMR FAIL rig: $reason: $(tail -n 1 "$out/agents-ready.log")" | tee "$out/run.log"
  status=3
else
  python3 scripts/measure/cloud-mvp-nightly-readback.py run --app "$app" --pid-file "$CMUX_SIDE_ROOT/$name/pid" \
    --control-socket "$("$side" socket "$name")" --config "$config" --folder "$folder" --dmg "$dmg" \
    --out "$out" 2>&1 | tee "$out/run.log"
  status=${PIPESTATUS[0]}
fi
kill -TERM "$rec_pid" 2>/dev/null; wait "$rec_pid" 2>/dev/null; rec_pid=""
video="$(sed -n 's/^VIDEO //p' "$out/rec.log" | tail -1)"
if [[ -n "$video" && -s "$video" ]]; then
  [[ "$video" == "$out"/* ]] || cp "$video" "$out/video/" 2>/dev/null
  echo "CMR video $(basename "$video") $(($(stat -f %z "$video") / 1024)) KiB"
else
  echo "CMR video none: $(tail -c 300 "$out/rec.log")"
fi
# The copy's own output: why its daemon, its Cloud provider or a chat did not come up (side-instance.sh logs).
if [[ "$status" != 0 ]]; then
  while IFS= read -r log; do [[ -f "$log" ]] && tail -n 400 "$log" >"$out/$(basename "$log")"; done < <("$side" logs "$name")
fi
"$side" stop "$name" --force >&2 || true
tar -czf "$out/report.tgz" -C "$out" --exclude report.tgz . 2>/dev/null || true
echo "CMR exit=$status"
exit "$status"
