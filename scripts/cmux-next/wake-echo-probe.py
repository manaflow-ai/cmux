#!/usr/bin/env python3
"""Guest-side probe for the wake-echo harness (cloud-wake-echo.ts, hq#21300).

  wake-echo-probe.py setup DIR CMUX_TUI NETHOST NETPORT
      find the guest's cmux-tui terminal daemon socket (or start an own one, labelled), make a `cat` terminal in it,
      write DIR/config.json, run the whole sequence once as a dry run, and print one JSON line (`@@setup {...}`).
  wake-echo-probe.py run DIR
      the long-lived probe: a 50 ms tick. When the tick gap after a pause shows up and DIR/arm names a cycle, it runs
      the sequence once and writes DIR/result.<seq>.json (marks are guest wall-clock epoch ms; the runner puts them
      on its own clock by an offset it measures).

The sequence, from the first tick after the gap (resumed_wall):
  net:    a new TCP connect (1 s timeout each) to NETADDR:NETPORT every 50 ms, side by side, until one succeeds ->
          net_up_at (one connect at a time read +1.0 s whenever the first SYN went out before the network was back
          and waited out its own timeout: run 45481652567, net_up 1.03 s on most cycles). NETADDR is
          NETHOST resolved once at setup: a name resolved after the wake waited out the resolver's 5 s timeout on
          a query sent before the network was back (run 45475656502: net_up +5.0 s on every cycle). The resolve is
          timed apart in its own thread -> dns_at (a mark, not a phase).
  daemon: a NEW unix connection: identify, set-client-info {name: wake-probe, kind: tui}, attach-surface -> pty_attach_at
          at the attach's ok reply; then `send` one marker character -> input_at; the first `output` event carrying
          the marker -> echo_at (echo_any_at: the first output event of any kind after the send).
Protocol client copied from split-latency-bench.py (Conn).
"""
import base64
import struct
import json
import os
import socket
import subprocess
import sys
import threading
import time


def now_ms():
    return time.time() * 1000.0


class Conn:
    def __init__(self, path, timeout=5):
        self.s = socket.socket(socket.AF_UNIX)
        self.s.settimeout(timeout)
        self.s.connect(path)
        self.buf = b""
        self.n = 0
        self.stash = {}

    def send(self, obj):
        self.n += 1
        self.s.sendall((json.dumps(dict(obj, id=self.n)) + "\n").encode())
        return self.n

    def line(self, timeout=30):
        self.s.settimeout(timeout)
        while b"\n" not in self.buf:
            chunk = self.s.recv(1 << 20)
            if not chunk:
                raise EOFError("daemon closed the connection")
            self.buf += chunk
        raw, self.buf = self.buf.split(b"\n", 1)
        return json.loads(raw)

    def reply(self, rid, timeout=30):
        if rid in self.stash:
            return self.stash.pop(rid)
        deadline = time.monotonic() + timeout
        while True:
            m = self.line(max(0.1, deadline - time.monotonic()))
            if "ok" in m or "error" in m:
                if m.get("id") == rid:
                    return m
                self.stash[m.get("id")] = m

    def peer_pid(self):
        try:
            return struct.unpack("3i", self.s.getsockopt(socket.SOL_SOCKET, socket.SO_PEERCRED, struct.calcsize("3i")))[0]
        except Exception:
            return None

    def close(self):
        try:
            self.s.close()
        except Exception:
            pass


def proc_start(pid):
    """The process's start time in clock ticks after boot (/proc/PID/stat field 22): same pid and start, same process."""
    try:
        with open("/proc/%d/stat" % pid) as f:
            return int(f.read().rsplit(")", 1)[1].split()[19])
    except Exception:
        return None


def daemon_id(c):
    pid = c.peer_pid()
    return {"pid": pid, "start": proc_start(pid) if pid else None}


def make_terminal(c):
    """A new workspace with one `cat` terminal in it; returns its surface id."""
    ws = c.reply(c.send({"cmd": "create-workspace", "name": "wake-echo"}), 15)
    if not ws.get("ok"):
        raise RuntimeError("create-workspace: %s" % json.dumps(ws)[:300])
    term = c.reply(c.send({"cmd": "create-terminal", "key": ws["data"]["key"], "argv": ["/bin/cat"], "cols": 80, "rows": 24}), 15)
    if not term.get("ok"):
        raise RuntimeError("create-terminal: %s" % json.dumps(term)[:300])
    return term["data"]["surface"]


