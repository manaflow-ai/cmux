#!/usr/bin/env bash
# The stable tailnet node's move with real Cloud VMs as backends (stable-node-e2e.sh's ACPMUX mode,
# with backend-a and backend-b on two staging machines instead of two containers).
#
# On a throwaway tailnet nobody else is on, every local piece an unprivileged process of the runner user
# (no docker, no sudo, no tun device: the job runs pull request code with secrets, so its runner has none):
#   headscale   the pinned release binary (sqlite, MagicDNS test.cmux) on a free loopback port, reached from
#               the VMs through a public TCP relay, bore.pub or else Pinggy (raw TCP, so Tailscale's control upgrade passes;
#               the control protocol is Noise-encrypted end to end, so the relay sees no keys).
#               No embedded DERP: bore carries TCP only, so the nodes use Tailscale's public DERP map.
#   backends    two staging VMs (scripts/cmux-next/tailnet-move-vms.ts up), each a userspace tailscaled
#               joined as backend-a / backend-b and an echo on :7000 answering "A:" / "B:"
#   uplink      a userspace tailscaled (cmux-uplink) with a SOCKS5 server; socks_forward.py gives each
#               backend a loopback port through it, since the front dials backends with plain TCP
#   front       `acpmux daemon run` (built with --features tailnet), its embedded node `cmux`,
#               placement default -> backend A's loopback forward (backend A's tailnet IP:7000)
#   client      a userspace tailscaled whose SOCKS5 move_probe.py dials cmux.test.cmux:22 through
# Checks, with stable-node-e2e.sh's rows: reach (cmux:22 -> A), move A -> B under move_probe.py load,
# restart keeps the identity.
#
# Every node joins with its own single-use pre-auth key (1 h; ephemeral except the front, whose identity
# must survive its restart), files 0600 in a 0700 dir, masked in Actions logs. Cleanup deletes every node
# from headscale, runs `tailnet-move-vms.ts down` (logout, delete both VMs), stops only the processes this
# run started and removes its work dir. It never touches the host's tailscaled.
#
# Usage: stable-node-vm-move.sh ACPMUX_BINARY [CMUX_BINARY]
# env: CMUX_DOGFOOD_STACK_EMAIL, CMUX_DOGFOOD_STACK_PASSWORD, PRODUCT_TEAM (tailnet-move-vms.ts);
#      RUN (machine name part, default GITHUB_RUN_ID-GITHUB_RUN_ATTEMPT); OUT (rows file);
#      RELAY (bore|pinggy, default bore.pub then pinggy);
#      PROBE_S (default 20), MOVE_AT_S (default 8), INTERVAL_S (default 0.1); KEEP=1
set -euo pipefail

ACPMUX=$(readlink -f "${1:?usage: stable-node-vm-move.sh ACPMUX_BINARY [CMUX_BINARY]}")
# The cmux CLI (cmux-tui) mints VM B's key (`cmux vm tailnet mint-key --headscale-api`): the Mac's
# path, where only a single-use key ever reaches a VM and the admin credential stays home.
CMUX_CLI=${2:+$(readlink -f "$2")}
HERE=$(cd "$(dirname "$0")" && pwd)
REPO=$(cd "$HERE/../../../.." && pwd)
HEADSCALE_URL=https://github.com/juanfont/headscale/releases/download/v0.27.1/headscale_0.27.1_linux_amd64
HEADSCALE_SHA256=af2a232ff407c100f05980b4d8fceaafc7fdb2e8de5eba8e184a8bb029cb6c00
BORE_URL=https://github.com/ekzhang/bore/releases/download/v0.6.0/bore-v0.6.0-x86_64-unknown-linux-musl.tar.gz
BORE_SHA256=e484d1e3acba77169b773f31a5bfb34192d4b660f44a094a658a2522cd2270f7
PROBE_S=${PROBE_S:-20}
MOVE_AT_S=${MOVE_AT_S:-8}
INTERVAL_S=${INTERVAL_S:-0.1}
RUN=${RUN:-${GITHUB_RUN_ID:-local$(date +%s)}-${GITHUB_RUN_ATTEMPT:-1}}
RUN_ID="cmux-stable-node-vm-move-$(date +%s)-$$-$RANDOM"

for tool in curl jq python3 sha256sum tar bun; do
  command -v "$tool" >/dev/null 2>&1 || { echo "FAIL setup: $tool not on PATH" >&2; exit 2; }
done

# Short: headscale's and tailscaled's unix sockets live under it (108-byte sun_path).
WORK=$(mktemp -d /tmp/snvm.XXXXXX)
chmod 700 "$WORK"
mkdir -m 700 "$WORK/keys" "$WORK/bin" "$WORK/hs" "$WORK/front"
OUT=${OUT:-$WORK/rows.txt}
: >"$OUT"

