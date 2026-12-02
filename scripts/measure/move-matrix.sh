#!/usr/bin/env bash
# The session move matrix: `acpmux session move` to another machine and back, over folder shapes.
#   scripts/measure/move-matrix.sh [set=cheap|all] [shapes=a,b] [runs=N] [acpmux=PATH] [keep=1]
# Linux only (bubblewrap, sshd, git). Two sandboxed home folders stand in for the Mac and the Cloud
# machine, a private sshd joins them, and a private `git daemon` is the owner/name origin: no
# network, no account, no credential. The agent is a stand-in that answers where it runs, so a
# cell is about the folder and the move, not a model. Builds acpmux at this checkout unless
# acpmux=PATH names one.
#   set=cheap (default): the small shapes, one run each (about a minute): pull requests.
#   set=all: plus the big ones (1 GB repository, 2 GB plain folder, 20k small files), 3 runs: daily.
# Output: MOVE-MATRIX lines, one per run (scripts/measure/move_matrix/matrix.py says what each
# field is); exit 1 when a cell differs from scripts/measure/move_matrix/expected.json.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd); repo=$(cd "$here/../.." && pwd)
set_=cheap; shapes=""; runs=""; acpmux=""; keep=""
for arg in "$@"; do
  case "$arg" in
    set=*) set_=${arg#set=} ;; shapes=*) shapes=${arg#shapes=} ;; runs=*) runs=${arg#runs=} ;;
    acpmux=*) acpmux=${arg#acpmux=} ;; keep=*) keep=${arg#keep=} ;;
    *) echo "move-matrix: unknown argument $arg" >&2; exit 2 ;;
  esac
done
cheap=gh_clean,gh_main,gh_dirty,nonslug,no_origin,plain,over_bound_plain,worktree,nested,mono_sub,symlink_plain,symlink_git
case "$set_" in
  cheap) : "${shapes:=$cheap}" "${runs:=1}" ;;
  all) : "${shapes:=$cheap,lfs,small_many_plain,nodemod_plain,big_git,big_plain}" "${runs:=3}" ;;
  *) echo "move-matrix: set is cheap or all" >&2; exit 2 ;;
esac
for tool in bwrap git python3 ssh-keygen; do
  command -v "$tool" >/dev/null || { echo "MOVE-MATRIX-RIG no $tool on this machine" >&2; exit 3; }
done
sshd=$(command -v sshd || echo /usr/sbin/sshd)
[ -x "$sshd" ] || { echo "MOVE-MATRIX-RIG no sshd on this machine" >&2; exit 3; }
if [ -z "$acpmux" ]; then
  (cd "$repo/cmux-tui" && cargo build --locked -p acpmux >&2)
  acpmux=${CARGO_TARGET_DIR:-$repo/cmux-tui/target}/debug/acpmux
fi
[ -x "$acpmux" ] || { echo "MOVE-MATRIX-RIG no acpmux at $acpmux" >&2; exit 3; }