def payload_has(m, marker):
    """Whether an output event's payload carries the marker (base64 payloads are decoded first)."""
    for k, v in m.items():
        if k in ("event", "surface", "id", "seq", "terminal_id") or not isinstance(v, str):
            continue
        try:
            text = base64.b64decode(v, validate=True).decode("utf-8", "replace")
        except Exception:
            text = v
        if marker in text:
            return True
    return False


def sequence(cfg, marker, deadline_s=60.0):
    """One wake's marks (epoch ms, guest wall clock) and, when something failed, `error` naming the stage."""
    marks = {"marker": marker}
    deadline = time.monotonic() + deadline_s

    def dns():
        try:
            socket.getaddrinfo(cfg["nethost"], cfg["netport"], proto=socket.IPPROTO_TCP)
            marks["dns_at"] = now_ms()
        except Exception as e:  # noqa: BLE001
            marks["dns_error"] = type(e).__name__ + ": " + str(e)[:80]

    threading.Thread(target=dns, daemon=True).start()

    up = threading.Event()
    lock = threading.Lock()

    def attempt():
        try:
            s = socket.create_connection((cfg.get("netaddr") or cfg["nethost"], cfg["netport"]), timeout=1.0)
            at = now_ms()
            s.close()
            with lock:
                if not up.is_set():
                    marks["net_up_at"] = at
                    up.set()
        except Exception as e:  # noqa: BLE001
            marks["net_last_error"] = type(e).__name__ + ": " + str(e)[:80]

    def net():
        tries = 0
        while time.monotonic() < deadline and not up.is_set():
            threading.Thread(target=attempt, daemon=True).start()
            tries += 1
            up.wait(0.05)
        marks["net_tries"] = tries
        if not up.wait(1.5):
            marks["net_error"] = "no TCP connect to %s:%s in %.0f s (%s)" % (cfg["nethost"], cfg["netport"], deadline_s, marks.get("net_last_error"))

    t = threading.Thread(target=net, daemon=True)
    t.start()
    c = None
    stage = "connect"
    try:
        while True:
            try:
                c = Conn(cfg["socket"])
                break
            except Exception as e:  # noqa: BLE001
                if time.monotonic() > deadline:
                    raise RuntimeError("daemon socket: %s" % e)
                time.sleep(0.02)
        marks["conn_at"] = now_ms()
        marks["daemon"] = daemon_id(c)
        stage = "handshake"
        i1 = c.send({"cmd": "identify"})
        i2 = c.send({"cmd": "set-client-info", "name": "wake-probe", "kind": "tui"})
        r1 = c.reply(i1, 30)
        r2 = c.reply(i2, 30)
        marks["handshake_at"] = now_ms()
        if not r1.get("ok") or not r2.get("ok"):
            raise RuntimeError("handshake refused: %s %s" % (json.dumps(r1)[:200], json.dumps(r2)[:200]))
        stage = "attach"
        aid = c.send({"cmd": "attach-surface", "surface": cfg["surface"], "mode": "bytes"})
        while True:
            m = c.line(max(0.1, deadline - time.monotonic()))
            if m.get("id") == aid and ("ok" in m or "error" in m):
                if not m.get("ok"):
                    if "unknown surface" in str(m.get("error")):
                        marks["surface_lost"] = surface_lost(c, cfg)
                    raise RuntimeError("attach refused: %s" % json.dumps(m)[:300])
                marks["pty_attach_at"] = now_ms()
                break
        stage = "send"
        marks["input_at"] = now_ms()
        sid = c.send({"cmd": "send", "surface": cfg["surface"], "text": marker})
        seen = []
        while True:
            m = c.line(max(0.1, deadline - time.monotonic()))
            if m.get("id") == sid and ("ok" in m or "error" in m):
                marks["send_reply_at"] = now_ms()
                if not m.get("ok"):
                    raise RuntimeError("send refused: %s" % json.dumps(m)[:300])
                continue
            if m.get("event") == "output" and (m.get("surface") in (None, cfg["surface"])):
                at = now_ms()
                marks.setdefault("echo_any_at", at)
                if payload_has(m, marker):
                    marks["echo_at"] = at
                    break
            elif len(seen) < 6:
                seen.append(str(m.get("event") or m.get("id"))[:30])
        marks["other_events"] = seen
    except Exception as e:  # noqa: BLE001
        marks["error"] = "%s: %s: %s" % (stage, type(e).__name__, str(e)[:300])
        if stage == "send" and "echo_any_at" in marks:
            marks["error"] += " (an output event arrived but none carried the marker)"
    finally:
        if c:
            c.close()
    t.join(max(0.0, deadline - time.monotonic()))
    if "net_up_at" not in marks and "net_error" in marks:
        marks.setdefault("error", marks["net_error"])
    return marks


