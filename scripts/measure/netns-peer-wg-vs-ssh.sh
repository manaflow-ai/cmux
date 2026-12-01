#!/usr/bin/env bash
# RFD 0060 Weft move 2: acpmux peer links over the labs WireGuard transport against ssh, measured
# with the shipped acpmux binary. Two network namespaces (m2a, m2b) joined by a veth with netem
# 25 ms each way (50 ms RTT); in each, an acpmux daemon as its own user with its own home. A peers B.
#   cold   restart A N times (B stays up); A dials b at start (ACPMUX_PEER_DIAL_AT_START), and the
#          first opened attempt's firstByteMs and transport come from `_acpmux/peers` linkStats.
#          ssh is measured twice: warm (the daemon's ControlMaster, ControlPersist=600, outlives the
#          daemon restart, so the dial reuses a login) and cold (m2a's ssh master ended first).
#   turns  one cold connect per transport under tcpdump on B's veth, cut at A's "connected" log
#          line: client round trips (a flight from A after a reply from B, 35 ms apart).
#   roam   move A's address (10.99.0.1 <-> 10.99.0.11) N times on a live link. Reported:
#          left    whether the peer view left `connected`
#          relink  ms from the move until the peer read `connected` again, and whether that was
#                  a new attempt (ssh: the link died and redialed)
#          a>b b>a ms from the move until the first packet from / to A's new address on B's veth
#                  (WireGuard roams: B learns the new endpoint from A's first authenticated
#                  packet, the next path probe at most PROBE_EVERY = 3 s later)
#   sudo scripts/measure/netns-peer-wg-vs-ssh.sh ACPMUX_BINARY [N_COLD] [N_ROAM] [LOSS_PCT]
# Needs: iproute2, tc netem, tcpdump, openssh-server, python3 with cryptography.
# Makes and removes only its own namespaces (m2a, m2b), users (m2a, m2b), a sshd in m2b and
# $W. Never touches ~/.acpmux or a running daemon. For a VM or CI host, never a person's machine.
set -euo pipefail
src=${1:?acpmux binary}; ncold=${2:-20}; nroam=${3:-5}; loss=${4:-0}
W=${W:-/tmp/m2}
[ "$(id -u)" = 0 ] || { echo "run as root (netns, users)"; exit 2; }
[ ! -e "$W" ] || { echo "$W exists; remove it or set W"; exit 2; }
mkdir -p "$W"; chmod 755 "$W"

daemon_pid() { pgrep -u "m2$1" -f "^/home/m2$1/.local/bin/acpmux daemon run" || true; }
stop() { local p; p=$(daemon_pid "$1"); [ -z "$p" ] && return 0; kill $p
  for _ in $(seq 50); do [ -z "$(daemon_pid "$1")" ] && return 0; sleep 0.1; done; kill -9 $p || true; sleep 0.3; }
# Each daemon runs in its own cgroup, so cleanup ends what it spawned by membership, not by name.
CG=/sys/fs/cgroup/netns-peer-wg-vs-ssh-$$
cg_enter() { mkdir -p "$CG/m2$1" && echo "${BASHPID:-$$}" > "$CG/m2$1/cgroup.procs"; }
end_cgroup() { local d="$CG/m2$1" p; [ -d "$d" ] || return 0
  if [ -e "$d/cgroup.kill" ]; then echo 1 > "$d/cgroup.kill"
  else while read -r p; do kill -9 "$p"; done < "$d/cgroup.procs"; fi
  for _ in $(seq 50); do [ -s "$d/cgroup.procs" ] || break; sleep 0.1; done
  rmdir "$d" 2>/dev/null; rmdir "$CG" 2>/dev/null; }
cleanup() {
  set +e
  stop a; stop b
  # the daemons' listener holders (`__hold-listeners`) and ssh masters outlive them: each daemon
  # starts in a cgroup this script made, so ending that cgroup ends everything it spawned
  for n in a b; do end_cgroup "$n"; done
  [ -f "$W/sshd.pid" ] && kill "$(cat "$W/sshd.pid")"
  ip netns del m2a 2>/dev/null; ip netns del m2b 2>/dev/null
  for u in m2a m2b; do id "$u" >/dev/null 2>&1 && userdel -r "$u" 2>/dev/null; done
  rm -rf "$W"
}
trap cleanup EXIT

