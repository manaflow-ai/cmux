#!/usr/bin/env bash
# One published NIGHTLY, started on a fleet Mac in the background with a home of its own and no account, uses the
# workspaces of a remote session over its SSH link: does the machine appear, does a workspace open, does typing
# work, does a split work, does the link stay, and does a workspace leave the list when its owner takes it back?
#   cmux-ci run --class light --os macos --display --script scripts/measure/remote-session-walk.sh --ref <sha> \
#     --arg=machine=https://HOST/PATH --artifact .build/remote-session-walk/report.tgz --timeout 1500 [--arg=dmg=URL]
# The test machine serves its sshd as a WebSocket at machine=. A POST of a public key to PATH/key registers it, once,
# and answers with the machine's host key: this run makes a key of its own, and the private half stays here. On it,
# bin/cmux-tui links to the session under test, and `walk-ctl` answers unshare, heard (the commands that the session
# got) and has (the text of /tmp/walk-* in the shared workspace).
# ssh reads the account's own ~/.ssh/config, so this run adds one Host block there and takes it out at exit, as
# machines-lifecycle-walk.sh does. Prints RSW lines; read the last one: verdict=0 all as
# expected, 1 a step failed. The exit is 0 for both, because a step that fails returns no report. Exit 3: the rig failed.
set -uo pipefail
cd "$(dirname "$0")/../.." || exit 3
root="$PWD"
out="$root/.build/remote-session-walk"
rm -rf "$out" && mkdir -p "$out"
dmg="" machine=""
for arg in "$@"; do
  case "$arg" in
    dmg=https://*) dmg="${arg#dmg=}" ;;
    machine=https://*) machine="${arg#machine=}" ;;
    *) echo "unknown argument: $arg" >&2; exit 2 ;;
  esac