def surface_lost(c, cfg):
    """Evidence when the daemon no longer knows the probe's terminal: whether it is the same daemon process as at
    setup, what workspaces it lists now, and a new terminal (config.json updated) so later cycles still measure."""
    ev = {"surface": cfg["surface"], "setup_daemon": cfg.get("daemon"), "daemon_now": daemon_id(c)}
    ev["same_daemon"] = ev["setup_daemon"] == ev["daemon_now"]
    try:
        r = c.reply(c.send({"cmd": "list-workspaces"}), 10)
        ev["workspaces"] = json.dumps(r.get("data"))[:1500]
    except Exception as e:  # noqa: BLE001
        ev["workspaces"] = "unread: %s" % e
    try:
        ev["new_surface"] = make_terminal(c)
        cfg2 = dict(cfg, surface=ev["new_surface"], daemon=ev["daemon_now"])
        tmp = os.path.join(cfg["dir"], "config.json.tmp")
        with open(tmp, "w") as f:
            json.dump(cfg2, f)
        os.rename(tmp, os.path.join(cfg["dir"], "config.json"))
    except Exception as e:  # noqa: BLE001
        ev["new_surface_error"] = "%s: %s" % (type(e).__name__, str(e)[:200])
    return ev


def daemon_ok(path):
    try:
        c = Conn(path, timeout=3)
        try:
            r = c.reply(c.send({"cmd": "list-workspaces"}), 3)
            return bool(r.get("ok"))
        finally:
            c.close()
    except Exception:
        return False


def sh(cmd, timeout=15, env=None):
    try:
        p = subprocess.run(cmd, shell=isinstance(cmd, str), capture_output=True, text=True, timeout=timeout, env=env)
        return p.returncode, p.stdout, p.stderr
    except Exception as e:  # noqa: BLE001
        return 1, "", str(e)


def candidates(binary, diag):
    out = []
    rc, so, se = sh([binary, "server", "status", "--json"])
    diag.append("server status --json rc=%s out=%s err=%s" % (rc, so.strip()[:200], se.strip()[:200]))
    try:
        st = json.loads(so)
        p = st.get("socket") or st.get("socket_path")
        if p:
            out.append(p)
    except Exception:
        pass
    rc, so, _ = sh("ss -xlnH 2>/dev/null; ss -xln 2>/dev/null")
    for tok in so.split():
        if tok.startswith("/") and "cmux" in tok and tok not in out:
            out.append(tok)
    return out


