#!/usr/bin/env python3
"""Fixtures for scripts/measure/hub-link-proof.py: ssh argv parsing, /proc/net and lsof parsing, and the link
counts of a Mac-shaped client before the hub (a master per machine, ssh_carry children) and after (one hub)."""
import importlib.util
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
spec = importlib.util.spec_from_file_location("hub_link_proof", os.path.join(HERE, "..", "hub-link-proof.py"))
m = importlib.util.module_from_spec(spec)
spec.loader.exec_module(m)

fails = []


def eq(got, want, what):
    if got != want:
        fails.append(f"{what}: got {got!r}, want {want!r}")


# ssh destinations
eq(m.ssh_destination(["ssh", "-o", "ControlMaster=auto", "-o", "ControlPath=/x/run/ssh/k", "-N", "-M", "machine-a"]),
   "machine-a", "master")
eq(m.ssh_destination(["ssh", "-W", "127.0.0.1:47811", "cmux@machine-b"]), "machine-b", "tunnel with user")
eq(m.ssh_destination(["/usr/bin/ssh", "-p2222", "-i", "/k", "ssh://cmux@machine-e:22/"]), "machine-e", "ssh url")
eq(m.ssh_destination(["ssh", "-o", "HostName=10.0.0.5", "fs-vm"]), "10.0.0.5", "-o HostName wins")
eq(m.ssh_destination(["ssh", "-O", "check", "machine-c"]), "machine-c", "control command")
eq(m.ssh_destination(["ssh", "-tt", "--", "machine-d"]), "machine-d", "after --")
eq(m.ssh_destination(["ssh"]), None, "no destination")

eq(m.classify_ssh(["ssh", "-N", "-M", "h"]), "master", "classify master")
eq(m.classify_ssh(["ssh", "-W", "a:1", "h"]), "tunnel", "classify tunnel")
eq(m.classify_ssh(["ssh", "-O", "check", "h"]), "control", "classify control")
eq(m.classify_ssh(["ssh", "h", "acpmux", "send"]), "session", "classify session")

# /proc/net/tcp: 10.0.0.5:22 established (01), and a listen row (0A) that must be skipped
tcp = """  sl  local_address rem_address   st tx_queue rx_queue tr tm->when retrnsmt   uid  timeout inode
   0: 0100007F:B9A3 0500000A:0016 01 00000000:00000000 00:00000000 00000000  1001        0 4242 1
   1: 00000000:0016 00000000:0000 0A 00000000:00000000 00:00000000 00000000     0        0 4343 1
"""
eq(m.parse_proc_net(tcp, False), {"4242": ("10.0.0.5", 22)}, "proc net v4")
# ::1 in /proc/net/tcp6 word order
tcp6 = """  sl  local_address remote_address st
   0: 00000000000000000000000001000000:B9A3 00000000000000000000000001000000:01BB 01 00000000:00000000 00:00000000 00000000  1001        0 999 1
"""
eq(m.parse_proc_net(tcp6, True), {"999": ("::1", 443)}, "proc net v6")

lsof = "p501\ncacpmux\nn192.168.1.2:50000->203.0.113.9:443\nn[::1]:5->[::1]:6\np777\ncssh\nnx->[2001:db8::1]:22\n"
eq(m.parse_lsof(lsof), [(501, "acpmux", "203.0.113.9", 443), (501, "acpmux", "::1", 6), (777, "ssh", "2001:db8::1", 22)],
   "lsof")

hub = m.HubMatcher(["hub=203.0.113.0/24,2001:db8:ffff::/48"], resolve=False)
eq(hub.match("203.0.113.9"), "hub", "hub by cidr")
eq(hub.match("2001:db8:ffff::7"), "hub", "hub v6 same label")
eq(hub.match("198.51.100.1"), None, "not hub")
eq(m.HubMatcher(["cmux-hub-1"], resolve=False).match("CMUX-HUB-1"), "cmux-hub-1", "hub by name")

# Before: the Mac shape. Daemon (pid 10) with a master per machine (3), ssh_carry (pid 20) with two children,
# daemon sockets to two peers directly and to the hub.
before_procs = [
    {"pid": 10, "ppid": 1, "argv": ["/Applications/cmux NIGHTLY.app/Contents/Resources/bin/acpmux", "daemon", "run"]},
    {"pid": 11, "ppid": 10, "argv": ["ssh", "-N", "-M", "machine-a"]},
    {"pid": 12, "ppid": 10, "argv": ["ssh", "-N", "-M", "machine-b"]},
    {"pid": 13, "ppid": 10, "argv": ["ssh", "-W", "127.0.0.1:47811", "machine-e"]},
    {"pid": 20, "ppid": 1, "argv": ["python3", "/Users/x/tools/ssh_carry.py", "serve"]},
    {"pid": 21, "ppid": 20, "argv": ["ssh", "-W", "localhost:22", "vm-a.example"]},
    {"pid": 22, "ppid": 20, "argv": ["ssh", "-W", "localhost:22", "vm-b.example"]},
    {"pid": 30, "ppid": 1, "argv": ["/usr/sbin/sshd", "-D"]},
]
before_socks = [(10, "198.51.100.1", 443), (10, "198.51.100.2", 47811), (10, "203.0.113.9", 443),
                (10, "127.0.0.1", 47791), (99, "198.51.100.3", 443)]
b = m.summarize(before_procs, before_socks, hub)
eq(b["sshClients"], 5, "before ssh clients (sshd is not one)")
eq(b["sshCarryChildren"], 2, "before carry children")
eq(b["sshKinds"], {"master": 2, "tunnel": 3}, "before kinds")
eq(b["hubLinkCount"], 1, "before hub links")
eq(b["fleetLinkCount"], 7, "before fleet links: 5 ssh destinations + 2 direct sockets (pid 99 is not ours)")

# After: the daemon holds only the hub, over IPv4 and IPv6 (one link).
after_procs = [before_procs[0], before_procs[7]]
after_socks = [(10, "203.0.113.9", 443), (10, "203.0.113.9", 443), (10, "2001:db8:ffff::7", 443),
               (10, "127.0.0.1", 47791)]
a = m.summarize(after_procs, after_socks, hub)
eq(a["sshClients"], 0, "after ssh")
eq(a["hubLinkCount"], 1, "after hub links (two families, one hub)")
eq(a["fleetLinkCount"], 0, "after fleet links")
eq(a["acpmuxSocketsByRemote"], {"203.0.113.9": 2, "2001:db8:ffff::7": 1}, "after sockets by remote")

if __name__ == "__main__":  # checks run when run, never at import (tests/test_script_module_loads.py)
    if fails:
        print("FAIL")
        for f in fails:
            print("  " + f)
        sys.exit(1)
    print("PASS hub-link-proof fixtures")
