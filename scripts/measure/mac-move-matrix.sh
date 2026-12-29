#!/usr/bin/env bash
# Mac to Mac move matrix: a stub agent session moves from this Mac (the driver, A) to another Mac (the target, B) and
# back, laps times, for Claude and Codex, in a git folder and in a plain folder. Leo, 2026-12-09: "let's also
# parallel hill climb moving between macs and back". It is the stick the register, transfer and handshake climbers
# measure with, so every move prints its wall time and acpmux's own stage times (stagesMs), exploded out.
#
# No real model and no real account (Leo, 12-08, paraphrased: stub everything, always): each Mac
# answers from tests/fixtures/model-stub through codex-stub-home.py (a made-up Codex sign-in, a Claude profile with
# a made-up key on the stub's port). Nothing reads or writes the Mac's own acpmux, Claude or Codex: each side runs
# in a scratch HOME under this step's folder, with its own acpmux daemon, and the target's sshd is an unprivileged
# one on a high port that lets in one ephemeral key from the driver's address and enters that scratch HOME.
#
#   mac-move-matrix.sh role=solo   [laps=N] [harness=claude,codex] [build=N|dmg=URL|client_at=SHA|acpmux=PATH]
#   mac-move-matrix.sh role=driver peer=B_IP token=HEX64 [...]     (one half of a cmux-ci --pair run, on A)
#   mac-move-matrix.sh role=target peer=A_IP self=B_IP token=HEX64 (the other half, on B)
#
#   solo        both sides on this Mac (B over loopback ssh): a try, or a run with no second Mac
#   build=N     the NIGHTLY build N's acpmux (default: the newest NIGHTLY in the appcast)
#   client_at=SHA  acpmux built at SHA, any commit or pull request head (the same-tree published binary when PR CI
#               published one, else a Cargo build here), so a climber's after-number needs no NIGHTLY. Both halves
#               build or fetch at the same SHA.
#   acpmux=PATH an acpmux already on this Mac (tries only)
#
# Output in .build/mac-move-matrix/: run.log, one "MMM " JSON line per move, matrix.md (p50/p95/n/fail per harness,
# direction and folder kind; each stage's p50; the three slowest stages), report.tgz (the cmux-ci artifact).
set -uo pipefail
# shellcheck source=scripts/measure/nightly-dmg-cache.sh
source "$(cd "$(dirname "$0")" && pwd)/nightly-dmg-cache.sh"
cd "$(dirname "$0")/../.."
root="$PWD"

role=solo peer="" self="" token="" laps=10 harness=claude,codex build="" dmg="" client_at="" acpmux_bin=""
for arg in "$@"; do
  case "$arg" in
    role=*) role="${arg#role=}" ;;
    peer=*) peer="${arg#peer=}" ;;
    self=*) self="${arg#self=}" ;;
    token=*) token="${arg#token=}" ;;
    laps=*) laps="${arg#laps=}" ;;
    harness=*) harness="${arg#harness=}" ;;
    build=*) build="${arg#build=}" ;;
    dmg=*) dmg="${arg#dmg=}" ;;
    client_at=*) client_at="${arg#client_at=}" ;;
    acpmux=*) acpmux_bin="${arg#acpmux=}" ;;
    *) echo "mac-move-matrix: unknown argument $arg" >&2; exit 2 ;;
  esac
done
ipv4='^[0-9]{1,3}(\.[0-9]{1,3}){3}$'
case "$role" in
  solo) peer=127.0.0.1 self=127.0.0.1; token="$(openssl rand -hex 32)" ;;
  driver) [[ "$peer" =~ $ipv4 ]] || { echo "role=driver needs peer=IPv4" >&2; exit 2; } ;;
  target) [[ "$peer" =~ $ipv4 && "$self" =~ $ipv4 ]] || { echo "role=target needs peer=IPv4 self=IPv4" >&2; exit 2; } ;;
  *) echo "role= is solo, driver or target" >&2; exit 2 ;;