def setup(directory, binary, nethost, netport):
    os.makedirs(directory, exist_ok=True)
    diag = []
    daemon = "guest"
    sockets = candidates(binary, diag)
    diag.append("candidates %s" % sockets)
    path = next((p for p in sockets if daemon_ok(p)), None)
    if not path:
        daemon = "own (no guest daemon socket answered list-workspaces)"
        env = dict(os.environ, XDG_RUNTIME_DIR=os.path.join(directory, "run"), XDG_STATE_HOME=os.path.join(directory, "state"))
        os.makedirs(env["XDG_RUNTIME_DIR"], mode=0o700, exist_ok=True)
        subprocess.Popen([binary, "server", "start", "--session", "wake-echo"], env=env, stdout=open(os.path.join(directory, "daemon.log"), "w"), stderr=subprocess.STDOUT, start_new_session=True)
        end = time.monotonic() + 30
        while time.monotonic() < end and not path:
            rc, so, se = sh([binary, "server", "status", "--session", "wake-echo", "--json"], env=env)
            try:
                st = json.loads(so)
                p = st.get("socket") or st.get("socket_path")
                if p and daemon_ok(p):
                    path = p
            except Exception:
                pass
            time.sleep(0.2)
    if not path:
        print("@@setup " + json.dumps({"ok": False, "error": "no cmux-tui daemon socket found or started", "diag": diag}))
        return 1
    c = Conn(path)
    try:
        ident = c.reply(c.send({"cmd": "identify"}), 10).get("data") or {}
        daemon_proc = daemon_id(c)
        surface = make_terminal(c)
    except Exception as e:  # noqa: BLE001
        print("@@setup " + json.dumps({"ok": False, "error": "%s: %s" % (type(e).__name__, e), "socket": path, "diag": diag}))
        return 1
    finally:
        c.close()
    try:
        netaddr = socket.getaddrinfo(nethost, netport, proto=socket.IPPROTO_TCP)[0][4][0]
    except Exception as e:  # noqa: BLE001
        print("@@setup " + json.dumps({"ok": False, "error": "resolve %s: %s" % (nethost, e), "diag": diag}))
        return 1
    cfg = {"dir": directory, "socket": path, "surface": surface, "daemon": daemon_proc, "nethost": nethost, "netaddr": netaddr, "netport": netport}
    with open(os.path.join(directory, "config.json"), "w") as f:
        json.dump(cfg, f)
    dry = sequence(cfg, "0", 20.0)
    print("@@setup " + json.dumps({"ok": "error" not in dry, "daemon": daemon, "socket": path, "surface": surface, "daemon_proc": daemon_proc, "netaddr": netaddr, "version": ident.get("version"), "protocol": ident.get("protocol"), "capabilities": sorted(ident.get("capabilities") or [])[:60], "dry_run": dry, "diag": diag}))
    return 0 if "error" not in dry else 1



def woke_by(resumed_wall, limit=6):
    """TCP connections that received data near the resume (ss lastrcv), closest to it first: the inbound flow that woke a
    paused VM. A Freestyle VM wakes on any inbound packet, even one the firewall drops (cmux-platform
    docs/vm-mesh/DESIGN.md Q13), so a machine that reads paused can run again within seconds of the pause."""
    _, out, _ = sh(["ss", "-H", "-tnpi"], timeout=3)
    age = now_ms() - resumed_wall
    rows, head = [], None
    for line in (out or "").splitlines():
        if not line.startswith((" ", "\t")):
            head = line.split()
            continue
        if not head or len(head) < 5:
            continue
        rcv = None
        for tok in line.split():
            if tok.startswith("lastrcv:"):
                try:
                    rcv = int(tok[8:])
                except ValueError:
                    rcv = None
        if rcv is None or rcv > age + 2000:
            continue
        proc = head[5] if len(head) > 5 else ""
        rows.append({"state": head[0], "local": head[3], "peer": head[4], "proc": proc[:80], "rcv_after_resume_ms": int(age - rcv)})
        head = None
    rows.sort(key=lambda r: abs(r["rcv_after_resume_ms"]))
    return rows[:limit]



def pkt_summary(frame, ifname):
    """One line per packet: proto src>dst len. Ethernet or raw IP (tun), IPv4 or IPv6; ARP named."""
    off = 0
    if len(frame) >= 14 and not ifname.startswith(("tun", "wg", "tailscale")):
        et = struct.unpack("!H", frame[12:14])[0]
        if et == 0x0806:
            return "arp %s" % ifname
        off = 14
    b = frame[off:]
    if not b:
        return "? %s" % ifname
    v = b[0] >> 4
    if v == 4 and len(b) >= 20:
        ihl = (b[0] & 15) * 4
        pr, src, dst = b[9], socket.inet_ntop(socket.AF_INET, b[12:16]), socket.inet_ntop(socket.AF_INET, b[16:20])
        l4 = b[ihl:]
    elif v == 6 and len(b) >= 40:
        pr, src, dst = b[6], "[%s]" % socket.inet_ntop(socket.AF_INET6, b[8:24]), "[%s]" % socket.inet_ntop(socket.AF_INET6, b[24:40])
        l4 = b[40:]
    else:
        return "? %s" % ifname
    name = {6: "tcp", 17: "udp", 1: "icmp", 58: "icmp6"}.get(pr, "ip%d" % pr)
    if pr in (6, 17) and len(l4) >= 4:
        sp, dp = struct.unpack("!HH", l4[:4])
        flags = ""
        if pr == 6 and len(l4) >= 14:
            f = l4[13]
            flags = " " + "".join(c for c, bit in (("S", 2), ("F", 1), ("R", 4), ("P", 8)) if f & bit)
        return "%s %s:%d>%s:%d len %d%s %s" % (name, src, sp, dst, dp, len(b), flags.rstrip(), ifname)
    return "%s %s>%s len %d %s" % (name, src, dst, len(b), ifname)


