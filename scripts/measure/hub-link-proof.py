#!/usr/bin/env python3
"""Proof for the AutoCloud hub: a client's links to the fleet are one hub link, and lanes on 3+ machines still work.

Leo, 2026-12-01 02:12Z: "clearly we need to be doing this for autocloud" (answering: move the hub, the per-machine
links and the Freestyle relay, onto one of our owned servers, so his Mac keeps a single link to that hub).
Measured on his Mac at 02:08Z: 108 ssh clients, 55 of them acpmux ControlMasters (one per machine) and 29
ssh_carry.py serve children (Freestyle VM sessions).

What a "link" is here: a distinct remote host this client holds an established connection to, from an ssh client
process (any `ssh` that is not sshd: masters, `-W` tunnels, ssh_carry children) or from an acpmux-family process
(the daemon, `acpmux machine broker-forward`, carriers). Several sockets to one host are one link; the socket
count is reported beside it. Loopback is never a link. Hosts named by `--hub` (a name, an address or a CIDR) are
the hub; every other remote host is a fleet link.

  count   one snapshot of this client: ssh clients by destination, ssh_carry children, acpmux sockets by remote,
          hub links, fleet links. Read-only (ps/proc or lsof); safe on a person's Mac.
  drive   start one throwaway chat on each `--machine` (`acpmux new --machine H --ephemeral --policy deny-all`),
          ask it to echo a nonce, check the reply, and let it delete itself. Never touches a running lane.
  prove   count, then drive while sampling the counts every `--sample` seconds, then count again. PASS (exit 0)
          when at least `--min-machines` machines answered and the peak fleet links stayed at or under
          `--max-fleet-links` (default 0) and the peak hub links at or under `--max-hub-links` (default 1).
          FAIL exits 1; a run that could not judge (fewer machines given than the minimum) exits 2.

Examples:
  python3 scripts/measure/hub-link-proof.py count --hub HUBHOST
  python3 scripts/measure/hub-link-proof.py prove --hub HUBHOST --machine machine-a --machine machine-b \\
      --machine machine-c --json
Prints one JSON object with --json, else a few HUBPROOF lines.
"""
import argparse
import concurrent.futures as cf
import ipaddress
import json
import os
import re
import secrets
import shutil
import socket
import subprocess
import sys
import threading
import time

SSH_NAMES = {"ssh"}
ACPMUX_RE = re.compile(r"(^|/)(acpmux|cmux-acpmux|acpmuxd)(\s|$)")
CARRY_RE = re.compile(r"ssh_carry(\.py)?\b")
# ssh options that take a value (OpenSSH 9): the destination is the first word that is not one of these or its value.
SSH_VALUE_OPTS = set("BbcDEeFIiJLlmOoPpQRSWw")


# ---------- pure parsing (tested in tests/hub-link-proof.test.py) ----------

def ssh_destination(argv):
    """The host an ssh argv reaches: the `-W host:port` target's carrier host is the destination word; a master
    (`-M`/`-N`) and a tunnel both name it as the first non-option word. `-o HostName=` wins when set. None when
    the argv has none (a `-O check` control command still names it, so it counts)."""
    dest = None
    hostname = None
    i = 1
    while i < len(argv):
        a = argv[i]
        if a == "--":
            if i + 1 < len(argv):
                dest = argv[i + 1]
            break
        if a.startswith("-") and len(a) > 1:
            letters = a[1:]
            for j, ch in enumerate(letters):
                if ch in SSH_VALUE_OPTS:
                    val = letters[j + 1:] or (argv[i + 1] if i + 1 < len(argv) else "")
                    if not letters[j + 1:]:
                        i += 1
                    if ch == "o":
                        m = re.match(r"(?i)hostname[= ](.+)", val)
                        if m:
                            hostname = m.group(1).strip()
                    break
            i += 1
            continue
        dest = a
        break
    if dest is None:
        return hostname
    if dest.startswith("ssh://"):
        dest = dest[len("ssh://"):].split("/", 1)[0]
        dest = re.sub(r":\d+$", "", dest)
    if "@" in dest:
        dest = dest.split("@", 1)[1]
    return hostname or dest