FAILS=0
BORE_PID=""
VMS_UP=0
PIDS=()       # every long-lived process this run started (headscale, tailscaleds, forwarders)
FRONT_PID=""
log() { printf '[%s] %s\n' "$(date +%H:%M:%S)" "$*"; }
row() { printf '%s\n' "$*" | tee -a "$OUT"; }
result() { # result PASS|FAIL name detail
  row "$1 $2${3:+ - $3}"
  [[ $1 == PASS ]] || FAILS=$((FAILS + 1))
}
redact() { sed -E 's/(tskey|hskey)-[A-Za-z0-9_-]+/\1-REDACTED/g'; }

cleanup() {
  local rc=$?
  if [[ ${KEEP:-0} == 1 ]]; then
    log "KEEP=1: leaving run $RUN_ID (processes ${PIDS[*]} $FRONT_PID), work dir $WORK, VMs of run $RUN"
    return
  fi
  # Every node off the throwaway tailnet before the control server goes.
  if [[ -S $WORK/hs/headscale.sock ]]; then
    for id in $(hs nodes list -o json 2>/dev/null | jq -r '.[]?.id' || true); do
      hs nodes delete --identifier "$id" --force >/dev/null 2>&1 || true
    done
  fi
  if [[ $VMS_UP == 1 ]]; then
    (cd "$REPO" && bun scripts/cmux-next/tailnet-move-vms.ts down --run "$RUN") 2>&1 | redact || true
  fi
  stop_front
  local pid
  for pid in "${PIDS[@]}"; do kill "$pid" 2>/dev/null || true; done
  [[ -n $BORE_PID ]] && kill $BORE_PID 2>/dev/null || true
  for pid in "${PIDS[@]}"; do wait "$pid" 2>/dev/null || true; done
  [[ $OUT == "$WORK"/* ]] && cat "$OUT"
  rm -rf -- "$WORK"
  log "cleaned up run $RUN_ID"
  exit "$rc"
}
hs() { "$WORK/bin/headscale" -c "$WORK/hs/config.yaml" "$@"; }
stop_front() { # SIGTERM, then SIGKILL after 5 s (docker restart -t 5)
  [[ -n $FRONT_PID ]] || return 0
  kill "$FRONT_PID" 2>/dev/null || true
  local _
  for _ in $(seq 1 50); do kill -0 "$FRONT_PID" 2>/dev/null || break; sleep 0.1; done
  kill -9 "$FRONT_PID" 2>/dev/null || true
  wait "$FRONT_PID" 2>/dev/null || true
  FRONT_PID=""
}
free_port() { python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])'; }
trap cleanup EXIT
trap 'exit 130' INT TERM

# ---------------------------------------------------------------- binaries: headscale and tailscale, checksummed
curl -fsSL --retry 5 -o "$WORK/bin/headscale" "$HEADSCALE_URL"
echo "$HEADSCALE_SHA256  $WORK/bin/headscale" | sha256sum -c --quiet -
chmod 755 "$WORK/bin/headscale"
# The VMs install the same tarball (tailnet-move-vms.ts --tarball), so every node runs one release: the
# front's own, libtailscale's tailscale.com at cmux-tailnet's build.rs pin, never pkgs' latest. headscale
# (v0.27) gives every peer the asking node's capver, so a newer client (1.106.4, capver 152) took the 1.104.1
# front for a hybrid-handshake peer and sent it post-quantum handshakes it cannot read (run 48153649866:
# front "wg: Received message with unknown type", client "tx 20340 rx 0", TSMP ping timed out, socks code 1).
LIBTS_PIN=$(sed -n 's/^const PINNED: &str = "\([0-9a-f]\{40\}\)";$/\1/p' "$HERE/../../cmux-tailnet/build.rs")
[[ $LIBTS_PIN =~ ^[0-9a-f]{40}$ ]] || { result FAIL setup "no libtailscale pin in cmux-tailnet/build.rs"; exit 1; }
TS_VERSION=$(curl -fsSL --retry 5 "https://raw.githubusercontent.com/tailscale/libtailscale/$LIBTS_PIN/go.mod" \
  | awk '$1 == "tailscale.com" { sub(/^v/, "", $2); print $2 }')
[[ $TS_VERSION =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { result FAIL setup "no tailscale.com version in libtailscale $LIBTS_PIN go.mod"; exit 1; }
TARBALL="tailscale_${TS_VERSION}_amd64.tgz"
curl -fsSL --retry 5 -o "$WORK/bin/ts.tgz" "https://pkgs.tailscale.com/stable/$TARBALL"
TS_SHA=$(curl -fsSL --retry 5 "https://pkgs.tailscale.com/stable/$TARBALL.sha256")
echo "$TS_SHA  $WORK/bin/ts.tgz" | sha256sum -c --quiet -
tar -xzf "$WORK/bin/ts.tgz" -C "$WORK/bin" --strip-components=1 "${TARBALL%.tgz}/tailscaled" "${TARBALL%.tgz}/tailscale"
rm -f "$WORK/bin/ts.tgz"
HS_PORT=$(free_port)

# tsd NAME SOCKS_PORT: a userspace tailscaled, its own socket, state in memory, a random UDP port.
tsd() {
  local name=$1 socks=$2
  mkdir -m 700 "$WORK/ts-$name"
  "$WORK/bin/tailscaled" --tun=userspace-networking --state=mem: --statedir="$WORK/ts-$name" \
    --socket="$WORK/ts-$name/sock" --port=0 --socks5-server="127.0.0.1:$socks" \
    >"$WORK/ts-$name/log" 2>&1 &
  PIDS+=("$!")
  local _
  for _ in $(seq 1 40); do [[ -S $WORK/ts-$name/sock ]] && return 0; sleep 0.25; done
  tail -20 "$WORK/ts-$name/log" | redact
  result FAIL setup "tailscaled $name did not start"; exit 1
}
ts() { local name=$1; shift; "$WORK/bin/tailscale" --socket="$WORK/ts-$name/sock" "$@"; }

# ---------------------------------------------------------------- the control port, reachable from the VMs
# A public TCP relay to 127.0.0.1:$HS_PORT: bore.pub first, then Pinggy's free TCP tunnel (ssh -R on :443,
# 60 min per tunnel, longer than this job's relay use). Run 48022905930: bore.pub:7835 refused every dial
# (down since 12-01, ekzhang/bore#206), so one relay is a single point of failure. RELAY=bore|pinggy forces one.
mkdir -m 700 "$WORK/bore"
RELAY_HOST="" PORT=""
relay_bore() {
  curl -fsSL --retry 5 -o "$WORK/bore/bore.tgz" "$BORE_URL"
  echo "$BORE_SHA256  $WORK/bore/bore.tgz" | sha256sum -c --quiet -
  tar -xzf "$WORK/bore/bore.tgz" -C "$WORK/bore" bore
  "$WORK/bore/bore" local "$HS_PORT" --to bore.pub >"$WORK/bore/log" 2>&1 &
  BORE_PID=$!
  local _
  for _ in $(seq 1 30); do
    PORT=$(grep -oE 'listening at bore\.pub:[0-9]+' "$WORK/bore/log" | grep -oE '[0-9]+$' | head -1 || true)
    [[ -n $PORT ]] && break
    kill -0 "$BORE_PID" 2>/dev/null || break
    sleep 0.5
  done
  if [[ -z $PORT ]]; then
    kill "$BORE_PID" 2>/dev/null || true; BORE_PID=""
    log "bore.pub gave no port: $(tail -1 "$WORK/bore/log" 2>/dev/null)"
    return 1
  fi
  RELAY_HOST=bore.pub
  # Run 45621004035: the relay answered /health at 13:20 and refused the VMs' joins at 13:25 ("connection
  # refused" on bore.pub:$PORT), so the client's session had dropped. Keep it up: reconnect at once, asking
  # for the same port, and log each drop so a refusal in a later step names its cause.
  local first=$BORE_PID
  (
    trap 'kill "$child" 2>/dev/null; exit 0' TERM
    child=$first
    while :; do
      wait "$child" 2>/dev/null || true
      kill -0 "$child" 2>/dev/null && { sleep 2; continue; }
      echo "[$(date +%H:%M:%S)] bore session to bore.pub:$PORT dropped; reconnecting on the same port" >>"$WORK/bore/drops"
      "$WORK/bore/bore" local "$HS_PORT" --to bore.pub --port "$PORT" >>"$WORK/bore/log" 2>&1 &
      child=$!
      sleep 1
    done
  ) &
  BORE_PID="$! $first"
}
relay_pinggy() {
  command -v ssh >/dev/null 2>&1 || { log "pinggy: ssh not on PATH"; return 1; }
  # Anonymous (no key, no password): BatchMode keeps it from prompting; the known_hosts file is this run's.
  ssh -p 443 -T -o BatchMode=yes -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile="$WORK/bore/known_hosts" \
    -o ServerAliveInterval=15 -o ExitOnForwardFailure=yes -R "0:127.0.0.1:$HS_PORT" tcp@free.pinggy.io \
    </dev/null >"$WORK/bore/log" 2>&1 &
  BORE_PID=$!
  local _ url=""
  for _ in $(seq 1 40); do
    url=$(grep -oE 'tcp://[A-Za-z0-9.-]+:[0-9]+' "$WORK/bore/log" | head -1 || true)
    [[ -n $url ]] && break
    kill -0 "$BORE_PID" 2>/dev/null || break
    sleep 0.5
  done
  if [[ -z $url ]]; then
    kill "$BORE_PID" 2>/dev/null || true; BORE_PID=""
    log "pinggy gave no address: $(tail -1 "$WORK/bore/log" 2>/dev/null)"
    return 1
  fi
  url=${url#tcp://}
  RELAY_HOST=${url%:*} PORT=${url##*:}
}
# Pinggy sometimes hands out a server with only an IPv6 address (a name like `x-2607-5300-..--.run.
# pinggy-free.link`, no A record); the staging VMs have no IPv6 (run 48074646980: "no such host"). Take
# a server the VMs can resolve.
relay_pinggy_v4() {
  local try ip
  for try in 1 2 3 4 5; do
    relay_pinggy || return 1
    # Hand the VMs the address the runner resolved, not the name: run 48129449744 passed this check here and
    # then "no such host" on VM A (its resolver had no record for the fresh name), so tailscale up timed out.
    # A raw TCP relay needs no Host name; the control protocol does not bind to one.
    ip=$(getent ahostsv4 "$RELAY_HOST" 2>/dev/null | awk 'NR==1 {print $1}')
    [[ -n $ip ]] && { log "pinggy $RELAY_HOST -> $ip (the VMs dial the address)"; RELAY_HOST=$ip; return 0; }
    log "pinggy gave $RELAY_HOST, which has no IPv4 address; asking again ($try)"
    kill "$BORE_PID" 2>/dev/null || true; BORE_PID="" PORT="" RELAY_HOST=""
  done
  return 1
}
case ${RELAY:-auto} in
  bore) relay_bore || true ;;
  pinggy) relay_pinggy_v4 || true ;;
  *) relay_bore || relay_pinggy_v4 || true ;;
esac
[[ -n $PORT ]] || { cat "$WORK/bore/log"; result FAIL setup "no TCP relay gave a port (bore.pub, pinggy)"; exit 1; }
CONTROL="http://$RELAY_HOST:$PORT"
log "control URL $CONTROL (TCP relay to this runner's 127.0.0.1:$HS_PORT)"
control_up() { # control_up WHY: the relay still reaches headscale, else FAIL with its drop log
  local _
  for _ in $(seq 1 30); do curl -fsS -m 5 "$CONTROL/health" >/dev/null 2>&1 && return 0; sleep 1; done
  cat "$WORK/bore/drops" "$WORK/bore/log" 2>/dev/null | tail -20
  result FAIL setup "headscale not reachable through $CONTROL $1"; exit 1
}

# ---------------------------------------------------------------- headscale
cat >"$WORK/hs/config.yaml" <<EOF
server_url: $CONTROL
listen_addr: 127.0.0.1:$HS_PORT
metrics_listen_addr: 127.0.0.1:$(free_port)
grpc_listen_addr: 127.0.0.1:$(free_port)
grpc_allow_insecure: false
noise:
  private_key_path: $WORK/hs/noise_private.key
prefixes:
  v4: 100.64.0.0/10
  v6: fd7a:115c:a1e0::/48
  allocation: sequential
derp:
  server:
    enabled: false
  urls:
    - https://controlplane.tailscale.com/derpmap/default
  paths: []
  auto_update_enabled: false
  update_frequency: 24h
disable_check_updates: true
ephemeral_node_inactivity_timeout: 66s
database:
  type: sqlite
  sqlite:
    path: $WORK/hs/db.sqlite
    write_ahead_log: true
log:
  level: info
  format: text
policy:
  mode: file
  path: $WORK/hs/policy.json
dns:
  magic_dns: true
  base_domain: test.cmux
  override_local_dns: false
  nameservers:
    global: []
    split: {}
  search_domains: []
  extra_records: []
unix_socket: $WORK/hs/headscale.sock
unix_socket_permission: "0770"
logtail:
  enabled: false
randomize_client_port: false
EOF
cat >"$WORK/hs/policy.json" <<'EOF'
{ "acls": [{ "action": "accept", "src": ["*"], "dst": ["*:*"] }] }
EOF

log "run $RUN_ID (VMs: run $RUN): headscale $("$WORK/bin/headscale" version 2>/dev/null | head -1), $TARBALL"
hs serve >"$WORK/hs/log" 2>&1 &
PIDS+=("$!")
for _ in $(seq 1 60); do
  hs users list >/dev/null 2>&1 && break
  sleep 0.5
done
hs users list >/dev/null 2>&1 || { tail -30 "$WORK/hs/log"; result FAIL setup "headscale did not come up"; exit 1; }
for _ in $(seq 1 40); do
  curl -fsS -m 5 "$CONTROL/health" >/dev/null 2>&1 && break
  sleep 0.5
done
curl -fsS -m 5 "$CONTROL/health" >/dev/null || { cat "$WORK/bore/log"; result FAIL setup "headscale not reachable through $CONTROL"; exit 1; }
hs users create cmux >/dev/null
USER_ID=$(hs users list -o json | jq -r '.[] | select(.name=="cmux") | .id')
mint() { # mint NAME [--ephemeral]: one single-use key, 1 h, in keys/NAME (0600), masked
  local name=$1; shift
  ( umask 077
    hs preauthkeys create --user "$USER_ID" --expiration 1h "$@" -o json | jq -r .key >"$WORK/keys/$name" )
  [[ -s $WORK/keys/$name ]] || { result FAIL setup "could not mint the $name key"; exit 1; }
  [[ -n ${GITHUB_ACTIONS:-} ]] && echo "::add-mask::$(cat "$WORK/keys/$name")"
  return 0
}
for n in a uplink client; do mint "$n" --ephemeral; done
mint front
# VM B's key comes from cmux itself: a throwaway headscale API key goes to `cmux vm tailnet mint-key`
# on stdin, which asks headscale's API for one single-use ephemeral key (10 min) and writes it 0600.
# A staging VM can take ~10 min to answer, so the mint runs once B answers (tailnet-move-vms.ts
# --key-b-cmd), not here: minted before the boot, the key expired before `tailscale up` (run 45821728719).
MINTED_BY_CMUX=""
KEY_B_CMD=()
if [[ -n $CMUX_CLI ]]; then
  APIKEY=$(hs apikeys create --expiration 1h 2>/dev/null | tail -1)
  [[ -n ${GITHUB_ACTIONS:-} && -n $APIKEY ]] && echo "::add-mask::$APIKEY"
  (umask 077; printf '%s' "$APIKEY" >"$WORK/keys/headscale-api")
  unset APIKEY
  printf 'umask 077; exec %q --json vm tailnet mint-key --key-stdin --headscale-api --login-server http://127.0.0.1:%s --allow-http --headscale-user %q --ephemeral --out %q <%q >%q 2>%q\n' \
    "$CMUX_CLI" "$HS_PORT" "$USER_ID" "$WORK/keys/b" "$WORK/keys/headscale-api" "$WORK/mint.json" "$WORK/mint.err" >"$WORK/mint-b.sh"
  KEY_B_CMD=(--key-b-cmd "bash $(printf %q "$WORK/mint-b.sh")")
else
  mint b --ephemeral
fi
log "headscale up behind $CONTROL; user cmux id=$USER_ID; 5 single-use keys (front not ephemeral)"

# ---------------------------------------------------------------- backends: two staging VMs
control_up "before the VMs join"
VMS_UP=1
T0=$(date +%s.%N)
if (cd "$REPO" && bun scripts/cmux-next/tailnet-move-vms.ts up --run "$RUN" --login-server "$CONTROL" \
      --key-a "$WORK/keys/a" --key-b "$WORK/keys/b" --tarball "https://pkgs.tailscale.com/stable/$TARBALL" \
      "${KEY_B_CMD[@]}" --json "$WORK/vms.json") 2>&1 | redact; then :; fi
if [[ -n $CMUX_CLI ]]; then
  if [[ -s $WORK/keys/b && -s $WORK/mint.json ]]; then
    MODE=$(stat -c %a "$WORK/keys/b")
    MINTED_BY_CMUX=$(cat "$WORK/keys/b")
    result PASS mint "cmux vm tailnet mint-key wrote VM B's key once B answered ($MODE, $(jq -c '{reusable,ephemeral,expiresInSecs}' "$WORK/mint.json")) from a headscale API key; the API key stays on the runner"
  else
    { cat "$WORK/mint.err" "$WORK/mint.json"; } 2>/dev/null | redact || true
    result FAIL mint "cmux vm tailnet mint-key did not mint VM B's key"; exit 1
  fi
fi
if [[ ! -s $WORK/vms.json ]]; then
  cat "$WORK/bore/drops" 2>/dev/null || true
  result FAIL vms "two staging VMs did not come up on the tailnet"; exit 1
fi
IP_A=$(jq -r .a.ip "$WORK/vms.json")
IP_B=$(jq -r .b.ip "$WORK/vms.json")
if [[ -n $MINTED_BY_CMUX ]]; then
  # The one key cmux minted is spent: headscale lists it used, single-use, and B is on the tailnet. (It is
  # the newest key: headscale versions that list only a key's prefix still find it.) Headscale's JSON is
  # protobuf's, which leaves a false bool out, so a missing reusable or ephemeral reads as false.
  KEYROW=$(hs preauthkeys list --user "$USER_ID" -o json 2>/dev/null | jq -c --arg k "$MINTED_BY_CMUX" \
    '(map(select(.key == $k)) + [max_by(.id | tostring | tonumber)])[0]
     | {id, used: (.used // false), reusable: (.reusable // false), ephemeral: (.ephemeral // false)}')
  if [[ $(jq -r '.used == true and .reusable == false and .ephemeral == true' <<<"$KEYROW") == true ]]; then
    result PASS mint-used "VM B joined with the cmux-minted key; headscale lists it $KEYROW"
  else
    result FAIL mint-used "headscale lists the cmux-minted key as ${KEYROW:-missing}"
  fi
  unset MINTED_BY_CMUX
fi
result PASS vms "staging machines $(jq -r '.a.machine + " (A " + .a.ip + ") and " + .b.machine + " (B " + .b.ip + ")"' "$WORK/vms.json") joined in $(awk -v a="$T0" -v b="$(date +%s.%N)" 'BEGIN{printf "%.0f", b-a}')s"

# ---------------------------------------------------------------- uplink: the front's route to the VMs
UP_SOCKS=$(free_port)
tsd uplink "$UP_SOCKS"
if ! ts uplink up --login-server="$CONTROL" --auth-key="file:$WORK/keys/uplink" \
  --hostname=cmux-uplink --accept-dns=false --timeout=120s 2>&1 | redact; then
  tail -20 "$WORK/ts-uplink/log" | redact
  result FAIL uplink "tailscale up failed for the uplink"; exit 1
fi
# forward NAME IP: a loopback port to IP:7000 through the uplink's SOCKS5; prints the port.
forward() {
  local port
  port=$(free_port)
  python3 "$HERE/socks_forward.py" "$port" "$UP_SOCKS" "$2" 7000 >"$WORK/fwd-$1.log" 2>&1 &
  PIDS+=("$!")
  local _
  for _ in $(seq 1 40); do grep -q '^listening' "$WORK/fwd-$1.log" 2>/dev/null && break; sleep 0.1; done
  echo "$port"
}
ask() { # ask PORT: one "hi" to a backend's forward, its reply
  python3 - "$1" <<'PY' 2>/dev/null || true
import socket, sys
s = socket.create_connection(("127.0.0.1", int(sys.argv[1])), timeout=3)
s.sendall(b"hi")
s.settimeout(3)
print(s.recv(64).decode(errors="replace").strip())
PY
}
FWD_A=$(forward a "$IP_A")
FWD_B=$(forward b "$IP_B")
UPA=""
for _ in $(seq 1 120); do
  UPA=$(ask "$FWD_A")
  [[ $UPA == A:hi ]] && break
  sleep 0.5
done
if [[ $UPA == A:hi ]]; then
  result PASS uplink "the front's forward 127.0.0.1:$FWD_A reaches backend A at $IP_A:7000 over the tailnet"
else
  ts uplink status 2>&1 | tail -10 || true
  tail -20 "$WORK/ts-uplink/log" "$WORK/fwd-a.log" 2>&1 | redact || true
  result FAIL uplink "no answer from $IP_A:7000 ($UPA)"; exit 1
fi

# ---------------------------------------------------------------- front: acpmux, dialing the forwards
place() { # place JSON -> {"ok":true,"t":...}
  local out
  out=$(ACPMUX_HOME="$WORK/front/home" HOME="$WORK/front/user" "$ACPMUX" daemon placement "$1" 2>&1) \
    || { jq -nc --arg e "$out" '{ok:false,error:$e}'; return; }
  jq -c --argjson t "$(date +%s.%N)" '{ok: (.result == "placed" or .result == "removed"), t: $t, reply: .}' <<<"$out"
}
(umask 077; mkdir -p "$WORK/front/home/tailnet" "$WORK/front/user" && echo 1 >"$WORK/front/home/tailnet/enabled")
printf '{"tailnet.stableNode.enabled": true}\n' >"$WORK/front/cmux-next.json"
# CMUX_TAILNET_HOSTNAME: the front joins as `cmux`, the name docker's container gave it. Without it the
# node took the runner's name and a headscale rename let front-up pass while cmux:22 never answered
# (runs 48046452622, 48063759596: socks code 1, the front closed 34 s later as its name changed).
start_front() {
  ACPMUX_HOME="$WORK/front/home" HOME="$WORK/front/user" \
    CMUX_NEXT_CONFIG_FILE="$WORK/front/cmux-next.json" \
    CMUX_TAILNET_CONTROL_URL="$CONTROL" \
    CMUX_TAILNET_AUTHKEY_FILE="$WORK/keys/front" \
    CMUX_TAILNET_HOSTNAME=cmux CMUX_LIVE_TSNET_LOG=1 \
    "$ACPMUX" daemon run --log info >>"$WORK/front/out.log" 2>&1 &
  FRONT_PID=$!
}
T0=$(date +%s.%N)
start_front
front_log() {
  cat "$WORK/front/out.log" 2>/dev/null || true
  cat "$WORK/front/home/daemon.log" 2>/dev/null || true
}
serving_count() { front_log | grep -a -c 'tailnet front: serving' || true; }
hs_identity() {
  hs nodes list -o json 2>/dev/null | jq -c '[.[]? | select(.given_name == "cmux" and (.online // false))][0]
    | select(. != null) | {hostname: .given_name, dns_name: (.given_name + ".test.cmux."), ips: .ip_addresses}'
}
identity() {
  for _ in $(seq 1 480); do
    local line
    line=$(hs_identity || true)
    [[ -n $line ]] && { echo "$line"; return 0; }
    sleep 0.25
  done
  return 1
}
if ID1=$(identity); then
  result PASS front-up "stable node Running $(awk -v a="$T0" -v b="$(date +%s.%N)" 'BEGIN{printf "%.2f", b-a}')s after start: $ID1"
else
  front_log | redact | grep -iE 'tailnet|tsnet|control' | tail -30 || true
  log "headscale nodes: $(hs nodes list -o json 2>/dev/null | jq -c '[.[]? | {given_name, name, online}]' || true)"
  result FAIL front-up "stable node never Running"; exit 1
fi
for _ in $(seq 1 120); do
  [[ $(serving_count) -gt 0 ]] && break
  sleep 0.25
done
front_log | grep -a 'tailnet front' | sed 's/^/    /' | tail -3
SET=$(place "{\"kind\":\"set\",\"v\":1,\"workspace\":\"default\",\"placement\":{\"ssh\":\"127.0.0.1:$FWD_A\"}}")
log "placement set default -> backend-a $IP_A:7000 (forward 127.0.0.1:$FWD_A): $SET"

# ---------------------------------------------------------------- client
CLIENT_SOCKS=$(free_port)
tsd client "$CLIENT_SOCKS"
ts client up --login-server="$CONTROL" \
  --auth-key="file:$WORK/keys/client" --hostname=cmux-client-test --timeout=120s >/dev/null 2>&1 || true
for _ in $(seq 1 240); do
  ts client status --json 2>/dev/null \
    | jq -e '.BackendState=="Running" and ([.Peer[]? | select(.DNSName|startswith("cmux."))] | length > 0)' >/dev/null 2>&1 && break
  sleep 0.25
done
PEER=$(ts client status --json | jq -c '[.Peer[]? | select(.DNSName|startswith("cmux."))][0] | {DNSName, TailscaleIPs, CurAddr, Relay}')
log "client sees the stable node: $PEER"
probe() { SOCKS_PORT=$CLIENT_SOCKS python3 "$HERE/move_probe.py" "$@"; }

# ---------------------------------------------------------------- (1) reach A
REACH=""
for _ in $(seq 1 10); do
  REACH=$(probe cmux.test.cmux 22 0.5 0.1 2>&1 || true)
  [[ $(jq -r .first <<<"$REACH" 2>/dev/null || true) == A ]] && break
  sleep 1
done
if [[ $(jq -r .first <<<"$REACH" 2>/dev/null || true) == A ]]; then
  result PASS reach "cmux.test.cmux:22 through the tailnet -> backend A (staging VM $IP_A)"
else
  echo "    $REACH" | tail -5
  front_log | redact | grep -aiE 'tailnet front|placement|dial' | tail -10 || true
  # Where the dial stops: the path to the node, its port 22 by IP, and both nodes' own logs.
  FRONT_IP=$(jq -r '.ips[0] // empty' <<<"$ID1" 2>/dev/null || true)
  ts client ping -c 3 --timeout 5s "${FRONT_IP:-cmux.test.cmux}" 2>&1 | tail -4 | sed 's/^/    ping: /' || true
  ts client ping --tsmp -c 2 --timeout 5s "${FRONT_IP:-cmux.test.cmux}" 2>&1 | tail -3 | sed 's/^/    tsmp: /' || true
  [[ -n $FRONT_IP ]] && { probe "$FRONT_IP" 22 0.3 0.1 2>&1 | tail -1 | sed 's/^/    by IP: /' || true; }
  ts client status 2>&1 | redact | sed 's/^/    status: /' || true
  front_log | redact | grep -a -viE '^\s*$' | tail -40 | sed 's/^/    front: /' || true
  redact <"$WORK/ts-client/log" 2>/dev/null | grep -a -iE 'netstack|socks|dial|acl|filter|refus|reject|derp|magicsock' | tail -25 | sed 's/^/    client: /' || true
  # Run 48079801481: headscale lists cmux offline and DERP does not know it ~35 s after Running;
  # headscale's side of the node's map session says why.
  hs nodes list -o json 2>/dev/null | jq -c '.[]? | select(.given_name == "cmux") | {online, last_seen, expiry}' | sed 's/^/    hs node: /' || true
  # tsnet's own log (CMUX_LIVE_TSNET_LOG): its control map poll, DERP home and key state.
  front_log | redact | grep -a -iE 'control:|map|poll|netmap|derp|magicsock|expir|logout|ephemeral|wgengine|health|LinkChange|NetInfo' \
    | grep -a -vE 'tailnet front' | tail -60 | sed 's/^/    tsnet: /' || true
  redact <"$WORK/hs/log" 2>/dev/null | grep -a -iE 'cmux[^-]|node=4|node_id=4|id=4|poll|stream|map|closed|cancel|expire|logout|err' | grep -a -v cmux-client | tail -30 | sed 's/^/    headscale: /' || true
  result FAIL reach "cmux:22 did not reach backend A"
fi

# ---------------------------------------------------------------- (2) move under load
log "probe ${PROBE_S}s at ${INTERVAL_S}s spacing; move default A ($IP_A) -> B ($IP_B) at ${MOVE_AT_S}s"
probe cmux.test.cmux 22 "$PROBE_S" "$INTERVAL_S" >"$WORK/probe.json" 2>"$WORK/probe.err" &
PROBE_PID=$!
sleep "$MOVE_AT_S"
T_ASK=$(date +%s.%N)
MOVE=$(place "{\"kind\":\"moved\",\"v\":1,\"workspace\":\"default\",\"placement\":{\"ssh\":\"127.0.0.1:$FWD_B\"}}")
log "move answered in $(awk -v a="$T_ASK" -v b="$(jq -r .t <<<"$MOVE")" 'BEGIN{printf "%.1f", (b-a)*1000}') ms: $MOVE"
wait "$PROBE_PID" || true
T_MOVE=$(jq -r .t <<<"$MOVE")
if [[ $(jq -r .ok <<<"$MOVE") != true || ! -s $WORK/probe.json ]]; then
  echo "    move: $MOVE"; tail -5 "$WORK/probe.err"
  result FAIL move "move or probe failed"
else
  jq --argjson tm "$T_MOVE" -r '
    def pct(p): sort | if length == 0 then null else .[((length - 1) * p | floor)] end;
    def r2: if . == null then "n/a" else (. * 100 | round / 100 | tostring) end;
    .samples as $s
    | ($s.long | map(select(.error)) | length) as $long_err
    | ($s.long | map(select(.backend and .backend != "A")) | length) as $long_not_a
    | ($s.long | length) as $long_n
    | ($s.new | map(select(.error)) | length) as $new_err
    | ($s.new | length) as $new_n
    | ($s.new | map(select(.t > $tm and .backend == "B"))) as $after_b
    | ($s.new | map(select(.t > $tm and .backend == "A")) | length) as $after_a
    | ($after_b | map(.t + .ms / 1000) | min) as $first_b_done
    | ($s.new | map(select(.t < $tm and .backend)) | map(.ms)) as $before_ms
    | ($after_b | map(.ms)) as $after_ms
    | "long_n=\($long_n) long_errors=\($long_err) long_not_A=\($long_not_a)",
      "new_n=\($new_n) new_errors=\($new_err) new_after_move_on_A=\($after_a) new_after_move_on_B=\($after_b | length)",
      "move_to_first_B_reply_ms=\(if $first_b_done then (($first_b_done - $tm) * 1000 | r2) else "n/a" end)",
      "new_conn_ms_before p50=\($before_ms | pct(0.5) | r2) p95=\($before_ms | pct(0.95) | r2) max=\($before_ms | max | r2)",
      "new_conn_ms_after p50=\($after_ms | pct(0.5) | r2) p95=\($after_ms | pct(0.95) | r2) max=\($after_ms | max | r2)",
      "long_ask_ms p50=\($s.long | map(.ms) | pct(0.5) | r2) p95=\($s.long | map(.ms) | pct(0.95) | r2)",
      "reconnect_after_close backend=\(.reconnect.backend // .reconnect.error) ms=\(.reconnect.ms // null | r2)",
      "first=\(.first)"' "$WORK/probe.json" >"$WORK/numbers.txt"
  sed 's/^/    /' "$WORK/numbers.txt" | tee -a "$OUT"
  N=$(cat "$WORK/numbers.txt")
  if grep -q 'long_errors=0 long_not_A=0' <<<"$N" && grep -q 'new_errors=0' <<<"$N" \
     && grep -q 'new_after_move_on_A=0' <<<"$N" && grep -q 'reconnect_after_close backend=B' <<<"$N" \
     && ! grep -q 'new_after_move_on_B=0$' <<<"$N"; then
    result PASS move "open connection kept A, every new connection after the move landed on B, none dropped"
  else
    result FAIL move "see numbers above"
  fi
fi

# ---------------------------------------------------------------- (3) restart keeps identity
SERVED_BEFORE=$(serving_count)
stop_front
start_front
T0=$(date +%s.%N)
sleep 1.5
ID2=""
for _ in $(seq 1 480); do
  ID2=$(hs_identity || true)
  [[ -n $ID2 && $(serving_count) -gt $SERVED_BEFORE ]] && break
  ID2=""
  sleep 0.25
done
RESEND=$(place "{\"kind\":\"set\",\"v\":1,\"workspace\":\"default\",\"placement\":{\"ssh\":\"127.0.0.1:$FWD_A\"}}")
log "placement sent again after the restart: $RESEND"
RESTART_S=$(awk -v a="$T0" -v b="$(date +%s.%N)" 'BEGIN{printf "%.2f", b-a}')
same() { jq -c '{hostname, dns_name, ips}' <<<"$1"; }
CMUX_NODES=$(hs nodes list -o json | jq '[.[]? | select(.given_name == "cmux")] | length')
AGAIN=""
for _ in $(seq 1 10); do
  AGAIN=$(probe cmux.test.cmux 22 0.3 0.1 2>&1 || true)
  [[ $(jq -r .first <<<"$AGAIN" 2>/dev/null) == A ]] && break
  sleep 1
done
if [[ -n $ID2 && $(same "$ID1") == "$(same "$ID2")" && $CMUX_NODES == 1 && $(jq -r .first <<<"$AGAIN" 2>/dev/null) == A ]]; then
  result PASS restart "identity unchanged across restart ($(same "$ID2")); Running again ${RESTART_S}s after restart; headscale lists 1 cmux node; cmux:22 answers A again"
else
  printf '    before: %s\n    after:  %s\n    cmux nodes: %s\n    again: %s\n' "$(same "$ID1")" "$(same "${ID2:-{\}}")" "$CMUX_NODES" "$AGAIN"
  result FAIL restart "identity changed or node not back"
fi
log "headscale nodes:"
hs nodes list -o json | jq -r '.[]? | "    id=\(.id) \(.given_name) \(.ip_addresses | join(",")) online=\(.online // false)"'

[[ $FAILS == 0 ]] && log "all checks passed" || log "$FAILS check(s) failed"
exit "$FAILS"