def port_procs():
    """Local port -> process for every TCP/UDP socket, so a packet's sender is named (run 46219768674 #0: an
    outbound 443 send to a Cloudflare address quiet() had not closed, from a process the sniffer could not name)."""
    out = {}
    _, so, _ = sh(["ss", "-H", "-tuanp"], timeout=3)
    for line in so.splitlines():
        f = line.split()
        if len(f) < 6 or "users:" not in line:
            continue
        port = f[4].rpartition(":")[2]
        name = line[line.index("users:"):].split('"')
        if len(name) > 1 and port.isdigit():
            out.setdefault(port, name[1])
    return out


def sniff(directory):
    """Root, beside the probe: every packet in and out (AF_PACKET), and on a tick gap (the guest ran again) the
    first packets after the resume in the kernel's order, to sniff.log. A Freestyle VM wakes on any inbound packet
    (cmux-platform docs/vm-mesh/DESIGN.md Q13): an inbound packet ahead of any outbound one after the resume is
    what woke a machine that reads paused; one after the guest's own send is only a reply."""
    log = open(os.path.join(directory, "sniff.log"), "a", buffering=1)
    s = socket.socket(socket.AF_PACKET, socket.SOCK_RAW, socket.ntohs(0x0003))
    s.settimeout(0.05)
    lw = now_ms()
    pending = None  # (resumed_wall, gap_ms, packets)
    while True:
        try:
            frame, addr = s.recvfrom(256)
        except socket.timeout:
            frame, addr = None, None
        w = now_ms()
        if w - lw > 1000 and pending is None:
            pending = (w, w - lw, [])
        lw = w
        if frame is not None and addr[0] != "lo":
            direction = "out" if addr[2] == socket.PACKET_OUTGOING else "in"
            if pending is not None:
                pending[2].append([w - pending[0], direction, pkt_summary(frame, addr[0])])
        if pending is not None and (len(pending[2]) >= 40 or w - pending[0] > 3000):
            log.write(json.dumps({"resumed_wall": pending[0], "gap_ms": pending[1], "pkts": pending[2], "procs": port_procs()}) + "\n")
            pending = None
            lw = now_ms()


QUIET_TAG = "cmux-wake-echo-quiet"


def unquiet():
    """Drop every rule quiet() added (by its comment), v4 and v6."""
    n = 0
    for tool in ("iptables", "ip6tables"):
        for _ in range(64):
            _, out, _ = sh([tool, "-S", "OUTPUT"], timeout=5)
            rule = next((l for l in out.splitlines() if QUIET_TAG in l), None)
            if not rule:
                break
            sh([tool] + rule.replace("-A OUTPUT", "-D OUTPUT", 1).split(), timeout=5)
            n += 1
    return n


def quiet(nethost):
    """Rejects every new outbound TCP 443 connection except to the API host the probe uses, and closes the open
    ones, until unquiet(); so a pause can hold with no peer able to send the machine a packet. Run 46219768674
    closed only cmux-tui's flows and the guest opened 443 to other Cloudflare addresses within the hold. Run 46234307273
    closed cmux-rd's link too and the platform's machine reads failed for 180 s a cycle: SPARE's processes keep their
    flows, and the reject matches only the closed processes' cgroups (all new 443 when one shares SPARE's cgroup)."""
    import socket as so
    keep = set()
    try:
        keep = {a[4][0] for a in so.getaddrinfo(nethost, 443)}
    except Exception:  # noqa: BLE001
        pass
    unquiet()
    _, out, _ = sh(["ss", "-H", "-tnp", "state", "established"], timeout=5)
    closed, kept, groups, spare_groups = [], [], set(), set()
    for line in out.splitlines():
        f = line.split()
        if len(f) < 4:
            continue
        host, _, port = f[3].rpartition(":")
        host = host.strip("[]")
        if port != "443" or host in keep:
            continue
        who = line[line.index("users:"):].split('"')[1] if "users:" in line else "?"
        pid = line.split("pid=", 1)[1].split(",", 1)[0] if "pid=" in line else ""
        cg = cgroup_of(pid)
        if who in SPARE:
            kept.append(host + " " + who)
            spare_groups.add(cg)
            continue
        closed.append((host, f[2], who))
        groups.add(cg)
    shared = bool(groups & spare_groups) or "" in groups
    for tool, fam in (("iptables", 4), ("ip6tables", 6)):
        for h in sorted(k for k in keep if (":" in k) == (fam == 6)):
            sh([tool, "-I", "OUTPUT", "-d", h, "-p", "tcp", "--dport", "443", "-m", "comment", "--comment", QUIET_TAG, "-j", "ACCEPT"], timeout=5)
        base = [tool, "-A", "OUTPUT", "-p", "tcp", "--dport", "443", "-m", "conntrack", "--ctstate", "NEW"]
        for g in ([None] if shared else sorted(groups)):
            sh(base + ([] if g is None else ["-m", "cgroup", "--path", g]) + ["-m", "comment", "--comment", QUIET_TAG, "-j", "REJECT"], timeout=5)
    for host, local, _ in closed:
        lport = local.rpartition(":")[2]
        sh(["ss", "-K", "dst", host, "dport", "=", ":443", "sport", "=", ":" + lport], timeout=5)
    return {"closed": sorted({h + " " + w for h, _, w in closed}), "kept": sorted(set(kept)),
            "reject": "all new 443" if shared else sorted(groups)}


