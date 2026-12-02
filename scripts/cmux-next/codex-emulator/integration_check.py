#!/usr/bin/env python3
"""The emulator under a real acpmux daemon, in a home of its own: what cmux sees from a Codex chat.

  integration_check.py --acpmux 'PATH/cmux DEV <tag>.app/Contents/Resources/bin/acpmux' [--out DIR]

It starts `acpmux daemon run` with ACPMUX_HOME and ACPMUX_SOCKET in a fresh /tmp folder (never an
app's own home or socket), registers the emulator there with `stress.py setup`, runs one chat per
check through the in-process app-server bridge (`codex-emulator app-server`, as real Codex chats
run) and one through `codex-emulator acp`, reads each chat back (`session tail`, `last`, `info`),
and stops the daemon. Exit 0 when every check passed; `--out` keeps the raw events and a summary.
"""
from __future__ import annotations

import argparse
import json
import os
import shutil
import subprocess
import sys
import tempfile
import time

HERE = os.path.dirname(os.path.realpath(__file__))


class Daemon:
    def __init__(self, acpmux, root):
        self.acpmux = acpmux
        self.home = os.path.join(root, "h")
        os.makedirs(self.home)
        self.socket = os.path.join(self.home, "acpmux.sock")
        self.env = {k: v for k, v in os.environ.items()
                    if not k.startswith(("ACPMUX_", "CMUX_")) and k not in ("CODEX_HOME",)}
        self.env.update(ACPMUX_HOME=self.home, ACPMUX_SOCKET=self.socket)
        self.proc = None

    def start(self):
        r, w = os.pipe()
        log = open(os.path.join(self.home, "daemon.log"), "w")
        self.proc = subprocess.Popen([self.acpmux, "daemon", "run", "--ready-fd", str(w)], env=self.env,
                                     stdin=subprocess.DEVNULL, stdout=log, stderr=subprocess.STDOUT, pass_fds=(w,),
                                     start_new_session=True)
        os.close(w)
        with os.fdopen(r) as f:
            line = f.readline()
        if not line:
            raise SystemExit("the daemon did not start; see %s/daemon.log" % self.home)
        return json.loads(line)

    def cli(self, *args, timeout=120, check=True):
        r = subprocess.run([self.acpmux] + list(args), env=self.env, capture_output=True, text=True, timeout=timeout)
        if check and r.returncode not in (0,):
            raise RuntimeError("acpmux %s: exit %d: %s" % (" ".join(args), r.returncode, (r.stderr or r.stdout)[-800:]))
        return r

    def stop(self):
        if self.proc is None:
            return
        try:
            self.cli("daemon", "shutdown", "--end-agents", timeout=60, check=False)
        except subprocess.TimeoutExpired:
            pass
        try:
            self.proc.wait(timeout=20)
        except subprocess.TimeoutExpired:
            self.proc.kill()
            self.proc.wait()


def updates(daemon, name):
    r = daemon.cli("session", "tail", name, "-n", "5000", check=False)
    out = []
    for line in r.stdout.splitlines():
        try:
            out.append(json.loads(line))
        except ValueError:
            continue
    return out


def kinds(events):
    seen = {}
    for e in events:
        u = find_update(e)
        if u:
            seen[u] = seen.get(u, 0) + 1
    return seen


def find_update(e):
    """The sessionUpdate kind of one tail line, wherever the daemon's envelope keeps it."""
    stack = [e]
    while stack:
        v = stack.pop()
        if isinstance(v, dict):
            if isinstance(v.get("sessionUpdate"), str):
                return v["sessionUpdate"]
            stack.extend(v.values())
        elif isinstance(v, list):
            stack.extend(v)
    return None


