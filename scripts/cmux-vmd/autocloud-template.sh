#!/usr/bin/env bash
# autocloud-template.sh: bake the `autocloud` template that cmux-vmd's own-host Cloud machines restore from.
#
# Run it on a cmux-vmd host (root via sudo, curl, jq), with the daemon listening:
#   bash scripts/cmux-vmd/autocloud-template.sh            # or: ssh HOST 'bash -s' < scripts/cmux-vmd/autocloud-template.sh
# Env: VMD (http://127.0.0.1:7070), TOKEN_FILE (/etc/cmux-vmd/token), IMAGE (autocloud), VCPUS (2), MEM_MIB (4096),
#      TEMPLATES (the names the snapshot is set as; default "autocloud autocloud@2x4096"),
#      LOCK (images/cmux-vm/inputs.lock.json beside this script; set it when the script comes on stdin).
#
# It boots one machine from the image, makes it hold what cmux-host's first bind needs (`bind_now` in
# cmux-tui/crates/cmux-host/src/cloud/role.rs), checks each of those steps in the guest, snapshots it and points
# the templates at the snapshot. The regular Cloud image bake (web/scripts/cmux-vm-image/bake.ts) does the same
# work for the other providers; this is its cmux-vmd counterpart, one step per bind_now step:
#   install key  /var/lib/cmux writable, no per-machine file baked in (bake.ts PER_MACHINE_FILES)
#   wg key       `wg genkey | wg pubkey` (wireguard-tools, pinned as images/cmux-vm/inputs.lock.json pins it)
#   daemon info  /etc/cmux/daemon-socket and /etc/cmux/daemon.json, recorded from the running daemon the way
#                bake.ts recordDaemonInfo does (wire.rs DAEMON_SOCKET_FILE, DAEMON_INFO_FILE)
#   JsonPoster   a CA bundle and HTTPS egress
#   Noise key    the session host runs with no identity on disk and no /etc/cmux/daemon-layout: each clone's
#                session host mints its own at bind (bake.ts parkCommand and snapshotReadyCommand)
#   updater      /opt/cmux/current/bin/cmux resolves (before_first_bind adopts from it)
# First, the guest's cmux-tui is moved to the lock's pin (a new store profile generation): the image keeps whatever
# cmux-tui it was built with, and a template baked from it keeps that one too.
# Any failed check stops the bake before the snapshot, and the machine is deleted. Then one clone is forked from
# the snapshot and checked (cmux-host up, wg, daemon info, its clock set on restore) before the templates point
# at it; a clone that fails deletes the snapshot.
# Prints one JSON line at the end: {machine, snapshot, templates, checks, fork_checks, timing}.
set -euo pipefail

VMD="${VMD:-http://127.0.0.1:7070}"
TOKEN_FILE="${TOKEN_FILE:-/etc/cmux-vmd/token}"
IMAGE="${IMAGE:-autocloud}"
VCPUS="${VCPUS:-2}"
MEM_MIB="${MEM_MIB:-4096}"
# The chat start size's disk (cloud-journey.ts CHAT_START_SIZE disk_mb / 1024; same test keeps them equal). cmux-vmd
# copies each machine's disk from the template, so the template's disk is every clone's.
DISK_GIB="${DISK_GIB:-20}"
IMAGE_DIR="${IMAGE_DIR:-/var/lib/cmux-vmd/images/$IMAGE}"
TEMPLATES="${TEMPLATES:-autocloud autocloud@2x4096}"
LOCK="${LOCK:-$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" 2>/dev/null && pwd)/../../images/cmux-vm/inputs.lock.json}"
# images/cmux-vm/inputs.lock.json basePackages."wireguard-tools" (tests/test_cmux_vmd_autocloud_template.py keeps them equal).
WG_TOOLS_VERSION="1.0.20210914-1ubuntu4"
# bake.ts PER_MACHINE_FILES: a snapshot holding one gives it to every clone (same test keeps the lists equal).
PER_MACHINE_FILES="/var/lib/cmux/bind.json /var/lib/cmux/bound.json /var/lib/cmux/install/key.json /var/lib/cmux/install/identity.json /var/lib/cmux/wg/key.json /var/lib/cmux/carrier.json /run/cmux/carrier-grant.json /etc/cmux/daemon-instance-id"
HOST_CLI="/opt/cmux/current/bin/cmux host"
# bake.ts parkCommand's rm list (same test keeps them equal); $CMUX_TUI_HOME is the daemon's home.
PARK_PATHS='"$CMUX_TUI_HOME/.local/state/cmux-tui" "$CMUX_TUI_HOME/.local/state/cmux" /etc/cmux/daemon-instance-id /etc/cmux/first-terminal.json /etc/cmux/daemon-layout /tmp/cmux-tui-websocket-smoke'

