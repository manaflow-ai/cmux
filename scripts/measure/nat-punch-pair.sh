#!/usr/bin/env bash
# How often a hub-carrier TCP punch actually connects two peers, before and after the claim nonce (Leo,
# 2026-11-29: "why don't we do mac side connect + measure more numbers and do more stuff"). What it measures: the
# real acpmux punch code (the ignored test hub_carrier::punch::tests::punch_pair_side, one process per side) between
# network namespaces: a public host, a public router, and two hosts each behind a port-keeping NAT that drops
# unsolicited inbound SYNs (one NAT adds 20 ms). Per pair class and mode, n timed punches (each 10 s apart, both sides
# start on a shared clock); a punch counts when the dialing side and the answering side meet on one connection, the
# dialer writing the initiator's bytes and the answerer the responder's. mode=legacy is the rule before the claim
# nonce (every accepted connection is the responder's); mode=claim is the claim preamble that decides the roles.
#
#   scripts/measure/nat-punch-pair.sh [n=10] [out=DIR]
#   cmux-ci test --timeout 2400 -- bash scripts/measure/nat-punch-pair.sh n=10
#
# Needs root or passwordless sudo, ip, iptables and tc: a Linux VM or CI runner, never a person's machine. It makes
# and removes only its own namespaces and veths, named for this run's pid (npPID-*, npPID*). Rows: OUT/rows.jsonl
# ({class, mode, role, run, how, met}, one per side and punch); the table: OUT/table.md.
set -euo pipefail
trap 'echo "nat-punch-pair.sh: line $LINENO exited $? ($BASH_COMMAND)" >&2' ERR

n=10 out="${FAST_CHECKS_OUT:-artifacts/nat-punch-pair}"
for kv in "$@"; do
  case "$kv" in
    n=*) n="${kv#*=}" ;;
    out=*) out="${kv#*=}" ;;
    *) echo "nat-punch-pair.sh: unknown arg '$kv' (n=, out=)" >&2; exit 2 ;;
  esac
done
[[ "$n" =~ ^[1-9][0-9]?$ ]] || { echo "nat-punch-pair.sh: n is 1-99" >&2; exit 2; }

if [[ $(id -u) == 0 ]]; then sudo=(); else sudo=(sudo -n); fi
S() { ${sudo[@]+"${sudo[@]}"} "$@"; }
S true 2>/dev/null || { echo "nat-punch-pair.sh: needs root or passwordless sudo (netns); run it on a Linux CI runner" >&2; exit 2; }
for tool in ip tc python3 cargo; do command -v "$tool" >/dev/null || { echo "nat-punch-pair.sh: $tool not found" >&2; exit 2; }; done
command -v iptables >/dev/null || S apt-get install -y -qq iptables >/dev/null
command -v clang >/dev/null || { S apt-get update -qq && S apt-get install -y -qq clang libclang-dev pkg-config; }

repo=$(git rev-parse --show-toplevel)
mkdir -p "$out"; out=$(cd "$out" && pwd); rows="$out/rows.jsonl"; : >"$rows"

# Zig for ghostty-vt-sys (in acpmux's graph through cmux-remote), as braid-dial-loss.sh gets it.
[[ -e "$repo/ghostty-next/build.zig" ]] || git -C "$repo" submodule update --init --depth 1 ghostty-next >&2
if ! command -v zig >/dev/null && [[ -z "${ZIG:-}${CMUX_ZIG:-}" ]]; then
  zig_env=$(mktemp)
  (cd "$repo" && GHOSTTY_ZIG_SOURCE=ghostty-next GITHUB_ENV="$zig_env" GITHUB_PATH=/dev/null ./scripts/install-zig-ci.sh >&2)
  zig_line=$(grep '^CMUX_ZIG=' "$zig_env" | tail -n 1 || true); rm -f "$zig_env"
  [[ -n "$zig_line" ]] && export "$zig_line"
