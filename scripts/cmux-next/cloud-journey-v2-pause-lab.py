"""What wakes a paused machine: runs as root on a journey's own test machine (cloud-journey-v2-pause-lab.ts).

A paused VM is resumed by any packet that arrives for it (cmuxterm-hq docs/handbook/paused-machine-woken-by-inbound-traffic.md).
Its memory is kept, so a recorder that runs over the pause holds both sides of it: the last packets before the gap in its
clock, and the first ones after it. Headers only: direction, ports, TCP flags, payload length. A peer is named by kind, never
by address. One JSON line per gap goes to the output file.

  python3 lab.py VARIANT SECONDS OPEN_AT OUT     variants: today, settled, cut, dialing, unheard, hung. OPEN_AT: when `cut` and `dialing` let connections through again
"""
import collections, glob, ipaddress, json, os, re, select, socket, struct, subprocess, sys, time

MARK = "/run/cmux-pausing"
STAND_IN = "/usr/local/bin/systemctl"
DIAL_AT = 7.0  # the pause is asked for 8 s after the start
CLOUDFLARE = [ipaddress.ip_network(n) for n in ("104.16.0.0/12", "162.158.0.0/15", "172.64.0.0/13", "188.114.96.0/20", "2606:4700::/32")]
FLAGS = ((1, "F"), (2, "S"), (4, "R"), (8, "P"), (16, "A"))


def kind(addr):
    ip = ipaddress.ip_address(addr)
    if any(ip.version == n.version and ip in n for n in CLOUDFLARE):
        return "cloudflare"
    return "local" if ip.is_private or ip.is_link_local or ip.is_multicast or ip.is_unspecified else "other"


def parse(frame):
    """One Ethernet frame as (protocol, source, source port, destination, destination port, flags, payload bytes), or None."""
    if len(frame) < 14:
        return None
    ether = struct.unpack("!H", frame[12:14])[0]
    if ether == 0x0806:
        return ("arp", None, 0, None, 0, "", 0)
    if ether == 0x0800 and len(frame) >= 34:
        head, proto = (frame[14] & 15) * 4, frame[23]
        size = struct.unpack("!H", frame[16:18])[0] - head
        src, dst, body = socket.inet_ntop(socket.AF_INET, frame[26:30]), socket.inet_ntop(socket.AF_INET, frame[30:34]), frame[14 + head:]
    elif ether == 0x86DD and len(frame) >= 54:
        proto, size = frame[20], struct.unpack("!H", frame[18:20])[0]
        src, dst, body = socket.inet_ntop(socket.AF_INET6, frame[22:38]), socket.inet_ntop(socket.AF_INET6, frame[38:54]), frame[54:]
    else:
        return ("ether-%04x" % ether, None, 0, None, 0, "", 0)
    if proto == 6 and len(body) >= 14:
        sport, dport = struct.unpack("!HH", body[:4])
        return ("tcp", src, sport, dst, dport, "".join(c for bit, c in FLAGS if body[13] & bit), max(0, size - (body[12] >> 4) * 4))
    if proto == 17 and len(body) >= 8:
        sport, dport = struct.unpack("!HH", body[:4])
        return ("udp", src, sport, dst, dport, "", max(0, size - 8))
    if proto in (1, 58) and body:
        return ("icmp-%d" % body[0], src, 0, dst, 0, "", size)
    return ("ip-%d" % proto, src, 0, dst, 0, "", size)


def sockets():
    """Local port -> (program, state, remote port, kind of peer) for every TCP and UDP socket that does not end on this machine. SYN-SENT is a dial under way."""
    out = {}
    said = subprocess.run(["ss", "-tunapH"], capture_output=True, text=True).stdout
    for line in said.splitlines():
        f = line.split()
        if len(f) < 6 or f[1] in ("LISTEN", "UNCONN"):
            continue
        peer = f[5].rsplit(":", 1)[0].strip("[]").split("%")[0]
        try:
            if ipaddress.ip_address(peer).is_loopback:
                continue
        except ValueError:
            continue
        who = re.search(r'\(\("([^"]{1,40})"', line)
        out[int(f[4].rsplit(":", 1)[1])] = (who.group(1) if who else "", f[1], int(f[5].rsplit(":", 1)[1]), kind(peer))
    return out