def classify_ssh(argv):
    """master, tunnel, control (a -O command) or session."""
    joined = " ".join(argv)
    if re.search(r"(^|\s)-O\s?\w", joined):
        return "control"
    if re.search(r"(^|\s)-W\s?\S", joined):
        return "tunnel"
    if re.search(r"(^|\s)-\w*M", joined) or "ControlMaster=yes" in joined:
        return "master"
    return "session"


def parse_proc_net(text, v6):
    """/proc/net/tcp{,6} lines: {inode: (remote_ip, remote_port)} for ESTABLISHED (state 01) sockets."""
    out = {}
    for line in text.splitlines()[1:]:
        f = line.split()
        if len(f) < 10 or f[3] != "01":
            continue
        rip, rport = f[2].split(":")
        out[f[9]] = (hex_ip(rip, v6), int(rport, 16))
    return out


def hex_ip(h, v6):
    raw = bytes.fromhex(h)
    if not v6:
        return str(ipaddress.IPv4Address(raw[::-1]))
    # four little-endian 32-bit words
    b = b"".join(raw[i:i + 4][::-1] for i in range(0, 16, 4))
    addr = ipaddress.IPv6Address(b)
    return str(addr.ipv4_mapped) if addr.ipv4_mapped else str(addr)


_LSOF_REMOTE_RE = re.compile(r"^\[?([^\]]+?)\]?:(\d+)$")


def parse_lsof(text):
    """`lsof -nP -iTCP -sTCP:ESTABLISHED -F pcn` output: [(pid, command, remote_ip, remote_port)]."""
    rows, pid, cmd = [], None, None
    match_remote = _LSOF_REMOTE_RE.match
    for line in text.splitlines():
        if not line:
            continue
        k, v = line[0], line[1:]
        if k == "p":
            pid = int(v)
        elif k == "c":
            cmd = v
        elif k == "n" and "->" in v:
            remote = v.split("->", 1)[1]
            m = match_remote(remote)
            if m:
                rows.append((pid, cmd, m.group(1), int(m.group(2))))
    return rows


def is_local(ip):
    try:
        a = ipaddress.ip_address(ip)
    except ValueError:
        return False
    return a.is_loopback or a.is_unspecified


class HubMatcher:
    """Names, addresses and CIDRs that are the hub. Names are resolved once, to every address they have."""

    def __init__(self, specs, resolve=True):
        # A spec may be "label=addr,addr,cidr": every address under one label is one hub link (one hub over IPv4
        # and IPv6, or a hub behind several addresses). A bare spec is its own label.
        self.names, self.nets = {}, []
        for spec in specs:
            label, _, rest = spec.partition("=") if "=" in spec else (spec, "", spec)
            for s in rest.split(","):
                s = s.strip()
                if not s:
                    continue
                try:
                    self.nets.append((ipaddress.ip_network(s, strict=False), label))
                    continue
                except ValueError:
                    pass
                self.names[s.lower()] = label
                if resolve:
                    try:
                        for info in socket.getaddrinfo(s, None):
                            self.nets.append((ipaddress.ip_network(info[4][0]), label))
                    except OSError:
                        pass

    def match(self, host):
        """The hub label this host is, or None."""
        if host is None:
            return None
        if host.lower() in self.names:
            return self.names[host.lower()]
        try:
            a = ipaddress.ip_address(host)
        except ValueError:
            return None
        for n, label in self.nets:
            if n.version == a.version and a in n:
                return label
        return None