def run_check(daemon, harness, name, prompt, cwd, policy="approve-all", wait=180, expect=(), expect_error=None,
              forbid=()):
    t0 = time.time()
    daemon.cli("new", "-m", harness, "-n", name, "-d", "--cwd", cwd, "--policy", policy, prompt)
    w = daemon.cli("wait", name, "--timeout", str(wait), check=False)
    pending = None
    if w.returncode == 2:  # a permission is waiting: deny it from here (an allow needs the app)
        pending = json.loads(daemon.cli("--json", "pending").stdout or "null")
        daemon.cli("session", "deny", name, check=False)
        w = daemon.cli("wait", name, "--timeout", str(wait), check=False)
    events = updates(daemon, name)
    seen = kinds(events)
    last = daemon.cli("last", name, check=False).stdout.strip()
    info = daemon.cli("--json", "session", "info", name, check=False).stdout
    missing = [k for k in expect if k not in seen] + ["no %s" % k for k in forbid if k in seen]
    ok = w.returncode == 0 and not missing
    if expect_error:
        ok = expect_error in json.dumps(events) and not missing
    return {"name": name, "harness": harness, "prompt": prompt, "ok": ok, "wait_exit": w.returncode,
            "seconds": round(time.time() - t0, 1), "updates": seen, "missing": missing, "last": last[:400],
            "pending": pending, "events": events, "info": info[:4000]}


