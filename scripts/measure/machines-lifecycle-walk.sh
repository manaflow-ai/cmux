#!/usr/bin/env bash
# The machines lifecycle (lifecycle-flows-audit part 3: add, connect, lose the network and reconnect, return to the
# Mac, a remote that sleeps, remove) walked on one fresh side instance, with a screenshot per step and a video (frames/ and, with ffmpeg, walk.mp4).
#   cmux-ci run --class exclusive --label measure --display --script scripts/measure/machines-lifecycle-walk.sh \
#     --ref <sha> [--arg=build=JOB|dmg=URL] --artifact .build/machines-walk/report.tgz --timeout 2400
# No build or dmg: the newest NIGHTLY. The "remote" is an sshd of this run's own on 127.0.0.1 (no root, a host
# key of its own, one key of this run's), whose sessions get a HOME under this run's folder, so the install the walk runs never
# touches the runner's ~/.local. The app reaches it through a `Host cmux-walk-remote` block this run adds to the
# top of the account's own ~/.ssh/config (not a step's relocated $HOME) and removes at exit. The steps are machines-lifecycle-walk.py's.
set -uo pipefail
# shellcheck source=scripts/measure/nightly-dmg-cache.sh
source "$(cd "$(dirname "$0")" && pwd)/nightly-dmg-cache.sh"
cd "$(dirname "$0")/../.." || exit 3
root="$PWD"
out="$root/.build/machines-walk"
rm -rf "$out" && mkdir -p "$out"
dmg="" build_job=""
for arg in "$@"; do
  case "$arg" in
    dmg=https://*) dmg="${arg#dmg=}" ;;
    build=*) build_job="${arg#build=}" ;;
    *) echo "unknown argument: $arg" >&2; exit 2 ;;
  esac
