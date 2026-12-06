#!/usr/bin/env bash
# What an idle Cloud machine sends while nobody uses it: packets a minute on its NIC, new TCP
# connections a minute, and the DNS names and connection targets behind them, over one window
# with no exec inside it (an exec makes the provider's agent set the clock and wakes our
# daemons, so a sampler that polls by exec measures itself).
#
# An idle pause fires only after a set number of seconds with
# no packet; any sender below that period keeps the machine awake.
#
#   scripts/measure/guest-idle-traffic.sh MACHINE [WINDOW_S=300]
#
# MACHINE is anything `cmux vm exec` takes (vm_..., a name). Needs a signed-in cmux (the app, or
# CMUX_VM_API_KEY for a VM API machine) and passwordless sudo on the machine (the image's cmux
# user has it). Prints one JSON line (per_min counters) and two top-10 lists. Read-only on the
# machine apart from /tmp/guest-idle-*.
set -euo pipefail
machine="${1:?usage: guest-idle-traffic.sh MACHINE [WINDOW_S]}"
window="${2:-300}"
[[ "$window" =~ ^[0-9]+$ ]] && (( window >= 30 && window <= 3600 )) || { echo "WINDOW_S: 30 to 3600" >&2; exit 2; }

start=$(cat <<'EOS'
W=$0
cat > /tmp/guest-idle-meter.py <<'PY'
import json, sys, time
W = int(sys.argv[1])
def snap():
    r = {}
    rows = open("/proc/net/snmp").read().split("\n")
    for i in range(0, len(rows) - 1, 2):
        if rows[i]:
            k, v = rows[i].split(), rows[i + 1].split()
            r.update({k[0].rstrip(":") + "." + a: int(b) for a, b in zip(k[1:], v[1:])})
    dev = open("/proc/net/route").read().split("\n")[1:]
    iface = next((l.split()[0] for l in dev if l.split()[1:2] == ["00000000"]), "eth0")
    for k in ("rx", "tx"):
        r["if." + k] = int(open(f"/sys/class/net/{iface}/statistics/{k}_packets").read())
    return r
time.sleep(3)
a = snap(); time.sleep(W); b = snap()
keys = ["if.rx", "if.tx", "Tcp.InSegs", "Tcp.OutSegs", "Tcp.ActiveOpens", "Udp.InDatagrams", "Udp.OutDatagrams"]
print(json.dumps({"window_s": W, "per_min": {k: round((b[k] - a[k]) * 60 / W, 1) for k in keys}}))
PY
rm -f /tmp/guest-idle-meter.out /tmp/guest-idle-meter.td
sudo -n setsid nohup bash -c "timeout $((W + 5)) tcpdump -i any -nn -l 'udp port 53 or (tcp[tcpflags] & tcp-syn != 0 and tcp[tcpflags] & tcp-ack == 0) or (ip6 and ip6[6]==6 and ip6[53]&2!=0 and ip6[53]&16==0)' > /tmp/guest-idle-meter.td 2>/dev/null & python3 /tmp/guest-idle-meter.py $W > /tmp/guest-idle-meter.out 2>&1; wait" </dev/null >/dev/null 2>&1 &
echo started
EOS
)
read_back=$(cat <<'EOS'
cat /tmp/guest-idle-meter.out
echo "dns lookups (window):"; grep -oE "(A|AAAA)\? [^ ]+" /tmp/guest-idle-meter.td | sort | uniq -c | sort -rn | head -10
echo "new connections (window):"; grep -vE "\.53: |\.53 >" /tmp/guest-idle-meter.td | grep -oE "> [^ ]+" | sed -E "s/\.[0-9]+:$//" | sort | uniq -c | sort -rn | head -10
EOS
)
cmux vm exec "$machine" -- bash -c "$start" "$window"
sleep $((window + 10))
cmux vm exec "$machine" -- bash -c "$read_back"