done
[[ -n "$machine" ]] || { echo "RSW FAIL rig: machine= is required"; exit 3; }
echo "RSW host macOS $(sw_vers -productVersion)"
umask 077
work="$(mktemp -d "${TMPDIR:-/tmp}/remote-walk.XXXXXX")"; work="$(cd "$work" && pwd -P)"
mkdir -p "$work/side" "$work/app"
CMUX_SIDE_ROOT="$work/side"; export CMUX_SIDE_ROOT
side="$root/scripts/cmux-next/side-instance.sh" name="rswalk" mnt="" alias_name="walk-remote-$$"
ssh_home="$(python3 -Ic 'import os, pwd; print(pwd.getpwuid(os.getuid()).pw_dir)')" || exit 3
config="$ssh_home/.ssh/config" had_config=""
[[ -e "$config" ]] && had_config=1
begin="# >>> remote-session-walk $$" end="# <<< remote-session-walk $$"
# shellcheck disable=SC2317  # run by the EXIT trap
cleanup() {
  "$side" stop "$name" >/dev/null 2>&1 || true
  "$side" remove "$name" >/dev/null 2>&1 || true
  if [[ -f "$config" ]] && grep -qxF "$begin" "$config"; then
    awk -v b="$begin" -v e="$end" '$0==b{skip=1;next} $0==e{skip=0;next} !skip' "$config" >"$work/config" && cat "$work/config" >"$config"
    [[ -z "$had_config" && ! -s "$config" ]] && rm -f "$config"
    grep -qF "remote-session-walk $$" "$config" 2>/dev/null && echo "RSW WARN the ssh block is still there" || echo "RSW ssh block removed"
  fi
  [[ -n "$mnt" ]] && hdiutil detach "$mnt" >/dev/null 2>&1
  rm -rf "$work"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

mkdir -p "$work/in"
printf 'wss://%s\n' "${machine#https://}" >"$work/in/url"
ssh-keygen -q -t ed25519 -N "" -C "" -f "$work/in/id" || exit 3
hostkey="$(curl -fsS --proto '=https' --max-time 30 --data-binary @"$work/in/id.pub" "$machine/key")" \
  || { echo "RSW FAIL rig: the machine did not take the key"; exit 3; }
[[ "$hostkey" == "ssh-ed25519 "* ]] || { echo "RSW FAIL rig: no host key"; exit 3; }
printf 'walk-remote-host %s\n' "$hostkey" >"$work/in/known_hosts"
python="$(command -v python3)"
mkdir -p "$ssh_home/.ssh" && chmod 700 "$ssh_home/.ssh"
block="$(printf '%s\nHost %s\n  User root\n  HostKeyAlias walk-remote-host\n  IdentityFile "%s"\n  IdentitiesOnly yes\n  IdentityAgent none\n  UserKnownHostsFile "%s"\n  ProxyCommand "%s" -I "%s" "%s"\nMatch all\n%s' \
  "$begin" "$alias_name" "$work/in/id" "$work/in/known_hosts" "$python" "$root/scripts/measure/remote-session-walk-ws.py" "$work/in/url" "$end")"
{ printf '%s\n' "$block"; cat "$config" 2>/dev/null; } >"$work/config" && cat "$work/config" >"$config" || exit 3
ssh -T -oBatchMode=yes "$alias_name" 'echo remote-ok; uname -s -m' >"$out/ssh-probe.txt" 2>&1 || { echo "RSW FAIL rig: ssh"; cat "$out/ssh-probe.txt"; exit 3; }
echo "RSW remote $(tr '\n' ' ' <"$out/ssh-probe.txt")"

if [[ -z "$dmg" ]]; then
  dmg="$(curl -fsSL --proto '=https' --retry 3 --retry-all-errors https://files-next.cmux.com/nightly-next/appcast-arm64.xml \
    | grep -oE 'url="https://[^"]+-macos-arm64-[0-9]+\.dmg"' | head -1 | cut -d'"' -f2)"
fi
[[ "$dmg" == https://* ]] || { echo "RSW FAIL rig: no NIGHTLY in the feed"; exit 3; }
curl -fsSL --proto '=https' --retry 3 --retry-all-errors -o "$work/n.dmg" "$dmg" || { echo "RSW FAIL rig: download"; exit 3; }
mnt="$work/mnt"; mkdir -p "$mnt"
for try in 1 2 3; do hdiutil attach -nobrowse -readonly -mountpoint "$mnt" "$work/n.dmg" >/dev/null && break
  [[ $try == 3 ]] && { echo "RSW FAIL rig: attach"; exit 3; }; sleep 10; done
from="$work/app/cmux NIGHTLY.app"
ditto "$(find "$mnt" -maxdepth 1 -name '*.app' | head -1)" "$from" || exit 3
hdiutil detach "$mnt" >/dev/null && mnt=""
rm -f "$work/n.dmg"
pb() { [[ -f "$from/Contents/Info.plist" ]] || return 0; /usr/libexec/PlistBuddy -c "Print :$1" "$from/Contents/Info.plist" 2>/dev/null || echo unknown; }
echo "RSW app $(pb CFBundleShortVersionString) build $(pb CFBundleVersion) commit $(pb CMUXCommit)"

"$side" make "$name" --from "$from" --fresh --neutral-shell --label "cmux walk" >"$out/side.log" 2>&1 || { echo "RSW FAIL rig: make"; tail -20 "$out/side.log"; exit 3; }
"$side" launch "$name" --parked -- --skip-onboarding >>"$out/side.log" 2>&1 || { echo "RSW FAIL rig: launch"; tail -20 "$out/side.log"; exit 3; }
sock="$("$side" socket "$name")"
for _ in $(seq 1 90); do [[ -S "$sock" ]] && break; sleep 1; done
[[ -S "$sock" ]] || { echo "RSW FAIL rig: no control socket"; exit 3; }
python3 -I "$root/scripts/measure/remote-session-walk.py" --socket "$sock" --destination "$alias_name" --out "$out"
status=$?
"$side" logs "$name" >"$out/app.log" 2>&1 || true
tar -czf "$out/report.tgz" -C "$out" --exclude report.tgz . 2>/dev/null || true
echo "RSW verdict=$status"
[[ $status == 3 ]] && exit 3
exit 0