SPARE = {"cmux-rd", "cmux-vm-agent"}


def cgroup_of(pid):
    """The process's cgroup v2 path, as iptables' cgroup match takes it ('' when unread)."""
    try:
        with open("/proc/%s/cgroup" % pid) as f:
            for l in f:
                if l.startswith("0::"):
                    return l[3:].strip().lstrip("/")
    except Exception:  # noqa: BLE001
        pass
    return ""


def run(directory):
    with open(os.path.join(directory, "config.json")) as f:
        cfg = json.load(f)
    arm_path = os.path.join(directory, "arm")
    log = open(os.path.join(directory, "gaps.log"), "a", buffering=1)
    lw, lm = now_ms(), time.monotonic() * 1000
    while True:
        time.sleep(0.05)
        w, m = now_ms(), time.monotonic() * 1000
        dw, dm = w - lw, m - lm
        if dw > 1000 or dm > 1000 or abs(dw - dm) > 500:
            gap = {"prev_wall": lw, "resumed_wall": w, "wall_gap": dw, "mono_gap": dm}
            try:
                gap["woke_by"] = woke_by(w)
            except Exception as e:
                gap["woke_by_error"] = str(e)[:200]
            arm = None
            try:
                with open(arm_path) as f:
                    arm = json.load(f)
            except Exception:
                arm = None
            # A stall shorter than the cycle's hold (the guest slowed while the machine read pausing) is not the
            # pause: it stays armed for the real gap (run 45488380864: 4 cycles fired on 1.4-4.0 s stalls before
            # the wake). The pause lasts at least the hold, by the guest's wall clock.
            if arm and dw < float(arm.get("min_gap_ms", 0)):
                log.write(json.dumps(dict(gap, armed=True, skipped="gap under min_gap_ms %s" % arm.get("min_gap_ms"))) + "\n")
                arm = None
            elif arm:
                try:
                    os.unlink(arm_path)
                except Exception:
                    pass
            log.write(json.dumps(dict(gap, armed=arm is not None)) + "\n")
            if arm:
                with open(os.path.join(directory, "config.json")) as f:
                    cfg = json.load(f)
                res = dict(gap, seq=arm["seq"])
                res.update(sequence(cfg, arm["marker"], 90.0))
                tmp = os.path.join(directory, "result.%s.json.tmp" % arm["seq"])
                with open(tmp, "w") as f:
                    json.dump(res, f)
                os.rename(tmp, os.path.join(directory, "result.%s.json" % arm["seq"]))
            w, m = now_ms(), time.monotonic() * 1000
        lw, lm = w, m


if __name__ == "__main__":
    if sys.argv[1] == "setup":
        sys.exit(setup(sys.argv[2], sys.argv[3], sys.argv[4], int(sys.argv[5])))
    if sys.argv[1] == "quiet":
        print("@@quiet " + json.dumps(quiet(sys.argv[2])))
        sys.exit(0)
    if sys.argv[1] == "unquiet":
        print("@@unquiet %d" % unquiet())
        sys.exit(0)
    if sys.argv[1] == "sniff":
        sniff(sys.argv[2])
        sys.exit(0)
    run(sys.argv[2])