def agents():
    """How many of the machine's Cloud agents run. More than one, and a wake says nothing about a pause."""
    n = 0
    for p in glob.glob("/proc/[0-9]*/cmdline"):
        try:
            with open(p, "rb") as f:
                argv = f.read().split(b"\0")
        except OSError:
            continue
        n += os.path.basename(argv[0]) == b"bun" and len(argv) > 1 and argv[1].endswith(b"/.cmux/cloud-v2/agent.js")
    return n


def run(cmd):
    return subprocess.run(["bash", "-c", cmd], capture_output=True, text=True, timeout=10).returncode


def quiet():
    """What the platform's announcement does (cmux-platform PauseWatchdogHold.ts), some seconds earlier."""
    run(f"date +%s > {MARK}; chmod 644 {MARK}")
    run("systemctl kill -s USR1 --kill-who=main cloud-ts-machine.service")
    for d in glob.glob("/run/user/[0-9]*"):
        uid = os.path.basename(d)
        run(f'h=$(getent passwd {uid} | cut -d: -f6); b=$h/.local/bin/acpmux; [ -x "$b" ] || b=/opt/cmux/current/bin/acpmux; '
            f"XDG_RUNTIME_DIR={d} setpriv --reuid={uid} --regid=$(id -g {uid}) --init-groups timeout 2 $b daemon watchdog-hold --json")


def stand_in(said):
    """The announcement's signal to the agent (`systemctl kill -s USR1`) does `said` instead; everything else is systemctl's."""
    with open(STAND_IN, "x") as f:
        f.write(f'#!/bin/sh\nif [ "$1 $2 $3" = "kill -s USR1" ]; then {said}; fi\nexec /usr/bin/systemctl "$@"\n')
    os.chmod(STAND_IN, 0o755)


def prepare(variant):
    if variant in ("settled", "cut"):
        quiet()
    if variant == "cut":
        run("ss -K state connected not dst 127.0.0.0/8 and not dst [::1]")
        for ipt in ("iptables", "ip6tables"):
            run(f"{ipt} -I OUTPUT ! -o lo -p tcp --syn -j REJECT")
    if variant == "dialing":
        # The agent's link ends a moment before the pause and no answer to its next dial gets through: the machine
        # freezes with a connection attempt under way, which park() does not close.
        time.sleep(DIAL_AT)
        for ipt in ("iptables", "ip6tables"):
            run(f"{ipt} -I INPUT ! -i lo -p tcp --sport 443 --tcp-flags SYN,ACK SYN,ACK -j DROP")
        run("ss -K state connected dport = 443")
    if variant == "unheard" and not os.path.isdir(MARK):
        # The announcement gets lost: the mark cannot be written, and the signal is not sent.
        run(f"mkdir -p /run/lab-mark && touch -d @1000 /run/lab-mark && rm -f {MARK} && mv -T /run/lab-mark {MARK}")
        stand_in("exit 1")
    if variant == "hung" and not os.path.exists(STAND_IN):
        # The agent is told at once, and only then does the announcement hang.
        stand_in('/usr/bin/systemctl "$@"; sleep 35; exit 0')


def restore(variant):
    if variant == "cut":
        for ipt in ("iptables", "ip6tables"):
            run(f"while {ipt} -D OUTPUT ! -o lo -p tcp --syn -j REJECT; do :; done")
    if variant == "dialing":
        for ipt in ("iptables", "ip6tables"):
            run(f"while {ipt} -D INPUT ! -i lo -p tcp --sport 443 --tcp-flags SYN,ACK SYN,ACK -j DROP; do :; done")