esac
[[ "$token" =~ ^[0-9a-f]{64}$ ]] || { echo "token= takes 64 hex characters" >&2; exit 2; }
[[ "$laps" =~ ^[0-9]+$ && "$laps" -ge 1 && "$laps" -le 100 ]] || { echo "laps= takes 1 to 100" >&2; exit 2; }
[[ "$harness" =~ ^(claude|codex)(,(claude|codex))?$ ]] || { echo "harness= takes claude, codex or both" >&2; exit 2; }
[[ -z "$build" || "$build" =~ ^[0-9]+$ ]] || { echo "build= takes a NIGHTLY build number" >&2; exit 2; }
[[ -z "$client_at" || "$client_at" =~ ^[0-9a-f]{7,40}$ ]] || { echo "client_at= takes a commit SHA" >&2; exit 2; }
[[ -z "$dmg" || "$dmg" == https://files-next.cmux.com/* ]] || { echo "dmg= takes a files-next.cmux.com URL" >&2; exit 2; }

http_port=4182 ssh_port=4183
side="$role"; [[ "$role" == solo ]] && side=driver
out="$root/.build/mac-move-matrix${MMX_SUFFIX:-}"
rm -rf "$out"; mkdir -p "$out"
work="$(mktemp -d "${TMPDIR:-/tmp}/mmx.XXXXXX")"; work="$(cd "$work" && pwd -P)"
pids=()
cleanup() {
  local status=$?
  for p in ${pids[@]+"${pids[@]}"}; do kill "$p" 2>/dev/null; done
  [[ -n "${mnt:-}" ]] && measure_detach_dmg "$mnt"
  [[ -n "${daemon_pid:-}" ]] && kill "$daemon_pid" 2>/dev/null
  [[ -f "$work/ssh/sshd.pid" ]] && kill "$(cat "$work/ssh/sshd.pid")" 2>/dev/null
  for log in "$work"/home/.acpmux/daemon*.log "$work"/home/.acpmux/logs/*.log "$work"/ssh/sshd.log "$work"/*.log; do
    [[ -f "$log" ]] && cp "$log" "$out/$side-$(basename "$log")" 2>/dev/null
  done
  if [[ "$role" != target || -z "${MMX_SUFFIX:-}" ]]; then
    tar -czf "$work/report.tgz" -C "$out" . 2>/dev/null && mv "$work/report.tgz" "$out/report.tgz"
  fi
  . "$root/scripts/measure/remove-scratch.sh"; measure_remove_scratch "$work"
  exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
say() { echo "MMM $side $*" | tee -a "$out/run.log"; }
ms() { python3 -c 'import time; print(int(time.time()*1000))'; }

# --- the solo target: the same script as role=target over loopback, in the background -------------------------
if [[ "$role" == solo ]]; then
  MMX_SUFFIX=-target "$0" role=target peer=127.0.0.1 self=127.0.0.1 token="$token" harness="$harness" \
    ${build:+build="$build"} ${dmg:+dmg="$dmg"} ${client_at:+client_at="$client_at"} ${acpmux_bin:+acpmux="$acpmux_bin"} \
    >"$out/target.log" 2>&1 &
  pids+=($!)
fi

# --- the client: NIGHTLY by default, client_at=SHA, or acpmux=PATH ---------------------------------------------
home="$work/home"; mkdir -p "$home/.local/bin" "$work/bin"
t0=$(ms)
if [[ -n "$acpmux_bin" ]]; then
  cp "$acpmux_bin" "$home/.local/bin/acpmux" || { say "FAIL rig: cannot copy $acpmux_bin"; exit 3; }
  client="path:$acpmux_bin"
elif [[ -n "$client_at" ]]; then
  depth=(); [[ "$(git rev-parse --is-shallow-repository 2>/dev/null)" == true ]] && depth=(--depth=1)
  git cat-file -e "$client_at^{commit}" 2>/dev/null \
    || git fetch -q --no-tags --no-recurse-submodules ${depth[@]+"${depth[@]}"} origin "$client_at" \
    || git fetch -q --no-tags --no-recurse-submodules ${depth[@]+"${depth[@]}"} https://github.com/manaflow-ai/cmux.git "$client_at" \
    || { say "FAIL rig: cannot fetch $client_at"; exit 3; }
  full="$(git rev-parse "$client_at^{commit}")"
  git worktree prune
  git worktree add -q --detach "$work/at" "$full" || { say "FAIL rig: worktree at $full"; exit 3; }
  if [[ "$(git -C "$work/at" config --bool core.sparseCheckout 2>/dev/null)" == true ]]; then
    git -C "$work/at" sparse-checkout add /cmux-tui/ /scripts/ >/dev/null 2>&1 || git -C "$work/at" sparse-checkout disable
  fi
  # build-acpmux.sh takes the same-tree published binary first (PR CI's), else builds with Cargo.
  (cd "$work/at" && CI="${CI:-1}" scripts/cmux-next/build-acpmux.sh --output "$home/.local/bin/acpmux") >"$work/client-build.log" 2>&1 \
    || { tail -n 5 "$work/client-build.log"; say "FAIL rig: acpmux build at $full"; exit 3; }
  git worktree remove --force "$work/at" >/dev/null 2>&1
  client="commit:$full ($(grep -m1 -oE 'same-tree fetch|Cargo build|cache' "$work/client-build.log" || echo built))"
else
  if [[ -n "$build" ]]; then dmg="https://files-next.cmux.com/nightly-next/cmux-nightly-next-macos-arm64-$build.dmg"; fi
  if [[ -z "$dmg" ]]; then
    dmg="$(curl -fsSL --retry 3 --retry-all-errors https://files-next.cmux.com/nightly-next/appcast-arm64.xml \
      | grep -oE 'url="https://[^"]+-macos-arm64-[0-9]+\.dmg"' | head -1 | cut -d'"' -f2)"
  fi
  [[ "$dmg" == https://* ]] || { say "FAIL rig: no nightly DMG in the feed"; exit 3; }
  measure_download_nightly_dmg "$dmg" "$work/nightly.dmg" "cmux-measure/1" "MMM" || { say "FAIL rig: download $dmg"; exit 3; }
  mnt="$work/mnt"; mkdir -p "$mnt"
  hdiutil attach -nobrowse -readonly -mountpoint "$mnt" "$work/nightly.dmg" >/dev/null || { say "FAIL rig: attach"; exit 3; }
  app="$(find "$mnt" -maxdepth 1 -name '*.app' | head -1)"
  # The NIGHTLY ships acpmux as a link to the multicall bin/cmux (bundle-cmux-tui.sh); ditto copies the file it
  # names, and the copy runs as acpmux by its name. -f: the link must resolve.
  bin="$(find "$app/Contents/Resources/bin" "$app/Contents/MacOS" -maxdepth 1 -name acpmux \( -type f -o -type l \) 2>/dev/null | head -1)"
  [[ -n "$bin" && -f "$bin" ]] || { say "FAIL rig: no acpmux in $app"; exit 3; }
  # Out of the bundle, without quarantine: run from the mounted app over ssh it stalled in dyld (12-09).
  ditto --noqtn "$bin" "$home/.local/bin/acpmux"
  measure_detach_dmg "$mnt"; mnt=""
  client="nightly:${dmg##*/}"
fi
cli="$home/.local/bin/acpmux"
chmod +x "$cli"
version="$(perl -e '$t=shift; defined($p=fork) or die qq(fork $!); if(!$p){setpgrp; exec @ARGV or die qq(exec $ARGV[0]: $!)} $SIG{$_}=sub{kill KILL=>-$p,$p; exit 142} for qw(ALRM INT TERM HUP); alarm $t; waitpid $p,0; exit($?&127 ? 128+($?&127) : $?>>8)' 60 "$cli" --version 2>&1 | head -1)"
say "client $client; $version; $(( $(ms) - t0 )) ms"

# --- this side's scratch HOME: its acpmux daemon, model stubs and harness profiles ------------------------------
export HOME="$home" ACPMUX_HOME="$home/.acpmux" PATH="$home/.local/bin:$work/bin:$PATH"
export XDG_CONFIG_HOME="$home/.config"
unset CMUX_SOCKET_PATH CMUX_WORKSPACE_ID CMUX_SURFACE_ID ACPMUX_SESSION_ID ACPMUX_SOCKET
mkdir -p "$ACPMUX_HOME" "$XDG_CONFIG_HOME"
ws_port="$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])')"
write_config() { # $1: peers JSON
  python3 -c 'import json,sys; c={"websocket":{"listen":"127.0.0.1:"+sys.argv[1]}}; p=json.loads(sys.argv[2]); c.update({"peers":p} if p else {}); print(json.dumps(c, indent=2))' \
    "$ws_port" "$1" >"$ACPMUX_HOME/config.json"
}
write_config '{}'
setup_harnesses() {
  if [[ ",$harness," == *",codex,"* ]]; then
    perl -e '$t=shift; defined($p=fork) or die qq(fork $!); if(!$p){setpgrp; exec @ARGV or die qq(exec $ARGV[0]: $!)} $SIG{$_}=sub{kill KILL=>-$p,$p; exit 142} for qw(ALRM INT TERM HUP); alarm $t; waitpid $p,0; exit($?&127 ? 128+($?&127) : $?>>8)' 600 "$cli" harness install codex --json >"$work/harness-install-codex.log" 2>&1
    codex_bin="$(tail -n 1 "$work/harness-install-codex.log" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("path") or "")' 2>/dev/null)"
    [[ -x "$codex_bin" ]] || { say "FAIL rig: codex install: $(tail -n 1 "$work/harness-install-codex.log")"; return 1; }
    # A move reads and restores the Codex transcript under $HOME/.codex, so the stub's Codex home is that.
    stub="$(python3 -I scripts/measure/codex-stub-home.py local "$HOME/.codex" "$work" 2>"$work/codex-stub.err")" \
      || { say "FAIL rig: codex stub: $(tail -n 1 "$work/codex-stub.err")"; return 1; }
    pids+=("${stub##* }")
    "$cli" harness add codex --example codex --command "$codex_bin" --arg app-server --home "$HOME/.codex" --force >"$work/codex-profile.log" 2>&1 \
      || { say "FAIL rig: codex profile: $(tail -n 1 "$work/codex-profile.log")"; return 1; }
  fi
  if [[ ",$harness," == *",claude,"* ]]; then
    if ! command -v claude >/dev/null; then
      perl -e '$t=shift; defined($p=fork) or die qq(fork $!); if(!$p){setpgrp; exec @ARGV or die qq(exec $ARGV[0]: $!)} $SIG{$_}=sub{kill KILL=>-$p,$p; exit 142} for qw(ALRM INT TERM HUP); alarm $t; waitpid $p,0; exit($?&127 ? 128+($?&127) : $?>>8)' 900 "$cli" harness install claude --json >"$work/harness-install-claude.log" 2>&1 \
        || { say "FAIL rig: claude install: $(tail -n 1 "$work/harness-install-claude.log")"; return 1; }
    fi
    cstub="$(python3 -I scripts/measure/codex-stub-home.py local "$work/claude-stub" "$work" 2>"$work/claude-stub.err")" \
      || { say "FAIL rig: claude stub: $(tail -n 1 "$work/claude-stub.err")"; return 1; }
    pids+=("${cstub##* }")
    port="$(printf '%s\n' "$cstub" | sed -n 's/^port \([0-9]*\) .*/\1/p')"
    # Claude Code's own settings in the scratch HOME, as codex-stub-home.py claude-remote writes them on a Cloud
    # machine: the stub's URL and an apiKeyHelper that prints a made-up key. Not a --key profile: that stores the
    # key in the login Keychain, which a step with no console session cannot unlock ("/usr/bin/security did not
    # finish in 60 s" over ssh, 12-09).
    mkdir -p "$HOME/.claude"
    printf '{"apiKeyHelper":"echo cmm-stub-key","env":{"ANTHROPIC_BASE_URL":"http://127.0.0.1:%s"}}\n' "$port" >"$HOME/.claude/settings.json"
  fi
}
start_daemon() {
  "$cli" daemon run >"$work/daemon.log" 2>&1 &
  daemon_pid=$!
  local i
  for i in $(seq 1 60); do
    perl -e '$t=shift; defined($p=fork) or die qq(fork $!); if(!$p){setpgrp; exec @ARGV or die qq(exec $ARGV[0]: $!)} $SIG{$_}=sub{kill KILL=>-$p,$p; exit 142} for qw(ALRM INT TERM HUP); alarm $t; waitpid $p,0; exit($?&127 ? 128+($?&127) : $?>>8)' 10 "$cli" daemon status --json >/dev/null 2>&1 && return 0
    perl -e 'select(undef,undef,undef,0.5)'
  done
  say "FAIL rig: the daemon did not answer in 30 s: $(tail -n 2 "$work/daemon.log")"; return 1
}
t0=$(ms)
setup_harnesses || exit 3
say "harnesses $harness ready; $(( $(ms) - t0 )) ms"

mkdir -p "$work/ssh" "$work/share"; chmod 700 "$work/ssh"
if [[ "$side" == target ]]; then
  start_daemon || exit 3
  # The rendezvous: the driver puts its key here and reads this side's sshd, user, home and host key back.
  python3 -I scripts/measure/mac-move-matrix.py serve --bind "$self" --port "$http_port" --token "$token" --dir "$work/share" \
    >"$work/http.log" 2>&1 &
  pids+=($!)
  say "waiting for the driver's key on $self:$http_port"
  for i in $(seq 1 2400); do [[ -s "$work/share/client.pub" ]] && break; sleep 1; done
  [[ -s "$work/share/client.pub" ]] || { say "FAIL rig: no key from the driver in 40 min"; exit 3; }
  ssh-keygen -q -t ed25519 -N "" -f "$work/ssh/hostkey" -C mmx-host
  cat >"$work/ssh/enter" <<EOF
#!/bin/sh
export HOME='$HOME' ACPMUX_HOME='$ACPMUX_HOME' XDG_CONFIG_HOME='$XDG_CONFIG_HOME' PATH='$PATH'
cd "\$HOME" || exit 1
if [ -n "\$SSH_ORIGINAL_COMMAND" ]; then exec /bin/sh -c "\$SSH_ORIGINAL_COMMAND"; else exec /bin/sh; fi
EOF
  chmod 755 "$work/ssh/enter"
  key="$(head -1 "$work/share/client.pub")"
  [[ "$key" =~ ^ssh-ed25519\ [A-Za-z0-9+/=]+(\ .*)?$ ]] || { say "FAIL rig: the driver's key is not one ed25519 key"; exit 3; }
  echo "from=\"$peer\",command=\"$work/ssh/enter\",no-agent-forwarding,no-X11-forwarding $key" >"$work/ssh/authorized_keys"
  cat >"$work/ssh/sshd_config" <<EOF
Port $ssh_port
ListenAddress $self
HostKey $work/ssh/hostkey
AuthorizedKeysFile $work/ssh/authorized_keys
PidFile $work/ssh/sshd.pid
UsePAM no
PasswordAuthentication no
KbdInteractiveAuthentication no
AllowTcpForwarding yes
AllowStreamLocalForwarding yes
StrictModes no
AllowUsers $(id -un)
EOF
  /usr/sbin/sshd -D -e -f "$work/ssh/sshd_config" >"$work/sshd.log" 2>&1 &
  pids+=($!)
  sleep 1
  kill -0 "${pids[${#pids[@]}-1]}" 2>/dev/null || { say "FAIL rig: sshd: $(tail -n 2 "$work/sshd.log")"; exit 3; }
  python3 -c 'import json,sys; print(json.dumps({"user":sys.argv[1],"ssh_port":int(sys.argv[2]),"ws_port":int(sys.argv[3]),"home":sys.argv[4],"acpmux":sys.argv[5],"hostkey":open(sys.argv[6]).read().strip()}))' \
    "$(id -un)" "$ssh_port" "$ws_port" "$HOME" "$cli" "$work/ssh/hostkey.pub" >"$work/share/info.tmp"
  mv "$work/share/info.tmp" "$work/share/info.json"
  say "ready: sshd $self:$ssh_port, acpmux ws 127.0.0.1:$ws_port, home $HOME"
  # Up to the step's own timeout: the driver says done when its laps end.
  for i in $(seq 1 7200); do [[ -e "$work/share/done" ]] && break; sleep 1; done
  say "done ($( [[ -e "$work/share/done" ]] && echo "the driver finished" || echo "no word from the driver in 2 h"))"
  exit 0
fi

# --- the driver ---------------------------------------------------------------------------------------------------
ssh-keygen -q -t ed25519 -N "" -f "$work/ssh/client" -C mmx-driver
base="http://$peer:$http_port/$token"
t0=$(ms)
for i in $(seq 1 2400); do
  curl -fsS -m 5 -X PUT --data-binary @"$work/ssh/client.pub" "$base/client.pub" >/dev/null 2>&1 && break
  sleep 1
done
for i in $(seq 1 600); do curl -fsS -m 5 -o "$work/info.json" "$base/info.json" 2>/dev/null && break; sleep 1; done
[[ -s "$work/info.json" ]] || { say "FAIL rig: the target at $peer never got ready"; exit 3; }
say "target ready after $(( $(ms) - t0 )) ms"
eval "$(python3 -c '
import json,shlex,sys
i=json.load(open(sys.argv[1]))
for k in ("user","ssh_port","ws_port","home","acpmux","hostkey"): print("t_%s=%s" % (k, shlex.quote(str(i[k]))))' "$work/info.json")"
echo "[$peer]:$t_ssh_port $t_hostkey" >"$work/ssh/known_hosts"
cat >"$work/ssh/config" <<EOF
Host mmxb
  HostName $peer
  Port $t_ssh_port
  User $t_user
  IdentityFile $work/ssh/client
  IdentitiesOnly yes
  UserKnownHostsFile $work/ssh/known_hosts
  StrictHostKeyChecking yes
  BatchMode yes
  ConnectTimeout 10
  ServerAliveInterval 15
EOF
# acpmux runs `ssh` from PATH; OpenSSH reads ~/.ssh from the passwd home, not $HOME, so the wrappers name the config.
for tool in ssh scp; do
  printf '#!/bin/sh\nexec /usr/bin/%s -F %s "$@"\n' "$tool" "$work/ssh/config" >"$work/bin/$tool"; chmod 755 "$work/bin/$tool"
done
perl -e '$t=shift; defined($p=fork) or die qq(fork $!); if(!$p){setpgrp; exec @ARGV or die qq(exec $ARGV[0]: $!)} $SIG{$_}=sub{kill KILL=>-$p,$p; exit 142} for qw(ALRM INT TERM HUP); alarm $t; waitpid $p,0; exit($?&127 ? 128+($?&127) : $?>>8)' 30 ssh mmxb 'echo ok' >/dev/null 2>"$work/ssh-first.err" \
  || { say "FAIL rig: ssh to the target: $(tail -n 2 "$work/ssh-first.err")"; exit 3; }
write_config "{\"mac-b\": {\"url\": \"ssh://$t_user@mmxb:$t_ws_port\"}}"
export ACPMUX_MOVE_PEERS="{\"$t_user@mmxb\": {\"binary\": \"$t_acpmux\", \"acpmux_home\": \"$t_home/.acpmux\"}}"
start_daemon || exit 3
# The peer link up before the first lap: a move waits for this Mac to list the chat on the target, up to 5 s,
# and only a connected link lists it (session_move.rs await_arrival); an idle one is dialed only on use.
t0=$(ms) link=""
for i in $(seq 1 60); do
  link="$(perl -e '$t=shift; defined($p=fork) or die qq(fork $!); if(!$p){setpgrp; exec @ARGV or die qq(exec $ARGV[0]: $!)} $SIG{$_}=sub{kill KILL=>-$p,$p; exit 142} for qw(ALRM INT TERM HUP); alarm $t; waitpid $p,0; exit($?&127 ? 128+($?&127) : $?>>8)' 10 "$cli" --json machine ls 2>"$work/machine-ls.err" | python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
except ValueError:
    sys.exit()
rows = d.get("machines") or d.get("peers") or d.get("rows") or (d if isinstance(d, list) else [])
for r in rows:
    if isinstance(r, dict) and r.get("name") == "mac-b":
        print(r.get("link") or r.get("state") or r.get("status") or json.dumps(r)[:200])
')"
  case "$link" in connected|idle|offline|authFailed|updateRequired) break ;; esac
  perl -e 'select(undef,undef,undef,0.5)'
done
"$cli" --json machine ls >"$out/machine-ls.json" 2>&1
say "peer link mac-b: ${link:-not listed} after $(( $(ms) - t0 )) ms"
status=0
python3 -I scripts/measure/mac-move-matrix.py laps --cli "$cli" --peer mac-b --ssh mmxb --target-home "$t_home" \
  --home "$HOME" --harness "$harness" --laps "$laps" --out "$out" --client "$client" --role "$role" 2>&1 | tee -a "$out/run.log"
status=${PIPESTATUS[0]}
curl -fsS -m 10 -X PUT --data-binary done "$base/done" >/dev/null 2>&1 || true
if [[ "$role" == solo ]]; then wait "${pids[0]}" 2>/dev/null; fi
exit "$status"