done
[[ -z "$build_job" || ( -z "$dmg" && "$build_job" =~ ^[0-9a-f]{24}$ ) ]] || { echo "use one app source: build=JOB or dmg=URL" >&2; exit 2; }
if [[ -z "$build_job$dmg" ]]; then
  dmg="$(curl -fsSL --retry 3 --retry-all-errors https://files-next.cmux.com/nightly-next/appcast-arm64.xml \
    | grep -oE 'url="https://[^"]+-macos-arm64-[0-9]+\.dmg"' | head -1 | cut -d'"' -f2)"
  [[ "$dmg" == https://* ]] || { echo "no nightly DMG in the feed" >&2; exit 3; }
fi
echo "MLW host $(hostname -s) macOS $(sw_vers -productVersion) user $(id -un) source ${build_job:+build=$build_job}${dmg:+dmg=$dmg}"

work="$(mktemp -d "${TMPDIR:-/tmp}/machines-walk.XXXXXX")"; work="$(cd "$work" && pwd -P)"
mkdir -p "$work/side"; CMUX_SIDE_ROOT="$work/side"; export CMUX_SIDE_ROOT
side="$root/scripts/cmux-next/side-instance.sh"
name="mlwalk"
mnt="" alias_name="cmux-walk-remote"
# ssh (and the app's ssh) read the account's own home from the user database, never $HOME, which a fleet step
# relocates; an alias in $HOME/.ssh/config there is one no ssh reads.
ssh_home="$(python3 -Ic 'import os, pwd; print(pwd.getpwuid(os.getuid()).pw_dir)')" || exit 3
ssh_config="$ssh_home/.ssh/config"
begin="# >>> machines-lifecycle-walk $$" end="# <<< machines-lifecycle-walk $$"
drop_block() { # $1 begin marker, $2 end marker
  awk -v b="$1" -v e="$2" '$0==b{skip=1;next} $0==e{skip=0;next} !skip' "$ssh_config" >"$ssh_config.mlw" && mv "$ssh_config.mlw" "$ssh_config"
}
# shellcheck disable=SC2317  # run by the EXIT trap
cleanup() {
  "$side" stop "$name" >/dev/null 2>&1 || true
  "$side" remove "$name" >/dev/null 2>&1 || true
  "$work/remote-ctl" drop >/dev/null 2>&1 || true
  [[ -f "$ssh_config" ]] && grep -qF "$begin" "$ssh_config" && drop_block "$begin" "$end"
  [[ -n "$mnt" ]] && measure_detach_dmg "$mnt"
  tar -czf "$out/report.tgz" -C "$out" --exclude report.tgz . 2>/dev/null || true
  rm -rf "$work"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# The app.
mkdir -p "$work/app"
if [[ -n "$build_job" ]]; then
  ci="$(command -v cmux-ci || true)"; ci="${ci:-$HOME/.local/bin/cmux-ci}"
  "$ci" artifact "$build_job" "$work/app.zip" || exit 3
  ditto -x -k "$work/app.zip" "$work/app" || exit 3
  app="$(find "$work/app" -maxdepth 3 -name '*.app' -prune -print | head -1)"
else
  measure_download_nightly_dmg "$dmg" "$work/nightly.dmg" "cmux-measure/1" "MLW" || { echo "MLW download failed"; exit 3; }
  mnt="$work/mnt"; mkdir -p "$mnt"
  hdiutil attach -nobrowse -readonly -mountpoint "$mnt" "$work/nightly.dmg" >/dev/null || exit 3
  app="$work/app/cmux NIGHTLY.app"
  ditto "$(find "$mnt" -maxdepth 1 -name '*.app' | head -1)" "$app" || exit 3
  measure_detach_dmg "$mnt" || exit 3; mnt=""
fi
[[ -n "$app" && -f "$app/Contents/Info.plist" ]] || { echo "MLW no app in the supplied artifact" >&2; exit 3; }
pb() { [[ -f "$1/Contents/Info.plist" ]] || return 0; /usr/libexec/PlistBuddy -c "Print :$2" "$1/Contents/Info.plist" 2>/dev/null || true; }
echo "MLW app $(basename "$app") version $(pb "$app" CFBundleShortVersionString) build $(pb "$app" CFBundleVersion) commit $(pb "$app" CMUXCommit)"

# The remote: an sshd of this run's own.
port="$(python3 -I -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])')"
mkdir -p "$work/remote-home"
ssh-keygen -q -t ed25519 -N "" -f "$work/hostkey" || exit 3
ssh-keygen -q -t ed25519 -N "" -f "$work/id" || exit 3
cp "$work/id.pub" "$work/authorized_keys"
printf '[127.0.0.1]:%s %s\n' "$port" "$(cut -d' ' -f1,2 "$work/hostkey.pub")" >"$work/known_hosts"
cat >"$work/remote-shell" <<SH
#!/bin/sh
export HOME="$work/remote-home"
cd "\$HOME" || exit 1
if [ -n "\$SSH_ORIGINAL_COMMAND" ]; then exec /bin/sh -c "\$SSH_ORIGINAL_COMMAND"; else exec /bin/sh -l; fi
SH
chmod +x "$work/remote-shell"
cat >"$work/sshd_config" <<CFG
Port $port
ListenAddress 127.0.0.1
HostKey $work/hostkey
PidFile $work/sshd.pid
AuthorizedKeysFile $work/authorized_keys
PasswordAuthentication no
KbdInteractiveAuthentication no
UsePAM no
StrictModes no
ForceCommand $work/remote-shell
CFG
cat >"$work/remote-ctl" <<CTL
#!/bin/bash
# drop | restore | freeze | thaw: this run's sshd and every process under it, nothing else.
tree() { local p; for p in \$(pgrep -P "\$1"); do tree "\$p"; echo "\$p"; done; }
master() { [[ -f "$work/sshd.pid" ]] && cat "$work/sshd.pid"; }
case "\$1" in
  restore) /usr/sbin/sshd -f "$work/sshd_config" -E "$out/sshd.log" && sleep 0.5 && echo "sshd \$(master)" ;;
  drop) m=\$(master); [[ -n "\$m" ]] || exit 0; kids=\$(tree "\$m"); kill -KILL \$kids "\$m" 2>/dev/null; rm -f "$work/sshd.pid"; ( trap '' PIPE; echo "killed \$m \$kids" ) || true ;;
  freeze|thaw) m=\$(master); kids=\$(tree "\$m"); sig=STOP; [[ "\$1" == thaw ]] && sig=CONT; [[ -n "\$kids" ]] && kill -\$sig \$kids; echo "\$1 \$kids" ;;