# --- network: 10.99.0.1 (a) <-> 10.99.0.2 (b), 50 ms RTT
ip netns add m2a; ip netns add m2b
ip link add m2va type veth peer name m2vb
ip link set m2va netns m2a; ip link set m2vb netns m2b
ip -n m2a link set lo up; ip -n m2b link set lo up
ip -n m2a addr add 10.99.0.1/24 dev m2va; ip -n m2b addr add 10.99.0.2/24 dev m2vb
ip -n m2a link set m2va up; ip -n m2b link set m2vb up
# the new address is added before the old one is removed; keep it when the old was primary
ip netns exec m2a sysctl -qw net.ipv4.conf.all.promote_secondaries=1 net.ipv4.conf.m2va.promote_secondaries=1
ip netns exec m2a tc qdisc add dev m2va root netem delay 25ms
ip netns exec m2b tc qdisc add dev m2vb root netem delay 25ms

# --- users, homes (0700: the daemon refuses a home others can write), binary at a stable path
for n in a b; do
  useradd -m -s /bin/bash "m2$n"; usermod -p '*' "m2$n"   # unlocked for key-only ssh
  h=/home/m2$n; chmod 700 "$h"
  install -D -o "m2$n" -m 755 "$src" "$h/.local/bin/acpmux"
  install -d -o "m2$n" -m 700 "$h/.acpmux" "$h/.ssh"
  # WireGuard node key: 32 raw bytes; the daemon reads node.wg.key
  head -c 32 /dev/urandom > "$h/.acpmux/node.wg.key"; chown "m2$n" "$h/.acpmux/node.wg.key"; chmod 600 "$h/.acpmux/node.wg.key"