def summarize(procs, sockets, hub):
    """procs: [{pid, argv}], sockets: [(pid, remote_ip, remote_port)]. One snapshot's numbers."""
    by_pid = {p["pid"]: p for p in procs}
    ssh = [p for p in procs if os.path.basename(p["argv"][0]) in SSH_NAMES]
    carry_pids = {p["pid"] for p in procs if CARRY_RE.search(" ".join(p["argv"][:3]))}
    carry_children = [p for p in ssh if p.get("ppid") in carry_pids]
    acp_pids = {p["pid"] for p in procs if ACPMUX_RE.search(p["argv"][0] + " ")}
    ssh_by_dest, ssh_kinds = {}, {}
    for p in ssh:
        d = ssh_destination(p["argv"]) or "?"
        ssh_by_dest[d] = ssh_by_dest.get(d, 0) + 1
        k = classify_ssh(p["argv"])
        ssh_kinds[k] = ssh_kinds.get(k, 0) + 1
    ssh_pids = {p["pid"] for p in ssh}
    sock_by_remote = {}
    for pid, ip, port in sockets:
        if is_local(ip):
            continue
        if pid not in acp_pids and pid not in ssh_pids and pid not in carry_pids:
            continue
        key = ip
        sock_by_remote[key] = sock_by_remote.get(key, 0) + 1
    hub_links, fleet_links = set(), set()
    for d in ssh_by_dest:
        h = hub.match(d)
        if h:
            hub_links.add("hub:" + h)
        else:
            fleet_links.add("ssh:" + d)
    for ip in sock_by_remote:
        h = hub.match(ip)
        if h:
            hub_links.add("hub:" + h)
        else:
            fleet_links.add("tcp:" + ip)
    # An ssh destination and its socket are one link when the name resolves to that address; the harness keeps both
    # spellings apart rather than guess, so a name-only ssh link and its socket can count twice: the gate is on
    # fleet links staying 0, where no double count changes the verdict.
    return {
        "sshClients": len(ssh),
        "sshKinds": ssh_kinds,
        "sshByDestination": dict(sorted(ssh_by_dest.items(), key=lambda kv: -kv[1])),
        "sshCarryServe": len(carry_pids),
        "sshCarryChildren": len(carry_children),
        "acpmuxProcesses": len(acp_pids),
        "acpmuxSocketsByRemote": dict(sorted(sock_by_remote.items(), key=lambda kv: -kv[1])),
        "hubLinks": sorted(hub_links),
        "fleetLinks": sorted(fleet_links),
        "hubLinkCount": len(hub_links),
        "fleetLinkCount": len(fleet_links),
    }


# ---------- reading this machine ----------

def read_procs_linux(proc="/proc"):
    procs = []
    try:
        with os.scandir(proc) as it:
            for entry in it:
                d = entry.name
                if not d.isdigit():
                    continue
                try:
                    cfd = os.open(f"{proc}/{d}/cmdline", os.O_RDONLY)
                    try:
                        raw_cmd = os.read(cfd, 65536)
                    finally:
                        os.close(cfd)
                except OSError:
                    continue
                if not raw_cmd:
                    continue
                argv = [a.decode("utf-8", "replace") for a in raw_cmd.split(b"\0") if a]
                if not argv:
                    continue
                try:
                    sfd = os.open(f"{proc}/{d}/stat", os.O_RDONLY)
                    try:
                        raw_stat = os.read(sfd, 4096)
                    finally:
                        os.close(sfd)
                except OSError:
                    continue
                rparen = raw_stat.rfind(b")")
                if rparen < 0:
                    continue
                fields = raw_stat[rparen + 2:].split()
                if len(fields) < 2:
                    continue
                try:
                    ppid = int(fields[1])
                except ValueError:
                    continue
                procs.append({"pid": int(d), "ppid": ppid, "argv": argv})
    except OSError:
        return []
    return procs