R=$(mktemp -d "${TMPDIR:-/tmp}/move-matrix.XXXXXX"); export MM_ROOT=$R MM_TOOLS=$R/tools
real_home=$(getent passwd "$(id -un)" | cut -d: -f6)
free_port() { python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])'; }
ssh_port=$(free_port); MM_GIT_PORT=$(free_port); export MM_GIT_PORT
pids=()
finish() {
  status=$?
  for which in mac cloud; do "$MM_TOOLS/sb" "$which" acpmux daemon stop >/dev/null 2>&1 || true; done
  for pid in "${pids[@]:-}"; do [ -n "$pid" ] && kill -- "-$pid" 2>/dev/null || true; done
  if [ -n "$keep" ]; then echo "MOVE-MATRIX-KEPT $R" >&2; else rm -rf "$R"; fi
  exit "$status"
}
trap finish EXIT
mkdir -p "$R"/{mac-home,cloud-home,tools,git,logs}; chmod 700 "$R"/mac-home "$R"/cloud-home
cp "$here"/move_matrix/{sb,fixture.sh,snap.py,echo-agent} "$R/tools/"; chmod +x "$R"/tools/*
for home in mac cloud; do
  H=$R/$home-home; inside=$real_home; [ "$home" = mac ] && inside=/Users/tester
  mkdir -p "$H/.local/bin" "$H/.ssh" "$H/.acpmux" "$H/.config/cmux/harnesses"; chmod 700 "$H/.ssh" "$H/.acpmux"
  cp "$acpmux" "$H/.local/bin/acpmux"; cp "$here/move_matrix/echo-agent" "$H/.local/bin/mm-echo-agent"
  chmod +x "$H/.local/bin/"*
  printf 'schema = 1\nid = "mmecho"\nname = "Move matrix stand-in"\nprotocol = "acp"\ncommand = "%s/.local/bin/acpmux"\nargs = ["cli-agent", "--", "%s/.local/bin/mm-echo-agent"]\nno_model = true\n' \
    "$inside" "$inside" > "$H/.config/cmux/harnesses/mmecho.toml"
  chmod 600 "$H/.config/cmux/harnesses/mmecho.toml"
  git config --file "$H/.gitconfig" user.name "Move Matrix"; git config --file "$H/.gitconfig" user.email mm@example.invalid
done
ssh-keygen -q -t ed25519 -N '' -f "$R/mac-home/.ssh/id_ed25519" -C move-matrix
ssh-keygen -q -t ed25519 -N '' -f "$R/cloud-home/.ssh/hostkey"
cp "$R/mac-home/.ssh/id_ed25519.pub" "$R/cloud-home/.ssh/authorized_keys"; chmod 600 "$R/cloud-home/.ssh/authorized_keys"
printf 'Port %s\nListenAddress 127.0.0.1\nHostKey %s/.ssh/hostkey\nPidFile %s/.ssh/sshd.pid\nAuthorizedKeysFile %s/.ssh/authorized_keys\nPasswordAuthentication no\nUsePAM no\nStrictModes no\nAllowStreamLocalForwarding yes\nAllowTcpForwarding yes\n' \
  "$ssh_port" "$real_home" "$real_home" "$real_home" > "$R/cloud-home/.ssh/sshd_config"
printf 'Host mmcloud\n  HostName 127.0.0.1\n  Port %s\n  User %s\n  IdentityFile ~/.ssh/id_ed25519\n  IdentitiesOnly yes\n  StrictHostKeyChecking no\n  UserKnownHostsFile /dev/null\n  LogLevel ERROR\n' \
  "$ssh_port" "$(id -un)" > "$R/mac-home/.ssh/config"; chmod 600 "$R/mac-home/.ssh/config"
background() { MM_KEEP=1 setsid "$@" & pids+=("$!"); }
background "$MM_TOOLS/sb" cloud "$sshd" -D -e -f "$real_home/.ssh/sshd_config" >"$R/logs/sshd.log" 2>&1
background "$MM_TOOLS/sb" mac git daemon --base-path=/srv/git --export-all --enable=receive-pack --reuseaddr \
  --listen=127.0.0.1 --port="$MM_GIT_PORT" /srv/git >"$R/logs/git-daemon.log" 2>&1
for which in cloud mac; do background "$MM_TOOLS/sb" "$which" acpmux daemon >"$R/logs/daemon-$which.log" 2>&1; done
up() { "$MM_TOOLS/sb" "$1" acpmux daemon status --json 2>/dev/null | grep -q '"pid":'; }
for _ in $(seq 1 60); do up cloud && up mac && break; sleep 0.5; done
up cloud && up mac || { echo "MOVE-MATRIX-RIG a daemon did not start" >&2; tail -n 5 "$R"/logs/daemon-*.log >&2; exit 3; }
cloud_port=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["websocket"]["listen"].rsplit(":",1)[1])' "$R/cloud-home/.acpmux/config.json")
"$MM_TOOLS/sb" mac acpmux machine add cloud "ssh://mmcloud:$cloud_port" >&2
"$MM_TOOLS/sb" mac ssh mmcloud true || { echo "MOVE-MATRIX-RIG the rig's ssh does not log in" >&2; tail -n 5 "$R/logs/sshd.log" >&2; exit 3; }
out=${MOVE_MATRIX_OUT:-$repo/.build/move-matrix}; mkdir -p "$out"; : > "$out/cells.jsonl"
python3 "$here/move_matrix/matrix.py" --shapes "$shapes" --runs "$runs" \
  --expected "$here/move_matrix/expected.json" --out "$out/cells.jsonl"