done
pub() { python3 -I -c '
import sys,base64
from cryptography.hazmat.primitives.asymmetric.x25519 import X25519PrivateKey
from cryptography.hazmat.primitives import serialization as s
k=X25519PrivateKey.from_private_bytes(open(sys.argv[1],"rb").read())
print(base64.b64encode(k.public_key().public_bytes(s.Encoding.Raw,s.PublicFormat.Raw)).decode())' "$1"; }
PUBA=$(pub /home/m2a/.acpmux/node.wg.key); PUBB=$(pub /home/m2b/.acpmux/node.wg.key)

# --- ssh: a sshd in m2b for m2b only; m2a's key authorized, B's host key known to m2a
ssh-keygen -q -t ed25519 -N '' -f "$W/host_ed25519"
cat > "$W/sshd_config" <<EOF
Port 22
ListenAddress 10.99.0.2
HostKey $W/host_ed25519
PidFile $W/sshd.pid
AllowUsers m2b
UsePAM no
PasswordAuthentication no
EOF
mkdir -p /run/sshd
ip netns exec m2b /usr/sbin/sshd -f "$W/sshd_config"
sudo -u m2a ssh-keygen -q -t ed25519 -N '' -f /home/m2a/.ssh/id_ed25519
install -o m2b -m 600 /home/m2a/.ssh/id_ed25519.pub /home/m2b/.ssh/authorized_keys
echo "10.99.0.2 $(cut -d' ' -f1-2 "$W/host_ed25519.pub")" | sudo -u m2a tee /home/m2a/.ssh/known_hosts >/dev/null

# --- daemons
start() { ( cg_enter "$1"; exec ip netns exec "m2$1" sudo -u "m2$1" -H env ACPMUX_PEER_DIAL_AT_START=1 \
  ACPMUX_HOME="/home/m2$1/.acpmux" HOME="/home/m2$1" PATH="/home/m2$1/.local/bin:/usr/bin:/bin" \
  setsid "/home/m2$1/.local/bin/acpmux" daemon run --log info >> "$W/$1.log" 2>&1 < /dev/null ) & }
rpc() { python3 -I -c '
import json,socket,sys
s=socket.socket(socket.AF_UNIX); s.connect(sys.argv[1]); s.settimeout(5)
s.sendall((json.dumps({"jsonrpc":"2.0","id":1,"method":sys.argv[2],"params":{}})+"\n").encode())
b=b""
while not b.endswith(b"\n"): b+=s.recv(65536)
print(json.dumps(json.loads(b)["result"]))' "/home/m2a/.acpmux/acpmux.sock" "$1" 2>/dev/null; }
peer() { rpc _acpmux/peers | python3 -I -c "import json,sys;p=json.load(sys.stdin)['peers'][0];$1"; }
write_conf() { sudo -u "m2$1" tee "/home/m2$1/.acpmux/config.json" >/dev/null; chmod 600 "/home/m2$1/.acpmux/config.json"; }

setmode() { # wg | ssh
  stop a; stop b
  python3 -I -c '
import json,sys,secrets
puba=sys.argv[1]
print(json.dumps({"websocket":{"listen":"127.0.0.1:47811","token":secrets.token_hex(24)},
 "transport":{"wireguard":True,"wireguardStatic":{"listen":"0.0.0.0:51820","address":"10.77.0.2:4100"}},
 "peers":{"a":{"url":"ws://10.99.0.1:47811","wireguard":{"publicKey":puba,"endpoint":"10.99.0.1:51820","address":"10.77.0.1:4100"}}}}))' "$PUBA" | write_conf b
  start b; sleep 4
  # the daemon may rotate its token at start: read what it holds now
  local tb pt
  tb=$(python3 -I -c 'import json,sys;print(json.load(open(sys.argv[1]))["websocket"]["token"])' /home/m2b/.acpmux/config.json)
  pt=$(cat /home/m2b/.acpmux/run/peer.token)
  python3 -I -c '
import json,sys,secrets
mode,tb,pt,pubb=sys.argv[1:5]
a={"websocket":{"listen":"127.0.0.1:47811","token":secrets.token_hex(24)}}
if mode=="wg":
  a["transport"]={"wireguard":True,"wireguardStatic":{"listen":"0.0.0.0:51820","address":"10.77.0.1:4100"}}
  a["peers"]={"b":{"url":"ws://10.99.0.2:47811","token":tb,"peerToken":pt,
    "wireguard":{"publicKey":pubb,"endpoint":"10.99.0.2:51820","address":"10.77.0.2:4100"}}}
else:
  a["transport"]={"wireguard":False}
  a["peers"]={"b":{"url":"ssh://m2b@10.99.0.2"}}
print(json.dumps(a))' "$1" "$tb" "$pt" "$PUBB" | write_conf a
  start a
}

opened='o=[x for x in p["linkStats"]["attempts"] if x["outcome"]=="opened"]'
# Ask each of m2a's ssh masters to exit through its own control socket.
end_ssh_master() { local s; for s in /home/m2a/.acpmux/run/ssh/*; do
  [ -S "$s" ] && sudo -u m2a ssh -S "$s" -O exit placeholder >/dev/null 2>&1; done; sleep 0.3; }
cold() { # label [nomaster]
  local out="$W/cold_$1.txt"; : > "$out"
  for i in $(seq "$ncold"); do
    stop a; [ -n "${2:-}" ] && end_ssh_master; local t0; t0=$(date +%s%3N); start a
    for _ in $(seq 300); do
      r=$(peer "$opened; print(o[0]['transport'], o[0]['firstByteMs'], len(p['linkStats']['attempts'])) if o else None" 2>/dev/null || true)
      [ -n "$r" ] && { echo "$i $r $(( $(date +%s%3N) - t0 ))" >> "$out"; break; }
      sleep 0.1
    done
  done
}
roam() { # mode
  local out="$W/roam_$1.txt"; : > "$out"
  for i in $(seq "$nroam"); do
    local cur new t0 left=0 back="-"
    cur=$(ip -n m2a -br -4 addr show m2va | grep -o '10\.99\.0\.[0-9]*' | head -1)
    [ "$cur" = 10.99.0.1 ] && new=10.99.0.11 || new=10.99.0.1
    for _ in $(seq 200); do [ "$(peer 'print(p["state"])' 2>/dev/null)" = connected ] && break; sleep 0.2; done
    sleep 4
    ip netns exec m2b timeout 140 tcpdump -i m2vb -n -tt -l "udp port 51820 or tcp port 22" > "$W/roam_$1_$i.txt" 2>/dev/null &
    local td=$!; sleep 1
    t0=$(date +%s%3N)
    ip -n m2a addr add "$new/24" dev m2va; ip -n m2a addr del "$cur/24" dev m2va
    for _ in $(seq 1200); do   # ssh relinks after about 60 s (its ControlMaster); polls are 0.1 s plus the rpc
      s=$(peer "$opened; print(p['state'], (o[-1]['atMs']+(o[-1]['firstByteMs'] or 0)) if o else 0)" 2>/dev/null || echo "? 0")
      st=${s% *}; at=${s#* }
      [ "$st" != connected ] && left=1
      # back up: connected again (a flicker keeps its attempt; a redial opens a new one)
      if [ $left = 1 ] && [ "$st" = connected ]; then back=$(( $(date +%s%3N) - t0 )); [ "$at" -gt "$t0" ] && back="$back(new attempt $((at - t0)))"; break; fi
      [ $left = 0 ] && [ $(( $(date +%s%3N) - t0 )) -gt 12000 ] && break
      sleep 0.1
    done
    sleep 3; kill "$td" 2>/dev/null || true; wait "$td" || true
    pk=$(python3 -I -c '
import sys
t0=int(sys.argv[1])/1000; new=sys.argv[2]; fa=fb=None
for l in open(sys.argv[3]):
    f=l.split()
    if len(f)<5 or float(f[0])<t0: continue
    t=float(f[0])
    if fa is None and f[2].startswith(new+"."): fa=t
    if fb is None and f[4].startswith(new+"."): fb=t
print(int((fa-t0)*1000) if fa else -1, int((fb-t0)*1000) if fb else -1)' "$t0" "$new" "$W/roam_$1_$i.txt")
    echo "$i $cur->$new left=$left relink=$back a>b,b>a=$pk" >> "$out"
  done
  echo "daemon down_ms (A's log, every relink so far):"; { sed 's/\x1b\[[0-9;]*m//g' "$W/a.log" | grep -o 'down_ms=[0-9]*' || true; } | tail -n "$nroam" | tr '\n' ' '; echo
}
turns() { # mode filter
  local a cap="$W/cap_$1.txt" ct end
  a=$(ip -n m2a -br -4 addr show m2va | grep -o '10\.99\.0\.[0-9]*' | head -1)
  stop a; [ "$1" = ssh ] && end_ssh_master
  ip netns exec m2b timeout 12 tcpdump -i m2vb -n -tt -l "$2" > "$cap" 2>/dev/null & local td=$!
  sleep 1; start a; wait "$td" || true
  ct=$(grep 'connected to' "$W/a.log" | tail -1 | grep -o '2026-[0-9T:.-]*\|20[0-9][0-9]-[0-9T:.-]*' | head -1)
  end=$(date -d "${ct}Z" +%s.%N)
  python3 -I -c '
import sys
a,end=sys.argv[2],float(sys.argv[3]); pk=[]
for l in open(sys.argv[1]):
    f=l.split()
    if len(f)<5: continue
    try: t=float(f[0])
    except ValueError: continue
    if t<=end: pk.append((t, f[2].rsplit(".",1)[0]==a))
turns=0; last_b=None; last_turn=-1.0; t0=None
for t,fa in pk:
    if fa and t0 is None: t0=t
    if t0 is None: continue
    if fa and (turns==0 or (last_b is not None and last_b>last_turn and t-last_turn>0.035)): turns+=1; last_turn=t
    if not fa: last_b=t
print(f"turns {sys.argv[4]}: {turns} client round trips, {len(pk)} packets, {int((end-t0)*1000)} ms from first packet to connected")' "$cap" "$a" "$end" "$1"
}
summ() { python3 -I -c '
import sys
v=sorted(int(l.split()[2]) for l in open(sys.argv[1]) if l.split()[2].isdigit())
q=lambda p: v[min(len(v)-1, int(round(p*(len(v)-1))))]
print(f"{sys.argv[2]}: n={len(v)} p50={q(.5)} p95={q(.95)} min={v[0]} max={v[-1]} ms (firstByteMs)")' "$1" "$2"; }

for mode in wg ssh; do
  setmode "$mode"; sleep 6
  if [ "$mode" = wg ]; then
    cold wg; summ "$W/cold_wg.txt" "cold wg"; turns wg "udp port 51820"
  else
    cold ssh_warm; summ "$W/cold_ssh_warm.txt" "cold ssh (master reused)"
    cold ssh_cold nomaster; summ "$W/cold_ssh_cold.txt" "cold ssh (no master)"; turns ssh "tcp port 22"
  fi
  roam "$mode"; echo "roam $mode:"; cat "$W/roam_$mode.txt"
done
if [ "$loss" != 0 ]; then
  for n in a b; do ip netns exec "m2$n" tc qdisc change dev "m2v$n" root netem delay 25ms loss "$loss%"; done
  setmode wg; sleep 6; cold loss_wg; summ "$W/cold_loss_wg.txt" "cold wg, $loss% loss"
  setmode ssh; sleep 6; cold loss_ssh nomaster; summ "$W/cold_loss_ssh.txt" "cold ssh (no master), $loss% loss"
fi
echo "build: $(sudo -u m2a /home/m2a/.local/bin/acpmux --version 2>&1 | head -1)"