test -r "$LOCK" || { echo "no image lock at $LOCK: set LOCK=path/to/images/cmux-vm/inputs.lock.json" >&2; exit 1; }
# One "url sha256 size fileName" line per program, from the lock (bake.ts cmuxTuiSourceFromLock reads the same two).
pins="$(jq -er '.programs[] | select(.name == "cmux-tui" or .name == "cmux-tui-hook") | "\(.name) \(.url) \(.sha256) \(.size) \(.fileName) \(.version)"' "$LOCK")"
[ "$(printf '%s\n' "$pins" | wc -l)" = 2 ] || { echo "the lock has no cmux-tui and cmux-tui-hook pins" >&2; exit 1; }
TUI_COMMIT="$(printf '%s\n' "$pins" | awk '$1 == "cmux-tui" {print $6}')"
TUI_SHA="$(printf '%s\n' "$pins" | awk '$1 == "cmux-tui" {print $3}')"

TOKEN="$(sudo cat "$TOKEN_FILE")"
api() { curl -sS -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' "$@"; }
# guest ID COMMAND [TIMEOUT_MS]: run COMMAND as root in the guest; prints stdout+stderr, returns its exit code.
guest() {
  local r
  r="$(api -X POST "$VMD/v1/vms/$1/exec" -d "$(jq -n --arg c "$2" --argjson t "${3:-60000}" '{command:$c, timeout_ms:$t}')")"
  printf '%s' "$r" | jq -r '((.stdout_b64 // "")|@base64d) + ((.stderr_b64 // "")|@base64d)'
  return "$(printf '%s' "$r" | jq -r '.exit_code // .code // 1')"
}
now_ms() { date +%s%3N; }

for _ in $(seq 30); do curl -sf "$VMD/healthz" >/dev/null && break; sleep 1; done
curl -sf "$VMD/healthz" >/dev/null || { echo "cmux-vmd does not answer at $VMD" >&2; exit 1; }

# Grow the image's root disk to DISK_GIB, offline (sparse; a machine already made from it keeps its own copy).
want=$(( DISK_GIB * 1024 * 1024 * 1024 ))
have=$(sudo stat -c %s "$IMAGE_DIR/rootfs.ext4")
if [ "$have" -lt "$want" ]; then
  sudo truncate -s "$want" "$IMAGE_DIR/rootfs.ext4"
  sudo e2fsck -pf "$IMAGE_DIR/rootfs.ext4" >/dev/null
  sudo resize2fs "$IMAGE_DIR/rootfs.ext4" >/dev/null 2>&1
fi

t0=$(now_ms)
created="$(api -X POST "$VMD/v1/machines" -d "$(jq -n --arg i "$IMAGE" --argjson c "$VCPUS" --argjson m "$MEM_MIB" \
  '{name:"autocloud-template", image:$i, vcpus:$c, mem_mib:$m, egress:{mode:"internet"}}')")"
id="$(printf '%s' "$created" | jq -r '.machine.id // empty')"
[ -n "$id" ] || { echo "create refused: $(printf '%s' "$created" | jq -c '.error // .')" >&2; exit 1; }
create_ms=$(( $(now_ms) - t0 ))
snapshotted=""
cleanup() { [ -n "$snapshotted" ] || api -X DELETE "$VMD/v1/machines/$id" >/dev/null || true; }
trap cleanup EXIT

state=""
for _ in $(seq 90); do
  state="$(guest "$id" 'systemctl is-system-running' 2>/dev/null || true)"
  case "$state" in running*|degraded*) break ;; esac
  sleep 2
done
case "$state" in running*|degraded*) ;; *) echo "guest never came up (systemd: ${state:-no answer})" >&2; exit 1 ;; esac
boot_ms=$(( $(now_ms) - t0 - create_ms ))