def read_sockets_linux(pids, proc="/proc"):
    inodes = {}
    for name, v6 in (("tcp", False), ("tcp6", True)):
        try:
            with open(f"{proc}/net/{name}") as f:
                inodes.update(parse_proc_net(f.read(), v6))
        except OSError:
            pass
    if not inodes:
        return []
    out = []
    readlink = os.readlink
    inodes_get = inodes.get
    for pid in pids:
        try:
            with os.scandir(f"{proc}/{pid}/fd") as it:
                for entry in it:
                    try:
                        t = readlink(entry.path)
                    except OSError:
                        continue
                    if t.startswith("socket:["):
                        r = inodes_get(t[8:-1])
                        if r:
                            out.append((pid, r[0], r[1]))
        except OSError:
            continue
    return out


def read_procs_ps():
    txt = subprocess.run(["ps", "-axo", "pid=,ppid=,command="], capture_output=True, text=True, timeout=15).stdout
    procs = []
    for line in txt.splitlines():
        f = line.split(None, 2)
        if len(f) == 3:
            procs.append({"pid": int(f[0]), "ppid": int(f[1]), "argv": f[2].split()})
    return procs


def snapshot(hub):
    if os.path.isdir("/proc/self/fd") and os.path.exists("/proc/net/tcp"):
        procs = read_procs_linux()
        sockets = read_sockets_linux([p["pid"] for p in procs])
    else:
        procs = read_procs_ps()
        lsof = shutil.which("lsof") or "/usr/sbin/lsof"
        txt = subprocess.run([lsof, "-nP", "-iTCP", "-sTCP:ESTABLISHED", "-F", "pcn"],
                             capture_output=True, text=True, timeout=15).stdout
        sockets = [(pid, ip, port) for pid, _cmd, ip, port in parse_lsof(txt)]
    s = summarize(procs, sockets, hub)
    s["atMs"] = int(time.time() * 1000)
    return s


# ---------- driving throwaway chats ----------

def drive_one(machine, harness, timeout, acpmux):
    nonce = "HUBPROOF-" + secrets.token_hex(4)
    name = f"hubproof-{re.sub(r'[^a-z0-9-]', '-', machine.lower())}-{nonce[-8:]}"
    argv = [acpmux, "new", "--machine", machine, "-n", name, "-m", harness, "-e", "low", "--policy", "deny-all",
            "--no-parent", "--ephemeral", "-q", "--timeout", str(timeout), "--on-permission", "deny",
            f"Reply with exactly this word and nothing else: {nonce}"]
    t0 = time.time()
    try:
        r = subprocess.run(argv, capture_output=True, text=True, timeout=timeout + 60)
        out, err, code = r.stdout, r.stderr, r.returncode
    except subprocess.TimeoutExpired:
        out, err, code = "", "timed out", 124
    ok = code == 0 and nonce in out
    return {"machine": machine, "ok": ok, "exit": code, "ms": int((time.time() - t0) * 1000), "session": name,
            "reply": out.strip()[-200:], "stderrTail": "" if ok else err.strip()[-400:]}


def drive(machines, harness, timeout, acpmux):
    with cf.ThreadPoolExecutor(max_workers=max(1, len(machines))) as ex:
        return list(ex.map(lambda m: drive_one(m, harness, timeout, acpmux), machines))


