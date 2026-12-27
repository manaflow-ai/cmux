"""Runs ON a cmux mini: the rich-push rig (verify/push-matrix.md).

One hidden, isolated rig Mac app (a real fleet build of the branch, mac.py's Mac: own
bundle id, config, credentials and acpmux home with acpmux's credit-free fake agent;
settings only through `open --env`) and one headless simulator, both on this mini. The
Mac's cmux-mobile-host reaches the dev Worker through notify-tap.mjs (a pass-through that
records each /notify body), so every pushed payload is one the real host produced.

    python3 pushrig.py prepare            # copy the app, settings, fake agent config, pairing seed
    python3 pushrig.py launch             # notify-tap + the Mac app (hidden) + hostd
    python3 pushrig.py ask TEXT           # a fake-agent session with TEXT (ask:, question:, ...)
    python3 pushrig.py prompt SESSION TEXT
    python3 pushrig.py sessions | perms | tail-log N | device-id | status | quit
    python3 pushrig.py cli ARGS...        # the rig app's own cmux CLI
    python3 pushrig.py captured           # notify bodies so far (JSON lines)

Layout: ~/richpush-verify/{rig,mac-src,src,logs}; this file in
src/cmux-next-ios/verify/push-matrix/.
"""
import glob
import json
import os
import shlex
import signal
import subprocess
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "../e2e"))
from mac import Mac  # noqa: E402

ROOT = os.path.expanduser("~/richpush-verify")
RIG = os.path.join(ROOT, "rig")
TAP_PORT = int(os.environ.get("PUSHRIG_TAP_PORT", "18890"))
CAPTURE = os.path.join(RIG, "notify-capture.jsonl")
PHONE = os.environ.get("PUSHRIG_PHONE", "richpush-phone")
FAKE = os.path.abspath(os.path.join(HERE, "../../../cmux-tui/crates/acpmux/tests/fake_agent.py"))
AGENT = os.path.abspath(os.path.join(HERE, "../scripts/e2e_agent.py"))
ACPMUX_HOME = os.path.join(RIG, "acpmux")
WORK = os.path.join(RIG, "work")
# The notify tap `launch` starts: `quit` (another invocation) stops it by this recorded process group, not by name.
TAP_PID = os.path.join(RIG, "notify-tap.pid")


def tap_pgid():
    """The running tap's process group from TAP_PID, or None when there is none or it has exited."""
    try:
        with open(TAP_PID) as f:
            pgid = int(f.read().strip())
        os.killpg(pgid, 0)
        return pgid
    except (OSError, ValueError):
        return None


def _tail_lines(path, count):
    if count <= 0:
        return ""
    try:
        with open(path, "rb") as f:
            f.seek(0, os.SEEK_END)
            pos = f.tell()
            if pos == 0:
                return ""
            need = count + 1
            chunks = []
            nl = 0
            while pos > 0 and nl < need:
                step = min(16384, pos)
                pos -= step
                f.seek(pos)
                data = f.read(step)
                chunks.append(data)
                nl += data.count(b"\n")
    except OSError:
        return ""
    buf = b"".join(reversed(chunks))
    lines = buf.splitlines(keepends=True)
    return b"".join(lines[-count:]).decode("utf-8", "replace")


def mac():
    with os.scandir(os.path.join(ROOT, "mac-src")) as it:
        src = next(e.path for e in it if e.name.endswith(".app"))
    m = Mac(RIG, src)
    m.launch_env = {
        "CMUX_NEXT_MOBILE_API_URL": f"http://127.0.0.1:{TAP_PORT}",
        "ACPMUX_HOME": ACPMUX_HOME,
        "FAKE_AGENT": FAKE,
    }
    m.pid = (m.main_pids() or [None])[0]
    return m


def acpmux(m, *args, timeout=60):
    exe = os.path.join(m.app, "Contents/Resources/bin/acpmux")
    env = dict(os.environ, ACPMUX_HOME=ACPMUX_HOME, FAKE_AGENT=FAKE)
    return subprocess.run([exe, *args], capture_output=True, text=True, timeout=timeout, env=env, cwd=WORK)


