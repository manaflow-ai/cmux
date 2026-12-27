#!/usr/bin/env bash
# Two people in two background copies of one published NIGHTLY use the workspaces of one remote session over SSH links:
# new, renamed (also by both at once) and closed workspaces, a restart of the session's service, and the end of sharing
# and of a sign-in while a terminal is open. The steps are in remote-people-walk.py.
#   cmux-ci run --class light --os macos --display --script scripts/measure/remote-people-walk.sh --ref <sha> \
#     --arg=machine=https://HOST --artifact .build/remote-people-walk/report.tgz --timeout 1500 [--arg=dmg=URL]
# The test machine serves its sshd as a WebSocket at machine=. This run makes two keys and prints the public halves, which
# are no secret; the machine takes them only after its owner compares them with this log, and then only from this Mac's
# address. No file of the account is written: ssh gets its config from the work folder, and the app joins the two open
# connections at the ControlMaster path that it looks for (SSHCommandLine.existingControlPath).
# ask=1: only the question that the app asks before it closes a workspace in which a program runs. This needs a debug
# build of the app: app=SHA256 takes it from the test machine (/app.zip) and checks its digest. ask=then-all: after that, also all other steps.
# stand-in=PROGRAM: that program answers the control sockets instead of an app (a rehearsal, on any system).
# Prints RPW lines; read the last one: verdict=0 all as expected, 1 a step failed. The exit is 0 for both. Exit 3: the rig failed.
set -uo pipefail
cd "$(dirname "$0")/../.." || exit 3
root="$PWD" out="$PWD/.build/remote-people-walk"
rm -rf "$out" && mkdir -p "$out"
dmg="" machine="" stand_in="" ask=() app=""
for arg in "$@"; do
  case "$arg" in
    dmg=https://*) dmg="${arg#dmg=}" ;;
    machine=http*://*) machine="${arg#machine=}" ;;
    ask=1) ask=(--ask) ;;
    ask=then-all) ask=(--ask --then-all) ;;
    app=*) app="${arg#app=}" ;;
    stand-in=*) stand_in="${arg#stand-in=}" ;;
    *) echo "unknown argument: $arg" >&2; exit 2 ;;
  esac
