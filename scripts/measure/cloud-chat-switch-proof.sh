#!/usr/bin/env bash
# ask-17e4ae3662 (Austin via Leo): a local chat with a non-default model and effort moved to Cloud in a published
# cmux NEXT NIGHTLY, recorded (CuaDriver, launch_reveal_record.py), every AX read during the move checked for a blank,
# the picker read before and after; then a Cloud start on a folder whose repo cannot clone, its named error read, and
# the CLI's fault drill (CMUX_CLOUD_FAULT) for a machine that did not start and an agent out of usage.
# Same rig as cloud-mvp-nightly-readback.sh (side instance, the step's agent sign-in, the step's own keychain).
# A pass or a fail, no number: class light on a display Mac, as .github/workflows/cloud-mvp-nightly-readback.yml runs it
# (proof=cloud-chat-switch-proof); its waits add up to about 2900 s worst case, so the step takes 3600 s.
#   cmux-ci run --class light --display --sign-in agent \
#     --script scripts/measure/cloud-chat-switch-proof.sh --ref <sha> [--arg=build=VERSION | --arg=dmg=URL] \
#     --artifact .build/cloud-chat-switch-proof/report.tgz --timeout 3600
set -uo pipefail
# shellcheck source=scripts/measure/nightly-dmg-cache.sh
source "$(cd "$(dirname "$0")" && pwd)/nightly-dmg-cache.sh"
cd "$(dirname "$0")/../.." || exit 3
root="$PWD"
out="$root/.build/cloud-chat-switch-proof"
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
echo "CMR host macOS $(sw_vers -productVersion) dmg $dmg"
# No session (a submitter without the agent account): the run still goes, signed out, and reads the app up to the
# Cloud gate; its chats then stop at "Sign In to Use Cloud", which is the rig's (exit 3), not the product's.
[[ -n "${CMUX_CI_SIGNIN_FILE:-}" ]] || echo "CMR SKIP sign-in: no CMUX_CI_SIGNIN_FILE (send the step with --sign-in agent); running signed out"
rec_ready="$(python3 scripts/measure/launch_reveal_record.py preflight 2>&1)" \
  || { echo "CMR FAIL rig: cannot record: $rec_ready"; exit 3; }
echo "CMR recorder: $rec_ready"

work="$(mktemp -d "${TMPDIR:-/tmp}/cloud-switch-proof.XXXXXX")"
mkdir -p "$work/side" "$work/chat"; CMUX_SIDE_ROOT="$(cd "$work/side" && pwd -P)"; export CMUX_SIDE_ROOT
side="$root/scripts/cmux-next/side-instance.sh"
name="cloudsw"
rec_pid=""
cleanup() {
  [[ -n "$rec_pid" ]] && kill -TERM "$rec_pid" 2>/dev/null && wait "$rec_pid" 2>/dev/null
  "$side" stop "$name" >/dev/null 2>&1 || true
  # The copy's own keychain (prepare made it) goes before the copy's folder, the step HOME's list and default back.
  [[ -n "${app:-}" ]] && { python3 "$root/scripts/measure/cloud-mvp-nightly-readback.py" keychain-end --app "$app" \
    --config "${config:-$work}" --out "$out" || echo "CMR keychain: the copy's keychain was not put back" >&2; }
  "$side" remove "$name" >/dev/null 2>&1 || true
  [[ -n "${mnt:-}" ]] && measure_detach_dmg "$mnt"
  rm -rf "$work"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

measure_download_nightly_dmg "$dmg" "$work/nightly.dmg" "cmux-measure/1" "CCSP" || { echo "CMR FAIL rig: download failed"; exit 3; }
mnt="$work/mnt"; mkdir -p "$mnt" "$work/app"
hdiutil attach -nobrowse -readonly -mountpoint "$mnt" "$work/nightly.dmg" >/dev/null || exit 3
ditto "$(find "$mnt" -maxdepth 1 -name '*.app' | head -1)" "$work/app/cmux NIGHTLY.app"
measure_detach_dmg "$mnt"; mnt=""
"$side" make "$name" --from "$work/app/cmux NIGHTLY.app" --label "cmux cloud switch" --neutral-shell >&2 || exit 3
app="$("$side" path "$name")"
config="$CMUX_SIDE_ROOT/$name/config"

# The small folder the chats work in: two files, a git repo, nothing of the Mac's own.
folder="$work/chat/cloud-mvp-demo"
mkdir -p "$folder"
printf '# cloud mvp demo\n\nA small folder for the Auto/Cloud read-back.\n' >"$folder/README.md"
printf 'def add(a, b):\n    return a + b\n' >"$folder/calc.py"
git -C "$folder" init -q && git -C "$folder" add -A \
  && git -C "$folder" -c user.name=readback -c user.email=readback@example.invalid commit -qm init
bad="$work/chat/clone-fails-demo"
mkdir -p "$bad" && printf 'clone fails\n' >"$bad/README.md"
git -C "$bad" init -q && git -C "$bad" add -A \
  && git -C "$bad" -c user.name=readback -c user.email=readback@example.invalid commit -qm init \
  && git -C "$bad" remote add origin https://github.com/manaflow-ai/c17e4-no-such-repo-for-clone-proof.git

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
python3 scripts/measure/cloud-mvp-nightly-readback.py prepare --app "$app" --config "$config" --out "$out" || exit 3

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
CMUX_NEXT_ACCESSIBILITY=1 "$side" launch "$name" --front -- --skip-onboarding >&2 || exit 3
python3 scripts/measure/cloud-chat-switch-proof.py run --app "$app" --pid-file "$CMUX_SIDE_ROOT/$name/pid" \
  --control-socket "$("$side" socket "$name")" --folder "$folder" --bad-folder "$bad" \
  --out "$out" 2>&1 | tee "$out/run.log"
status=${PIPESTATUS[0]}
kill -TERM "$rec_pid" 2>/dev/null; wait "$rec_pid" 2>/dev/null; rec_pid=""
video="$(sed -n 's/^VIDEO //p' "$out/rec.log" | tail -1)"
if [[ -n "$video" && -s "$video" ]]; then
  [[ "$video" == "$out"/* ]] || cp "$video" "$out/video/" 2>/dev/null
  echo "CMR video $(basename "$video") $(($(stat -f %z "$video") / 1024)) KiB"
else
  echo "CMR video none: $(tail -c 300 "$out/rec.log")"
fi
"$side" stop "$name" >&2 || true
tar -czf "$out/report.tgz" -C "$out" --exclude report.tgz . 2>/dev/null || true
echo "CMR exit=$status"
exit "$status"