esac
CTL
chmod +x "$work/remote-ctl"
"$work/remote-ctl" restore || { echo "MLW sshd did not start"; cat "$out/sshd.log"; exit 3; }
mkdir -p "$ssh_home/.ssh" && chmod 700 "$ssh_home/.ssh"; touch "$ssh_config"
# A run killed before its EXIT trap left its block; drop each one whose process is gone.
for pid in $(sed -n 's/^# >>> machines-lifecycle-walk \([0-9][0-9]*\)$/\1/p' "$ssh_config"); do
  kill -0 "$pid" 2>/dev/null || drop_block "# >>> machines-lifecycle-walk $pid" "# <<< machines-lifecycle-walk $pid"
done
{ printf '%s\nHost %s\n  HostName 127.0.0.1\n  Port %s\n  User %s\n  IdentityFile %s\n  IdentitiesOnly yes\n  UserKnownHostsFile %s\n%s\n' \
    "$begin" "$alias_name" "$port" "$(id -un)" "$work/id" "$work/known_hosts" "$end"; cat "$ssh_config"; } >"$ssh_config.mlw" \
  && mv "$ssh_config.mlw" "$ssh_config"
ssh -T -oBatchMode=yes "$alias_name" 'echo remote-ok HOME=$HOME' >"$out/ssh-probe.txt" 2>&1 || { echo "MLW ssh to the alias failed"; cat "$out/ssh-probe.txt"; exit 3; }
echo "MLW remote $(cat "$out/ssh-probe.txt")"

# A fresh side instance.
"$side" make "$name" --from "$app" --label "cmux mlwalk" >"$out/side.log" 2>&1 || { echo "MLW side make failed"; cat "$out/side.log"; exit 3; }
copy="$("$side" path "$name")"
"$side" launch "$name" --front -- --skip-onboarding >>"$out/side.log" 2>&1 || { echo "MLW side launch failed"; exit 3; }
sock="$("$side" socket "$name")"
for _ in $(seq 1 90); do [[ -S "$sock" ]] && break; sleep 1; done
[[ -S "$sock" ]] || { echo "MLW no control socket"; exit 3; }
sleep 5  # the first window settles

# Step 5 moves apps in front through LaunchServices (`open -a`, as a Dock click does), never an Apple event: an
# osascript `tell application ... to activate` asks the worker for Automation consent ("wants access to control
# Finder", or the copy), a prompt nobody answers on a fleet Mac that stays over later runs
# (no-unattended-prompts.test.py). `open -a Finder` opens a Finder window when Finder has none; that asks nothing.
# The shots and the video's frames are the app's own window.screenshot (machines-lifecycle-walk.py): a fleet step's
# shell has no Screen Recording grant, so screencapture gets only "could not create image from display".
python3 -I "$root/scripts/measure/machines-lifecycle-walk.py" --socket "$sock" --destination "$alias_name" \
  --remote-ctl "$work/remote-ctl" --out "$out" \
  --activate "/usr/bin/open -a $(printf '%q' "$copy")" \
  --background "/usr/bin/open -a Finder"
status=$?
# frames/ is a frame every 2 s; played at 4 frames a second (8x). Without ffmpeg the frames ship and make it later.
if command -v ffmpeg >/dev/null && compgen -G "$out/frames/*.png" >/dev/null; then
  ffmpeg -loglevel error -y -framerate 4 -i "$out/frames/%05d.png" -vf "scale=trunc(iw/2)*2:trunc(ih/2)*2" \
    -c:v libx264 -pix_fmt yuv420p "$out/walk.mp4" && echo "MLW video walk.mp4"
fi
"$side" logs "$name" >"$out/app.log" 2>&1 || true
echo "MLW status=$status"
exit "$status"