# cmux-tui at the lock's pin: each program into /opt/cmux/store/<sha256>/ (sha256 and size checked, a capped run's
# partial download resumed), then a new profile generation that keeps every other link and swaps `current` with
# one rename, as lock.ts programInstallCommand and profileCommand do. The restart below picks it up.
for attempt in 1 2 3 4; do
  refresh="$(guest "$id" "$(cat <<EOF
set -e
mkdir -p /tmp/cmux-dl /opt/cmux/store /opt/cmux/profiles
printf '%s\n' '$pins' | while read -r name url sha size file version; do
  entry=/opt/cmux/store/\$sha
  test -x "\$entry/\$file" && continue
  dl=/tmp/cmux-dl/\$sha
  test "\$(stat -c %s \$dl 2>/dev/null)" = "\$size" || curl -fsSL --retry 3 -C - -o \$dl "\$url"
  printf '%s  %s\n' \$sha \$dl | sha256sum -c --quiet - || { rm -f \$dl; exit 1; }
  rm -rf \$entry.partial && mkdir -p \$entry.partial && install -m 0755 \$dl \$entry.partial/\$file
  chmod -R a-w \$entry.partial && rm -rf \$entry && mv \$entry.partial \$entry && rm -f \$dl
done
tui=/opt/cmux/store/$TUI_SHA/cmux-tui
hook=/opt/cmux/store/\$(printf '%s\n' '$pins' | awk '\$1 == "cmux-tui-hook" {print \$3}')/cmux-tui-hook
gen=\$(( \$(ls /opt/cmux/profiles | grep -E '^[0-9]+\$' | sort -n | tail -n 1) + 1 ))
mkdir -p /opt/cmux/profiles/\$gen/bin
for f in /opt/cmux/current/bin/*; do
  n=\$(basename "\$f")
  case "\$n" in cmux-tui|cmux|acpmux) ln -s \$tui /opt/cmux/profiles/\$gen/bin/\$n ;; cmux-tui-hook) ln -s \$hook /opt/cmux/profiles/\$gen/bin/\$n ;; *) cp -P "\$f" /opt/cmux/profiles/\$gen/bin/ ;; esac
done
for n in cmux-tui cmux acpmux; do test -e /opt/cmux/profiles/\$gen/bin/\$n || ln -s \$tui /opt/cmux/profiles/\$gen/bin/\$n; done
test -e /opt/cmux/profiles/\$gen/bin/cmux-tui-hook || ln -s \$hook /opt/cmux/profiles/\$gen/bin/cmux-tui-hook
ln -sfn profiles/\$gen /opt/cmux/.current-new && mv -T /opt/cmux/.current-new /opt/cmux/current
chown -R root:root /opt/cmux
mkdir -p /etc/cmux && printf '%s %s\n' $TUI_SHA $TUI_COMMIT > /etc/cmux/cmux-tui-pin
test "\$(readlink -f /opt/cmux/current/bin/cmux-tui)" = "\$tui" && /opt/cmux/current/bin/cmux-tui --version
EOF
)" 300000)" && break
  echo "cmux-tui refresh run $attempt: ${refresh: -300}" >&2
  [ "$attempt" = 4 ] && { echo "could not move the guest's cmux-tui to $TUI_COMMIT" >&2; exit 1; }
done
echo "cmux-tui $TUI_COMMIT: $refresh" >&2

# /etc/cmux as the regular image has it: root's, not group or world writable (cmux-host refuses to trust it otherwise).
guest "$id" 'chmod 755 /etc/cmux && chmod go-w /etc/cmux/* && systemctl restart cmux-host' >/dev/null

# wg key: wireguard-tools at the regular image's pinned version.
guest "$id" "command -v wg >/dev/null || { export DEBIAN_FRONTEND=noninteractive; apt-get update -qq >/dev/null && apt-get install -y -qq --no-install-recommends wireguard-tools=$WG_TOOLS_VERSION >/dev/null; }; dpkg-query -W -f='\${Version}\n' wireguard-tools" 300000

# daemon info: the running daemon's control socket (found by ss, as bake.ts does) and its identify answer.
daemon_info="$(guest "$id" "$(cat <<EOF
set -e
for i in \$(seq 1 60); do
  sock="\$(ss -Hxlp | awk '/"cmux-tui"/ {for (i = 1; i <= NF; i++) if (\$i ~ /\\/cloud\\.sock\$/) print \$i}' | head -1)"
  [ -n "\$sock" ] && break; sleep 1
done
test -n "\$sock"
printf '%s\n' "\$sock" > /etc/cmux/daemon-socket
$HOST_CLI cloud daemon-info > /etc/cmux/daemon.json.tmp
mv /etc/cmux/daemon.json.tmp /etc/cmux/daemon.json
chmod 0644 /etc/cmux/daemon.json /etc/cmux/daemon-socket
cat /etc/cmux/daemon.json
EOF
)" 90000)"
printf '%s' "$daemon_info" | jq -e '(.version // "unknown" | startswith("unknown") | not) and ((.capabilities // []) | index("vm-agent-v1") and index("loopback-forward-v1"))' >/dev/null \
  || { echo "daemon.json is not a real identify answer: ${daemon_info:0:300}" >&2; exit 1; }

# Park the daemon the way bake.ts parkCommand does: terminal hosts gone, its state and per-machine files wiped,
# the daemon itself left running (a clone resumes with it up and mints its identity at bind).
guest "$id" "$(cat <<EOF
set -e
if id -u cmux >/dev/null 2>&1 && test -w /home/cmux; then CMUX_TUI_HOME=/home/cmux; else CMUX_TUI_HOME=/root; fi
pkill -KILL -f '[_]_terminal-host' || true
for i in \$(seq 1 50); do pgrep -f '[_]_terminal-host' >/dev/null || break; sleep 0.1; done
! pgrep -f '[_]_terminal-host' >/dev/null
rm -rf $PARK_PATHS $PER_MACHINE_FILES
mkdir -p /run/cmux && find /run/cmux -mindepth 1 -delete
systemctl is-active cmux-host >/dev/null
EOF
)" 60000 >/dev/null || { echo "daemon park failed" >&2; exit 1; }

# Every bind_now step, in the guest. One line per step: `ok STEP` or `FAIL STEP: why`.
checks="$(guest "$id" "$(cat <<EOF
fail=0
step() { if eval "\$2" >/dev/null 2>&1; then echo "ok \$1"; else echo "FAIL \$1: \$3"; fail=1; fi; }
held=""; for f in $PER_MACHINE_FILES; do [ -e "\$f" ] && held="\$held \$f"; done
step install-key 'mkdir -p /var/lib/cmux && test -w /var/lib/cmux && test -z "\$held"' "per-machine files baked in:\$held"
step wg-key 'test -n "\$(wg genkey | wg pubkey)"' "wg genkey | wg pubkey failed (wireguard-tools)"
step daemon-socket 'test -S "\$(head -n 1 /etc/cmux/daemon-socket)"' "/etc/cmux/daemon-socket names no socket"
step daemon-json 'python3 -c "import json; d=json.load(open(\"/etc/cmux/daemon.json\")); assert d[\"version\"] and d[\"capabilities\"]"' "/etc/cmux/daemon.json unreadable"
step json-poster 'test -s /etc/ssl/certs/ca-certificates.crt && curl -sS -m 10 -o /dev/null https://example.com' "no CA bundle or no HTTPS egress"
# Noise key (role.rs daemon_noise_key reads /etc/cmux/daemon-layout, then the identity under that home): in the
# snapshot neither exists, as in the regular image; the clone's session host writes both when it binds.
ids="\$(find /root/.local/state/cmux /home/cmux/.local/state/cmux -name identity.json 2>/dev/null)"
step noise-key '! test -e /etc/cmux/daemon-layout && test -z "\$ids" && test -S "\$(head -n 1 /etc/cmux/daemon-socket)"' "a session identity or layout marker is baked in (\$ids), or the session host is down"
step disk 'test \$(( \$(df -B1 --output=size / | tail -n 1) / 1073741824 )) -ge $(( DISK_GIB - 1 ))' "the root disk is under ${DISK_GIB} GiB"
step cmux-tui-pin 'test "\$(readlink -f /opt/cmux/current/bin/cmux-tui)" = /opt/cmux/store/$TUI_SHA/cmux-tui' "/opt/cmux/current/bin/cmux-tui is not the lock's $TUI_COMMIT"
step updater '$HOST_CLI --help' "/opt/cmux/current/bin/cmux does not run"
# The chat harnesses: acpmux lists claude only when \`which\` finds it on the PATH of the cmux-host service that runs
# it (acpmux config/discover.rs). Run 46373502116: a clone's acpmux knew only unii.
step harness-store 'test -x /opt/cmux/current/bin/claude && test -x /opt/cmux/current/bin/codex' "claude or codex is not in /opt/cmux/current/bin"
step harness-path 'systemctl show cmux-host -p Environment | grep -q "/opt/cmux/current/bin"' "cmux-host.service has no /opt/cmux/current/bin on its PATH"
step clock 'test \$(( \$(date +%s) - $(date +%s) )) -le 30 && test \$(( $(date +%s) - \$(date +%s) )) -le 30' "guest clock is more than 30 s off the host's"
exit \$fail
EOF
)" 60000)" || { printf '%s\n' "$checks" >&2; echo "a bind step would fail on this image; no snapshot taken" >&2; exit 1; }
printf '%s\n' "$checks" >&2

guest "$id" 'sync' >/dev/null
t1=$(now_ms)
snap="$(api -X POST "$VMD/v1/machines/$id/snapshot" -d '{}')"
sid="$(printf '%s' "$snap" | jq -r '.snapshot.id // empty')"
[ -n "$sid" ] || { echo "snapshot refused: $(printf '%s' "$snap" | jq -c '.error // .')" >&2; exit 1; }
snapshotted=1
snapshot_ms=$(( $(now_ms) - t1 ))

# One clone from the snapshot, checked the way its first bind will use it. cmux-vmd sets the guest clock on
# restore (its set_clock op); a guest agent too old to answer leaves the clock where the snapshot stopped it.
t2=$(now_ms)
forked="$(api -X POST "$VMD/v1/snapshots/$sid/fork" -d '{"name":"autocloud-template-fork","egress":{"mode":"internet"}}')"
fid="$(printf '%s' "$forked" | jq -r '.machine.id // empty')"
fork_ok=""
drop_fork() { [ -z "$fid" ] || api -X DELETE "$VMD/v1/machines/$fid" >/dev/null || true; }
drop_snapshot() { [ -n "$fork_ok" ] || api -X DELETE "$VMD/v1/snapshots/$sid" >/dev/null || true; }
trap 'drop_fork; drop_snapshot; cleanup' EXIT
[ -n "$fid" ] || { echo "fork refused: $(printf '%s' "$forked" | jq -c '.error // .')" >&2; exit 1; }
fork_ms=$(( $(now_ms) - t2 ))
fork_restore_ms="$(printf '%s' "$forked" | jq -c '.timing // {}')"
fork_checks="$(guest "$fid" "$(cat <<EOF
fail=0
step() { if eval "\$2" >/dev/null 2>&1; then echo "ok \$1"; else echo "FAIL \$1: \$3"; fail=1; fi; }
step fork-clock 'test \$(( \$(date +%s) - $(date +%s) )) -le 30 && test \$(( $(date +%s) - \$(date +%s) )) -le 30' "clone clock is more than 30 s off the host's (cmux-vmd set_clock on restore)"
step fork-cmux-host 'systemctl is-active cmux-host' "cmux-host is not running in the clone"
step fork-wg-key 'test -n "\$(wg genkey | wg pubkey)"' "no wg in the clone"
# What the chat does first: a Claude session in the clone's own acpmux. "unknown harness" means it lists no claude.
step fork-claude-harness 'out="\$(timeout 60 /opt/cmux/current/bin/cmux-tui acp new -d -m claude -n template-probe --cwd /tmp 2>&1)"; timeout 30 /opt/cmux/current/bin/cmux-tui acp kill template-probe >/dev/null 2>&1; ! printf "%s" "\$out" | grep -q "unknown harness"' "the clone's acpmux has no claude harness (unknown harness)"
step fork-disk 'test \$(( \$(df -B1 --output=size / | tail -n 1) / 1073741824 )) -ge $(( DISK_GIB - 1 ))' "the clone's root disk is under ${DISK_GIB} GiB"
# A restored clone's cmux-host reseeds and restarts its session host, so the socket is briefly gone: wait for it.
step fork-daemon-info 'for i in \$(seq 1 30); do test -S "\$(head -n 1 /etc/cmux/daemon-socket)" && break; sleep 1; done; test -S "\$(head -n 1 /etc/cmux/daemon-socket)" && test -s /etc/cmux/daemon.json' "the clone's daemon socket or daemon.json is missing"
exit \$fail
EOF
)" 60000)" || { printf '%s\n' "$fork_checks" >&2; echo "a clone of the snapshot would fail its bind; templates left as they were" >&2; exit 1; }
printf '%s\n' "$fork_checks" >&2
fork_ok=1
for t in $TEMPLATES; do
  api -X PUT "$VMD/v1/templates/$t" -d "$(jq -n --arg s "$sid" '{snapshot_id:$s}')" | jq -e '.error | not' >/dev/null \
    || { echo "template $t refused the snapshot" >&2; exit 1; }
done
jq -cn --arg m "$id" --arg s "$sid" --arg t "$TEMPLATES" --arg c "$checks" --arg fc "$fork_checks" \
  --argjson cr "$create_ms" --argjson b "$boot_ms" --argjson sn "$snapshot_ms" --argjson fk "$fork_ms" --argjson ft "$fork_restore_ms" \
  '{machine:$m, snapshot:$s, templates:($t|split(" ")), checks:($c|split("\n")|map(select(length>0))), fork_checks:($fc|split("\n")|map(select(length>0))), timing:{create_ms:$cr, boot_ms:$b, snapshot_ms:$sn, fork_ms:$fk, fork:$ft}}'