def limit_resume(daemon, cwd, wait=180):
    t0 = time.time()
    name = "it-limit-resume"
    daemon.cli("new", "-m", "codex-emu", "-n", name, "-d", "--cwd", cwd, "--policy", "approve-all",
               "usage-limit resets=0.011")
    events = []
    resumed = False
    while time.time() - t0 < wait and not resumed:
        daemon.cli("wait", name, "--timeout", "30", check=False)
        events = updates(daemon, name)
        held = [i for i, e in enumerate(events) if e.get("kind") == "rate_limit_held"]
        resumed = bool(held) and any(e.get("kind") == "turn_result" and (e.get("msg") or {}).get("status") == "completed"
                                     for e in events[held[0]:])
        if not resumed:
            time.sleep(5)
    seen = {}
    for e in events:
        seen[e.get("kind")] = seen.get(e.get("kind"), 0) + 1
    last = daemon.cli("last", name, check=False).stdout.strip()
    return {"name": name, "harness": "codex-emu", "prompt": "usage-limit resets=0.011", "ok": resumed,
            "wait_exit": 0 if resumed else 3, "seconds": round(time.time() - t0, 1),
            "updates": {k: v for k, v in seen.items() if k in ("turn_error", "rate_limit_held", "auto_resume_scheduled",
                                                                "rate_limit_lifted", "turn_result")},
            "missing": [] if resumed else ["a completed turn after the hold"], "last": last[:400], "pending": None,
            "events": events, "info": ""}


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--acpmux", required=True)
    p.add_argument("--out", help="keep the events and summary here")
    p.add_argument("--keep", action="store_true", help="leave the scratch home in place")
    args = p.parse_args()
    root = tempfile.mkdtemp(prefix="cxe-", dir="/tmp")
    daemon = Daemon(os.path.abspath(args.acpmux), root)  # a symlink: acpmux is cmux by its name
    emu_home = os.path.join(root, "emu")
    cwd = os.path.join(root, "proj")
    os.makedirs(cwd)
    results = []
    try:
        for wire, name in (("app-server", "codex-emu"), ("acp", "codex-emu-acp")):
            subprocess.run([sys.executable, os.path.join(HERE, "stress.py"), "setup", "--bundle-id",
                            "com.cmuxterm.app.debug.codex-emu-check", "--name", name, "--wire", wire,
                            "--acpmux-home", daemon.home, "--emulator-home", emu_home, "--acpmux", daemon.acpmux,
                            "--no-reload"], check=True, env=dict(daemon.env, CODEX_EMU_SPEED="4"))
        ready = daemon.start()
        # `setup` against the running daemon: it writes the entry, then `acpmux harness reload`.
        live = subprocess.run([sys.executable, os.path.join(HERE, "stress.py"), "setup", "--bundle-id",
                               "com.cmuxterm.app.debug.codex-emu-check", "--name", "codex-emu-live",
                               "--acpmux-home", daemon.home, "--emulator-home", emu_home, "--acpmux", daemon.acpmux],
                              env=daemon.env, capture_output=True, text=True, timeout=120)
        harnesses = daemon.cli("--json", "daemon", "harnesses").stdout
        results.append({"name": "it-reload", "harness": "codex-emu-live", "prompt": "(stress.py setup + reload)",
                        "ok": live.returncode == 0 and "daemon reloaded" in live.stdout and "codex-emu-live" in harnesses,
                        "wait_exit": live.returncode, "seconds": 0, "updates": {}, "missing": [],
                        "last": live.stdout.strip()[-400:], "pending": None, "events": [], "info": ""})
        checks = [
            ("codex-emu", "it-chat", "chat look at the sidebar list", ("agent_message_chunk", "tool_call", "usage_update")),
            ("codex-emu", "it-tools", "tools 6", ("tool_call", "tool_call_update", "agent_thought_chunk")),
            ("codex-emu", "it-subagents", "subagents: 3 12 depth=2", ("subagent_spawned",)),
            ("codex-emu", "it-goal", "goal: keep the list green", ("session_info_update",)),
            ("codex-emu-acp", "it-acp-tools", "tools 4", ("tool_call", "tool_call_update")),
            ("codex-emu-acp", "it-acp-subagents", "subagents: 2 8", ("subagent_spawned", "subagent_state_update")),
        ]
        for harness, name, prompt, expect in checks:
            results.append(run_check(daemon, harness, name, prompt, cwd, expect=expect))
        # acpmux launches Codex with `tools.update_plan.enabled=false` and drops every `plan` update
        # (todo_tools.rs): a plan turn reaches cmux as its messages and tools, with no to-do list.
        results.append(run_check(daemon, "codex-emu", "it-plan", "plan 3", cwd,
                                 expect=("agent_message_chunk",), forbid=("plan",)))
        results.append(run_check(daemon, "codex-emu", "it-ask", "ask exec", cwd, policy="ask", expect=("tool_call",)))
        results.append(run_check(daemon, "codex-emu", "it-limit", "usage-limit", cwd,
                                 expect_error="usage limit"))
        # A limit that resets in about 40 s: acpmux holds the chat, then resumes it by itself.
        results.append(limit_resume(daemon, cwd))
        rollouts = []
        for dirpath, _, files in os.walk(emu_home):
            rollouts += [os.path.join(dirpath, f) for f in files if f.startswith("rollout-")]
        summary = {"acpmux": daemon.acpmux, "home": daemon.home, "ready": ready, "harnesses": harnesses[:3000],
                   "rollouts": len(rollouts),
                   "checks": [{k: v for k, v in r.items() if k not in ("events", "info")} for r in results]}
    finally:
        daemon.stop()
    print(json.dumps(summary, indent=1))
    if args.out:
        os.makedirs(args.out, exist_ok=True)
        with open(os.path.join(args.out, "summary.json"), "w") as f:
            json.dump(summary, f, indent=1)
        for r in results:
            with open(os.path.join(args.out, "%s.events.jsonl" % r["name"]), "w") as f:
                for e in r["events"]:
                    f.write(json.dumps(e) + "\n")
            with open(os.path.join(args.out, "%s.info.json" % r["name"]), "w") as f:
                f.write(r["info"])
        shutil.copy(os.path.join(daemon.home, "daemon.log"), os.path.join(args.out, "daemon.log"))
    if not args.keep:
        shutil.rmtree(root, ignore_errors=True)
    failed = [r["name"] for r in results if not r["ok"]]
    if failed:
        sys.stderr.write("failed: %s\n" % ", ".join(failed))
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