def silence(seen, connection, wall, boot):
    """Milliseconds since this connection's last packet, or None at its first. Across a freeze only one of the clocks may
    have moved on, so the larger step counts."""
    was, seen[connection] = seen.get(connection), (wall, boot)
    return None if was is None else round(max(wall - was[0], boot - was[1]) * 1000)


def links(held, seen, wall, boot):
    """Every connection as the machine froze: who holds it, its ports, and how long it had been silent (None: since before the recorder)."""
    out = []
    for mine, (who, state, theirs, peer) in sorted(held.items()):
        at = seen.get(("tcp", mine, theirs)) or seen.get(("udp", mine, theirs))
        out.append({"who": who, "state": state, "local": mine, "port": theirs, "peer": peer,
                    "silent_ms": None if at is None else round(max(wall - at[0], boot - at[1]) * 1000)})
    return out


def record(variant, seconds, open_at, path):
    s = socket.socket(socket.AF_PACKET, socket.SOCK_RAW, socket.ntohs(3))
    s.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 4 << 20)
    began, up = time.time(), time.clock_gettime(time.CLOCK_BOOTTIME)
    child = os.fork()
    if child == 0:
        try:
            prepare(variant)
        except Exception as e:
            print("prepare:", e, file=sys.stderr)
        os._exit(0)
    owners, open_now, looked, running, seen = {}, {}, 0.0, agents(), {}
    last, gap = collections.deque(maxlen=14), None
    wall, boot = began, up

    def entry(at, frame, out):
        p = parse(frame)
        if p is None:
            return None
        proto, src, sport, dst, dport, flags, size = p
        mine, theirs, peer = (sport, dport, dst) if out else (dport, sport, src)
        return {"ms": round((at - began) * 1000), "dir": "out" if out else "in", "proto": proto, "port": theirs, "local": mine, "flags": flags, "len": size,
                "peer": kind(peer) if peer else "", "who": owners.get(mine, ""),
                "silent_ms": silence(seen, (proto, mine, theirs), at, time.clock_gettime(time.CLOCK_BOOTTIME))}

    def close():
        print(json.dumps(gap), file=f, flush=True)

    with open(path, "w") as f:
        while time.time() - began < seconds:
            if open_at and time.time() - began > open_at:
                restore(variant)
                open_at = 0
            ready = select.select([s], [], [], 0.02)[0]
            w, b = time.time(), time.clock_gettime(time.CLOCK_BOOTTIME)
            step = max(w - wall, b - boot)
            if step > 0.7:
                if gap:
                    close()
                held = collections.Counter(f"{who or '?'} {state}" for who, state, _, _ in open_now.values())
                gap = {"from_ms": round((wall - began) * 1000), "to_ms": round((w - began) * 1000), "slept_ms": round(step * 1000), "open": dict(held), "links": links(open_now, seen, wall, boot), "agents": running, "before": list(last), "after": []}
            wall, boot = w, b
            while ready:
                try:
                    frame, addr = s.recvfrom(256, socket.MSG_DONTWAIT)
                except BlockingIOError:
                    break
                if addr[0] == "lo":
                    continue
                e = entry(time.time(), frame, addr[2] == socket.PACKET_OUTGOING)
                if e is None:
                    continue
                if gap and len(gap["after"]) < 10:
                    gap["after"].append(e)
                last.append(e)
            if gap and w - began - gap["to_ms"] / 1000 > 1:
                close()
                gap = None
            if w - looked > 0.4:
                looked, open_now, running = w, sockets(), agents()
                owners.update({port: who for port, (who, _, _, _) in open_now.items() if who})
        if gap:
            close()
    restore(variant)


if __name__ == "__main__":
    mark = sys.argv[4] + ".pid"  # who to stop: the journey ends this process by its number
    with open(mark, "w") as f:
        f.write(str(os.getpid()))
    record(sys.argv[1], float(sys.argv[2]), float(sys.argv[3]), sys.argv[4])
    os.unlink(mark)
