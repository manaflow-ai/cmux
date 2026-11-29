#!/usr/bin/env python3
"""Cost of polling `acpmux ls` against N down ssh:// peers: wall, CPU-s and peak processes.

One daemon with N peers `ssh://hostI.invalid`, whose links never come up: a stand-in `ssh` on
the daemon's and the CLI's PATH refuses every tunnel (`-W`), and answers a listing login after
`--login-ms` of wall and `--login-cpu-ms` of CPU (a real ssh login's key exchange), with one
session row. `--pollers` callers each run `acpmux --json ls` `--rounds` times back to back, as a
script polling ls from many sessions does.

Printed, as one JSON line: wall seconds; CPU seconds of everything involved (the CLIs, the
daemon, and every ssh, whoever forked it: each stand-in ssh adds its own CPU to a ledger); how
many ssh logins ran; and the peak of ssh and acpmux processes alive at once.

    scripts/ls-peer-fanout-bench.py --acpmux target/release/acpmux --peers 50 --pollers 8
"""

import argparse
import json
import os
import resource
import shutil
import socket
import subprocess
import sys
import tempfile
import threading
import time

FAKE_SSH = r'''#!/usr/bin/env python3
import os, sys, time
d = {dir!r}
args = sys.argv[1:]
if "-W" in args or "-O" in args:
    sys.stderr.write("ssh: connect to host port 22: Connection refused\n")
    sys.exit(255)
start = time.process_time()
end = start + {cpu}
x = 0
while time.process_time() < end:
    x += 1
time.sleep({wall})
host = next((a for a in args if a.endswith(".invalid")), "?")
print('{{"sessions": [{{"sessionId": "s-%s", "name": "lane", "status": "idle"}}]}}' % host)
t = os.times()
with open(os.path.join(d, "ledger"), "a") as f:
    f.write("%f\n" % (t.user + t.system))
'''


def proc_cpu(pid):
    """utime+stime+cutime+cstime of pid, in seconds."""
    with open(f"/proc/{pid}/stat") as f:
        fields = f.read().rsplit(")", 1)[1].split()
    tick = os.sysconf("SC_CLK_TCK")
    return sum(int(v) for v in fields[11:15]) / tick


def count(marker):
    """Processes whose argv mentions marker."""
    n = 0
    for pid in os.listdir("/proc"):
        if not pid.isdigit():
            continue
        try:
            with open(f"/proc/{pid}/cmdline", "rb") as f:
                if marker in f.read():
                    n += 1
        except OSError:
            pass
    return n


def main():
    p = argparse.ArgumentParser()
    p.add_argument("--acpmux", required=True)
    p.add_argument("--peers", type=int, default=50)
    p.add_argument("--pollers", type=int, default=1)
    p.add_argument("--rounds", type=int, default=5)
    p.add_argument("--login-ms", type=int, default=400)
    p.add_argument("--login-cpu-ms", type=int, default=60)
    p.add_argument("--label", default="")
    a = p.parse_args()
    exe = os.path.abspath(a.acpmux)

    root = tempfile.mkdtemp(prefix="lsbench-")
    home, fake = os.path.join(root, "home"), os.path.join(root, "bin")
    os.makedirs(os.path.join(home, "p"))
    os.makedirs(fake)
    with open(os.path.join(fake, "ssh"), "w") as f:
        f.write(FAKE_SSH.format(dir=root, cpu=a.login_cpu_ms / 1000, wall=a.login_ms / 1000))
    os.chmod(os.path.join(fake, "ssh"), 0o755)
    peers = {f"m{i}": {"url": f"ssh://u@host{i}.invalid:7777"} for i in range(a.peers)}
    with open(os.path.join(home, "config.json"), "w") as f:
        json.dump({"peers": peers}, f)
    os.chmod(os.path.join(home, "config.json"), 0o600)
    env = dict(os.environ, ACPMUX_HOME=home, ACPMUX_SOCKET=os.path.join(home, "s.sock"),
               ACPMUX_LOGIN_ENV="0", PATH=f"{fake}:/usr/bin:/bin")
    for k in ("ACPMUX_FROM", "ACPMUX_SESSION_ID"):
        env.pop(k, None)
    daemon = subprocess.Popen([exe, "daemon", "run", "--ready-fd", "1", "--memory"], env=env,
                              cwd=os.path.join(home, "p"), stdout=subprocess.PIPE,
                              stderr=open(os.path.join(root, "daemon.log"), "w"))
    try:
        daemon.stdout.readline()
        # Let the links fail once, as they would on a machine whose peers are down.
        time.sleep(3)
        ledger = os.path.join(root, "ledger")
        open(ledger, "w").close()
        peak = {"ssh": 0, "acpmux": 0}
        done = threading.Event()

        def sample():
            ssh_mark, acp_mark = os.path.join(fake, "ssh").encode(), exe.encode()
            while not done.is_set():
                peak["ssh"] = max(peak["ssh"], count(ssh_mark))
                peak["acpmux"] = max(peak["acpmux"], count(acp_mark))
                time.sleep(0.02)

        def poll():
            for _ in range(a.rounds):
                subprocess.run([exe, "--json", "ls"], env=env, cwd=os.path.join(home, "p"),
                               stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)

        daemon_cpu = proc_cpu(daemon.pid)
        kids = resource.getrusage(resource.RUSAGE_CHILDREN)
        sampler = threading.Thread(target=sample, daemon=True)
        sampler.start()
        start = time.monotonic()
        pollers = [threading.Thread(target=poll) for _ in range(a.pollers)]
        for t in pollers:
            t.start()
        for t in pollers:
            t.join()
        wall = time.monotonic() - start
        # Reads the daemon still runs for this pass count to it.
        time.sleep(1)
        done.set()
        kids2 = resource.getrusage(resource.RUSAGE_CHILDREN)
        cli_cpu = (kids2.ru_utime + kids2.ru_stime) - (kids.ru_utime + kids.ru_stime)
        daemon_cpu = proc_cpu(daemon.pid) - daemon_cpu
        with open(ledger) as f:
            logins = [float(line) for line in f if line.strip()]
        # A CLI-forked ssh's CPU is already in the CLIs' children; a daemon-forked one's is in
        # the daemon's. The ledger is only their count and own share, to say who paid.
        print(json.dumps({
            "label": a.label, "peers": a.peers, "pollers": a.pollers, "rounds": a.rounds,
            "calls": a.pollers * a.rounds, "wall_s": round(wall, 2),
            "cpu_s": round(cli_cpu + daemon_cpu, 2), "ssh_cpu_s": round(sum(logins), 2),
            "ssh_logins": len(logins), "peak_ssh": peak["ssh"], "peak_acpmux": peak["acpmux"],
        }))
    finally:
        daemon.terminate()
        try:
            daemon.wait(10)
        except subprocess.TimeoutExpired:
            daemon.kill()
        shutil.rmtree(root, ignore_errors=True)


if __name__ == "__main__":
    main()