done
[[ -n "$machine" ]] || { echo "RPW FAIL rig: machine= is required"; exit 3; }
umask 077
work="$(mktemp -d "${TMPDIR:-/tmp}/people-walk.XXXXXX")"; work="$(cd "$work" && pwd -P)"
side="$root/scripts/cmux-next/side-instance.sh" mnt="" pids=() sockets=() made=()
export CMUX_SIDE_ROOT="$work/side"; mkdir -p "$CMUX_SIDE_ROOT" "$work/app"
account="$(python3 -Ic 'import os, pwd; print(pwd.getpwuid(os.getuid()).pw_dir)')" || exit 3
sums() { for f in "$account"/.ssh "$account"/.ssh/*; do [[ -f "$f" ]] && cksum <"$f"; [[ -d "$f" ]] && find "$f" -maxdepth 1 | wc -l; done 2>/dev/null; true; }
before="$(sums)"
# shellcheck disable=SC2317  # run by the EXIT trap
cleanup() {
  for n in one two; do
    [[ -z "$stand_in" ]] && { "$side" stop "rpw$n"; "$side" remove "rpw$n"; } >/dev/null 2>&1
    ssh -F "$work/config" -S "$work/$n.master" -O exit "walk-$n-$$" >/dev/null 2>&1
  done
  [[ ${#pids[@]} -gt 0 ]] && kill "${pids[@]}" 2>/dev/null
  for s in "${sockets[@]+"${sockets[@]}"}"; do rm -f "$s"; done
  for d in "${made[@]+"${made[@]}"}"; do rmdir "$d" 2>/dev/null; done
  [[ -n "$mnt" ]] && hdiutil detach "$mnt" >/dev/null 2>&1
  [[ "$(sums)" == "$before" ]] && echo "RPW ssh files of the account: unchanged" || echo "RPW WARN ssh files of the account: CHANGED"
  rm -rf "$work"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

if [[ -z "$stand_in" && -z "$app" ]]; then
  if [[ -z "$dmg" ]]; then
    dmg="$(curl -fsSL --proto '=https' --retry 3 --retry-all-errors https://files-next.cmux.com/nightly-next/appcast-arm64.xml \
      | grep -oE 'url="https://[^"]+-macos-arm64-[0-9]+\.dmg"' | head -1 | cut -d'"' -f2)"
  fi
  [[ "$dmg" == https://* ]] || { echo "RPW FAIL rig: no NIGHTLY in the feed"; exit 3; }
  curl -fsSL --proto '=https' --retry 3 --retry-all-errors -o "$work/n.dmg" "$dmg" || { echo "RPW FAIL rig: download"; exit 3; }
  mnt="$work/mnt"; mkdir -p "$mnt"
  for try in 1 2 3; do hdiutil attach -nobrowse -readonly -mountpoint "$mnt" "$work/n.dmg" >/dev/null 2>&1 && break
    [[ $try == 3 ]] && { echo "RPW FAIL rig: attach"; exit 3; }; sleep 10; done
  from="$work/app/cmux NIGHTLY.app"
  ditto "$(find "$mnt" -maxdepth 1 -name '*.app' | head -1)" "$from" || exit 3
  hdiutil detach "$mnt" >/dev/null 2>&1 && mnt=""; rm -f "$work/n.dmg"
  echo "RPW macOS $(sw_vers -productVersion), app build $(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$from/Contents/Info.plist")"
fi

# The two connections.
for n in one two; do ssh-keygen -q -t ed25519 -N "" -C "" -f "$work/$n" || exit 3; sed 's/ *$//' "$work/$n.pub" >>"$work/keys"; done
sed 's/^/RPW key /' "$work/keys"
answer=""
for _ in $(seq 90); do
  answer="$(curl -4 -sS --max-time 20 -w '%{http_code}' --data-binary @"$work/keys" "$machine/ask")"
  [[ "$answer" == *200 || "$answer" == *40? ]] && break
  sleep 2
done
[[ "$answer" == "ssh-ed25519 "*200 ]] || { echo "RPW FAIL rig: the machine did not take the keys: ${answer: -3}"; exit 3; }
printf 'walk-host %s\n' "${answer%200}" | head -1 >"$work/known_hosts"
printf 'ws%s/' "${machine#http}" >"$work/url"
if [[ -z "$stand_in" && -n "$app" ]]; then
  curl -4 -fsS --max-time 600 --retry 3 --retry-all-errors -o "$work/a.zip" "$machine/app.zip" || { echo "RPW FAIL rig: the app"; exit 3; }
  [[ "$(shasum -a 256 "$work/a.zip" | cut -d' ' -f1)" == "$app" ]] || { echo "RPW FAIL rig: another app than expected"; exit 3; }
  ditto -x -k "$work/a.zip" "$work/app" && rm -f "$work/a.zip" || { echo "RPW FAIL rig: unpack"; exit 3; }
  from="$(find "$work/app" -maxdepth 1 -name '*.app' | head -1)"
  echo "RPW macOS $(sw_vers -productVersion), a debug build of the app"
fi
cat >"$work/config" <<EOF
Host walk-*
  User root
  HostKeyAlias walk-host
  IdentitiesOnly yes
  IdentityAgent none
  UserKnownHostsFile "$work/known_hosts"
  GlobalKnownHostsFile /dev/null
  ServerAliveInterval 15
  ProxyCommand "$(command -v python3)" -I "$root/scripts/measure/remote-session-walk-ws.py" "$work/url"
EOF
folder="$(getconf DARWIN_USER_TEMP_DIR 2>/dev/null || true)"; folder="${folder:-${TMPDIR:-/tmp}}"; folder="${folder%/}/sshctl-$(id -u)"
[[ -d "$folder" ]] || { mkdir -m 700 "$folder" && made+=("$folder"); }
for n in one two; do
  name="walk-$n-$$"
  sock="$folder/$(printf %s "$name" | { shasum -a 256 2>/dev/null || sha256sum; } | cut -c1-12).sock"
  sockets+=("$sock")
  ssh -F "$work/config" -i "$work/$n" -M -S "$sock" -N -oBatchMode=yes -oControlPersist=no "$name" 2>"$out/ssh-$n.log" &
  pids+=($!)
  for _ in $(seq 60); do [[ -S "$sock" ]] && break; sleep 0.5; done
  # As the app runs it: no config of ours, only the path.
  ssh -T -oBatchMode=yes -oControlPath="$sock" -oControlMaster=auto -- "$name" 'walk-ctl state' >"$out/probe-$n.txt" 2>&1 \
    || { echo "RPW FAIL rig: ssh $n"; tail -3 "$out/ssh-$n.log" "$out/probe-$n.txt"; exit 3; }
  export "control_$n=$sock"
done
echo "RPW ssh: two connections are open"

for n in one two; do
  if [[ -n "$stand_in" ]]; then
    control="control_$n"
    python3 -I "$stand_in" "$work/$n.sock" "walk-$n-$$" "${!control}" "$work/state-$n" >"$out/stand-in-$n.log" 2>&1 &
    pids+=($!); sock="$work/$n.sock"
  else
    "$side" make "rpw$n" --from "$from" --fresh --neutral-shell --label "cmux walk $n" >"$out/side-$n.log" 2>&1 || { echo "RPW FAIL rig: make"; tail -20 "$out/side-$n.log"; exit 3; }
    "$side" launch "rpw$n" --parked -- --skip-onboarding >>"$out/side-$n.log" 2>&1 || { echo "RPW FAIL rig: launch"; tail -20 "$out/side-$n.log"; exit 3; }
    sock="$("$side" socket "rpw$n")"
  fi
  for _ in $(seq 90); do [[ -S "$sock" ]] && break; sleep 1; done
  [[ -S "$sock" ]] || { echo "RPW FAIL rig: no control socket"; exit 3; }
  export "app_$n=$sock"
done
# shellcheck disable=SC2154  # app_one … control_two are exported above
python3 -I "$root/scripts/measure/remote-people-walk.py" "${ask[@]+"${ask[@]}"}" --out "$out" --one "$app_one" "walk-one-$$" "$control_one" --two "$app_two" "walk-two-$$" "$control_two"
status=$?
tar -czf "$work/report.tgz" -C "$out" . && mv "$work/report.tgz" "$out/report.tgz"
echo "RPW verdict=$status"
[[ $status == 3 ]] && exit 3
exit 0