def main():
    cmd, args = sys.argv[1], sys.argv[2:]
    m = mac()
    if cmd == "prepare":
        m.prepare()
        m.seed_pairing(names=[PHONE])
        os.makedirs(ACPMUX_HOME, mode=0o700, exist_ok=True)
        os.makedirs(WORK, exist_ok=True)
        cfg = {"harnesses": {"fake": {"argv": ["/usr/bin/env", f"FAKE_AGENT={FAKE}", "python3", AGENT]}},
               "defaultHarness": "fake", "permissionPolicy": "ask",
               "webAskingModes": {"fake": ["normal", "strict"]}}
        path = os.path.join(ACPMUX_HOME, "config.json")
        fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
        with os.fdopen(fd, "w") as f:
            json.dump(cfg, f, indent=2)
        print(json.dumps({"app": m.app, "bundle": m.bundle_id, "tag": m.tag}))
    elif cmd == "launch":
        tap = os.path.join(HERE, "notify-tap.mjs")
        if tap_pgid() is None:
            log = open(os.path.join(RIG, "notify-tap.log"), "a")
            # PUSHRIG_UPSTREAM: another cmux-mobile-api (a local `wrangler dev` of a branch's Worker).
            upstream = [os.environ["PUSHRIG_UPSTREAM"]] if os.environ.get("PUSHRIG_UPSTREAM") else []
            tap_proc = subprocess.Popen(["node", tap, str(TAP_PORT), CAPTURE, *upstream], stdout=log, stderr=log, start_new_session=True)
            with open(TAP_PID, "w") as f:
                f.write(str(tap_proc.pid))
        t0 = m.launch(timeout=180)
        ok = m.wait_hostd(timeout=180)
        print(json.dumps({"pid": m.pid, "hostd": ok, "t0": t0}))
    elif cmd == "ask":
        r = subprocess.Popen(
            [os.path.join(m.app, "Contents/Resources/bin/acpmux"), "new", "-m", "fake", "--cwd", WORK, "--detach", " ".join(args)],
            env=dict(os.environ, ACPMUX_HOME=ACPMUX_HOME, FAKE_AGENT=FAKE), cwd=WORK,
            stdout=open(os.path.join(RIG, "asks.log"), "a"), stderr=subprocess.STDOUT, start_new_session=True)
        print(json.dumps({"asked": " ".join(args), "pid": r.pid}))
    elif cmd == "prompt":
        r = acpmux(m, "send", args[0], " ".join(args[1:]))
        sys.stdout.write(r.stdout + r.stderr)
    elif cmd == "sessions":
        r = acpmux(m, "ls", "--json")
        sys.stdout.write(r.stdout or r.stderr)
    elif cmd == "acpmux":
        r = acpmux(m, *args)
        sys.stdout.write(r.stdout + r.stderr)
        sys.exit(r.returncode)
    elif cmd == "tail-log":
        path = os.path.join(m.hostd_state, "cmux-mobile-host.log")
        n = int(args[0]) if args else 40
        sys.stdout.write(_tail_lines(path, n))
    elif cmd == "captured":
        try:
            with open(CAPTURE) as f:
                sys.stdout.write(f.read())
        except FileNotFoundError:
            pass
    elif cmd == "device-id":
        print(m.device_id() or "")
    elif cmd == "status":
        print(json.dumps({"pids": m.main_pids(), "hostd": m.hostd_pids(), "device": m.device_id(), "bundle": m.bundle_id}))
    elif cmd == "cli":
        r = m.cmux(*args, check=False, timeout=60)
        sys.stdout.write(r.stdout)
        sys.stderr.write(r.stderr)
        sys.exit(r.returncode)
    elif cmd == "quit":
        print(json.dumps({"quit": m.quit()}))
        pgid = tap_pgid()
        if pgid is not None:
            os.killpg(pgid, signal.SIGTERM)
        if os.path.exists(TAP_PID):
            os.remove(TAP_PID)
    else:
        sys.exit(f"unknown command {cmd}: {shlex.join(sys.argv)}")


if __name__ == "__main__":
    main()