def prove(args, hub):
    before = snapshot(hub)
    samples, stop = [], threading.Event()

    def sampler():
        while not stop.is_set():
            samples.append(snapshot(hub))
            stop.wait(args.sample)

    th = threading.Thread(target=sampler, daemon=True)
    th.start()
    driven = drive(args.machine, args.harness, args.timeout, args.acpmux)
    stop.set()
    th.join()
    after = snapshot(hub)
    allsnaps = [before] + samples + [after]
    peak_fleet = max(s["fleetLinkCount"] for s in allsnaps)
    peak_hub = max(s["hubLinkCount"] for s in allsnaps)
    peak_ssh = max(s["sshClients"] for s in allsnaps)
    seen_fleet = sorted({l for s in allsnaps for l in s["fleetLinks"]})
    answered = sorted({d["machine"] for d in driven if d["ok"]})
    if len(set(args.machine)) < args.min_machines:
        verdict, code = "INCOMPLETE", 2
    elif len(answered) >= args.min_machines and peak_fleet <= args.max_fleet_links and peak_hub <= args.max_hub_links:
        verdict, code = "PASS", 0
    else:
        verdict, code = "FAIL", 1
    return code, {
        "schema": "hub-link-proof/v1", "host": socket.gethostname(), "hub": args.hub, "verdict": verdict,
        "machinesAnswered": answered, "peakFleetLinks": peak_fleet, "peakHubLinks": peak_hub,
        "peakSshClients": peak_ssh, "fleetLinksSeen": seen_fleet, "samples": len(allsnaps),
        "gates": {"minMachines": args.min_machines, "maxFleetLinks": args.max_fleet_links,
                  "maxHubLinks": args.max_hub_links},
        "before": before, "after": after, "driven": driven,
    }


def print_human(obj):
    if "verdict" in obj:
        print(f"HUBPROOF verdict={obj['verdict']} answered={len(obj['machinesAnswered'])} "
              f"({','.join(obj['machinesAnswered'])}) peakFleetLinks={obj['peakFleetLinks']} "
              f"peakHubLinks={obj['peakHubLinks']} peakSsh={obj['peakSshClients']}")
        for d in obj["driven"]:
            print(f"HUBPROOF drive {d['machine']} ok={d['ok']} exit={d['exit']} ms={d['ms']}"
                  + ("" if d["ok"] else f" err={d['stderrTail'][-160:]!r}"))
        for l in obj["fleetLinksSeen"]:
            print(f"HUBPROOF fleet-link {l}")
        return
    print(f"HUBPROOF ssh={obj['sshClients']} kinds={obj['sshKinds']} carryChildren={obj['sshCarryChildren']} "
          f"hubLinks={obj['hubLinkCount']} fleetLinks={obj['fleetLinkCount']}")
    for d, n in list(obj["sshByDestination"].items())[:40]:
        print(f"HUBPROOF ssh-dest {d} {n}")
    for ip, n in list(obj["acpmuxSocketsByRemote"].items())[:40]:
        print(f"HUBPROOF acpmux-remote {ip} {n}")


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("mode", choices=["count", "drive", "prove"])
    ap.add_argument("--hub", action="append", default=[], help="the hub: a name, address or CIDR, or LABEL=A,B,CIDR for one hub under several (repeatable)")
    ap.add_argument("--machine", action="append", default=[], help="a machine to drive a throwaway chat on")
    ap.add_argument("--min-machines", type=int, default=3)
    ap.add_argument("--max-fleet-links", type=int, default=0)
    ap.add_argument("--max-hub-links", type=int, default=1)
    ap.add_argument("--harness", default="claude")
    ap.add_argument("--timeout", type=int, default=180)
    ap.add_argument("--sample", type=float, default=0.5)
    ap.add_argument("--acpmux", default=shutil.which("acpmux") or "acpmux")
    ap.add_argument("--json", action="store_true")
    args = ap.parse_args(argv)
    hub = HubMatcher(args.hub)
    if args.mode == "count":
        obj, code = snapshot(hub), 0
    elif args.mode == "drive":
        obj = {"driven": drive(args.machine, args.harness, args.timeout, args.acpmux)}
        code = 0 if all(d["ok"] for d in obj["driven"]) else 1
    else:
        code, obj = prove(args, hub)
    if args.json:
        print(json.dumps(obj))
    elif args.mode == "drive":
        for d in obj["driven"]:
            print(f"HUBPROOF drive {d['machine']} ok={d['ok']} exit={d['exit']} ms={d['ms']}")
    else:
        print_human(obj)
    return code


if __name__ == "__main__":
    sys.exit(main())