fi
# The lib test binary: its path from cargo's JSON. A failed build stops the run, never reads as failed punches.
bin=$(cd "$repo/cmux-tui" && cargo test -q -p acpmux --features hub-carrier --lib --no-run --message-format=json \
  | python3 -I -c 'import json,sys
for l in sys.stdin:
    j = json.loads(l)
    if j.get("reason") == "compiler-artifact" and j.get("executable") and j["target"]["name"] == "acpmux" and j["profile"]["test"]:
        print(j["executable"])' | tail -n 1)
[[ -x "$bin" ]] || { echo "nat-punch-pair.sh: acpmux test binary build failed" >&2; exit 1; }
test=hub_carrier::punch::tests::punch_pair_side
# The list into a variable first: `--list | grep -q` under pipefail reads SIGPIPE as "not found".
listed=$("$bin" --list --ignored 2>&1 || true)
grep -qxF "$test: test" <<<"$listed" || {
  echo "nat-punch-pair.sh: $test is not in the test binary $bin; it lists:" >&2
  grep -F punch <<<"$listed" | head -n 20 >&2 || head -n 20 <<<"$listed" >&2; exit 1; }
work=$(mktemp -d); cp "$bin" "$work/acpmux-test"; chmod 755 "$work" "$work/acpmux-test"; bin="$work/acpmux-test"

p="np$$"; pub="$p-pub" rtr="$p-rtr" nat="$p-nat" rtr2="$p-rtr2" nat2="$p-nat2"
cleanup() { for ns in "$pub" "$rtr" "$nat" "$rtr2" "$nat2"; do S ip netns del "$ns" 2>/dev/null || true; done; }
trap cleanup EXIT
# pub (10.99.1.2, 10.99.3.2) routes between two public links. rtr (10.99.1.1) NATs nat (192.168.99.2); rtr2
# (10.99.3.1, 20 ms) NATs nat2 (192.168.98.2). Each NAT keeps the source port when free and drops unsolicited inbound.
for ns in "$pub" "$rtr" "$nat" "$rtr2" "$nat2"; do S ip netns add "$ns"; S ip -n "$ns" link set lo up; done
link() { S ip link add "$1" netns "$2" type veth peer name "$3" netns "$4"; }
addr() { S ip -n "$1" addr add "$2" dev "$3"; S ip -n "$1" link set "$3" up; }
link "${p}a0" "$pub" "${p}a1" "$rtr"; link "${p}b0" "$nat" "${p}b1" "$rtr"
link "${p}c0" "$pub" "${p}c1" "$rtr2"; link "${p}d0" "$nat2" "${p}d1" "$rtr2"
addr "$pub" 10.99.1.2/24 "${p}a0"; addr "$rtr" 10.99.1.1/24 "${p}a1"; addr "$rtr" 192.168.99.1/24 "${p}b1"
addr "$nat" 192.168.99.2/24 "${p}b0"; addr "$pub" 10.99.3.2/24 "${p}c0"; addr "$rtr2" 10.99.3.1/24 "${p}c1"
addr "$rtr2" 192.168.98.1/24 "${p}d1"; addr "$nat2" 192.168.98.2/24 "${p}d0"
S ip -n "$nat" route add default via 192.168.99.1; S ip -n "$nat2" route add default via 192.168.98.1
S ip -n "$rtr" route add default via 10.99.1.2; S ip -n "$rtr2" route add default via 10.99.3.2
for ns in "$pub" "$rtr" "$rtr2"; do S ip netns exec "$ns" sysctl -qw net.ipv4.ip_forward=1; done
natrule() { # NS OUTSIDE INSIDE
  S ip netns exec "$1" iptables -t nat -A POSTROUTING -o "$2" -j MASQUERADE
  S ip netns exec "$1" iptables -A FORWARD -i "$2" -o "$3" -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT
  S ip netns exec "$1" iptables -A FORWARD -i "$2" -o "$3" -j DROP
}
natrule "$rtr" "${p}a1" "${p}b1"; natrule "$rtr2" "${p}c1" "${p}d1"
# 20 ms on the second NAT's public link where the kernel has netem; a runner without it measures with no delay and
# the table says so.
delay="20 ms on the second NAT"
S modprobe sch_netem 2>/dev/null || true
S ip netns exec "$rtr2" tc qdisc add dev "${p}c1" root netem delay 20ms 2>/dev/null || delay="no added delay (this kernel has no netem)"

# pair CLASS DIAL_NS DIAL_PEERS ANSWER_NS ANSWER_PEERS BASE MODE: one side per namespace, n punches.
pair() {
  local t0; t0=$(python3 -I -c 'import time; print(int(time.time()) + 3)')
  side() { S ip netns exec "$1" env PUNCH_PAIR="$2 $6 $n $t0 $3 $7" "$bin" --ignored --exact \
    "$test" --nocapture --test-threads 1 >"$5.log" 2>&1 || true
    # -o: the first row shares its line with libtest's "test NAME ... ".
    grep -o '{"role":[^}]*}' "$5.log" | sed "s/^{/{\"class\":\"$4\",/" >"$5" || true; }
  side "$2" dial "$3" "$1" "$work/d" "$6" "$7" & side "$4" answer "$5" "$1" "$work/a" "$6" "$7" &
  wait
  # A side that printed fewer rows than punches ran wrong (the test missing, a panic, a namespace): stop with its
  # log, never let missing rows read as failed punches.
  for s in d a; do
    if (( $(wc -l <"$work/$s") != n )); then
      echo "nat-punch-pair.sh: $1 $7: the $s side printed $(wc -l <"$work/$s")/$n rows; its log:" >&2
      tail -n 40 "$work/$s.log" >&2; exit 1
    fi
  done
  cat "$work/d" "$work/a" >>"$rows"
}
base=47100
for mode in legacy claim; do
  pair public-to-NATed "$pub" 10.99.1.1 "$nat" 10.99.1.2 $base $mode; base=$((base + 100))
  pair NATed-to-public "$nat" 10.99.1.2 "$pub" 10.99.1.1 $base $mode; base=$((base + 100))
  pair public-to-public "$pub" 10.99.3.1 "$rtr2" 10.99.3.2 $base $mode; base=$((base + 100))
  pair NATed-to-NATed "$nat" 10.99.3.1 "$nat2" 10.99.1.1 $base $mode; base=$((base + 100))
done

python3 -I - "$rows" >"$out/table.md" <<'PY'
import collections, json, sys
r = collections.defaultdict(dict)
for line in open(sys.argv[1]):
    j = json.loads(line); r[(j["class"], j["mode"], j["run"])][j["role"]] = j
t = collections.defaultdict(lambda: [0, 0])
for (c, m, _), s in r.items():
    t[(c, m)][0] += bool(s.get("dial", {}).get("met") and s.get("answer", {}).get("met")); t[(c, m)][1] += 1
print("| pair (dialer -> answerer) | before: every accept is the responder | after: claim nonce |\n|---|---|---|")
for c in dict.fromkeys(k[0] for k in t):
    cell = lambda m: "%d/%d" % tuple(t[(c, m)]) if (c, m) in t else "-"
    print("| %s | %s | %s |" % (c, cell("legacy"), cell("claim")))
PY
echo "Links: $delay; n=$n punches per cell, a cell counts the punches where both sides met." >>"$out/table.md"
cat "$out/table.md"
