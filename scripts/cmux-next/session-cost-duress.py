#!/usr/bin/env python3
"""What 25 live sessions cost the machine: process census, spawns per minute and CPU of cmux's own processes.

Leo, 2026-11-29: "fuck man you guys are part of the fucking cause. you have 21 subagents and 33 bg commands" and
"we need to improve cmux". His Mac's census then: 105 python3, 45 wip_checkpoint.py, 32 carrier-pipe, about 2,068
process spawns a minute, the NIGHTLY renderer at 100% CPU, cmux-tui at 55% and acpmux at 47%. This bench builds that
load on a fleet Mac with no API keys and reads the same numbers, so a fix shows as a before/after on one harness.

Workload (all on the app's own acpmux, agents are cmux-tui/crates/acpmux/tests/fake_agent.py):
  --sessions 25   chats opened as workspaces, each streaming a word every --stream-ms ("ticking:N:MS")
  --helpers 20    sub-sessions (`acp new --parent`) of the first sessions, streaming every --helper-ms
  --bg 30         background tasks (`acp bg start`, the acpmux bg_start RPC) under those sessions, each printing a
                  line a second from one python process (no per-line spawn, so the spawn count is cmux's own)
Then over a fixed --window (120 s) it samples `ps` every --interval seconds and reports:
  census          process count by name, whole machine and the run's own (bundle processes and their descendants);
                  an interpreter's row names its script too ("python3 wip_checkpoint.py")
  spawns_per_min  new pids seen per minute (pid-delta sampling: a process that starts and ends between two samples
                  is missed, so this is a floor), whole machine and the run's own, by parent kind
  cpu_pct         CPU % over the window (ps cumulative time deltas; a process that ended counts to its last sample)
                  of the renderer(s), cmux-tui daemon, acpmux daemon, each with its descendants, and by kind

Output: one line `SCD {...}` on stdout, the report at --json, and <out>/session-cost.tgz with the samples.

Runs through split-spring.sh (it builds the DEV app): `--arg=--suite=session-cost`, or
scripts/measure/session-cost-duress.sh once that is on main. The pure parts (census_of, spawns, cpu) are tested on
Linux: tests/test_session_cost_duress.py."""

from __future__ import annotations

import argparse
import json
import os
import shlex
import subprocess
import sys
import tarfile
import time

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(os.path.dirname(HERE))
FAKE_AGENT = os.path.join(ROOT, "cmux-tui/crates/acpmux/tests/fake_agent.py")
INTERPRETERS = ("python", "python3", "bash", "sh", "zsh", "node", "bun", "ruby", "perl")
BG_COMMAND = ("exec python3 -u -c " + shlex.quote(
    "import time\nfor i in range(100000):\n    print('bg tick', i, flush=True)\n    time.sleep(1)"))


# ---- pure parts (tested on Linux) -------------------------------------------------------------------------------

def parse_ps(text: str) -> dict[int, dict]:
    """`ps -axo pid=,ppid=,time=,command=` output -> {pid: {ppid, cpu_s, cmd}} (pure). `time` is [[dd-]hh:]mm:ss[.cc]."""
    rows = {}
    for line in text.splitlines():
        parts = line.strip().split(None, 3)
        if len(parts) < 4 or not parts[0].isdigit() or not parts[1].isdigit():
            continue
        rows[int(parts[0])] = {"ppid": int(parts[1]), "cpu_s": cpu_seconds(parts[2]), "cmd": parts[3]}
    return rows


def cpu_seconds(text: str) -> float:
    days = 0
    if "-" in text:
        head, text = text.split("-", 1)
        days = int(head) if head.isdigit() else 0
    total = 0.0
    for field in text.split(":"):
        try:
            total = total * 60 + float(field)
        except ValueError:
            return 0.0
    return days * 86400 + total


def name_of(cmd: str) -> str:
    """The census name of a command line (pure): its executable's basename, and for an interpreter also the first
    argument that is a script ("python3 wip_checkpoint.py"); a home-local interpreter keeps its ~/.local/bin."""
    words = cmd.split()
    if not words:
        return "?"
    exe = words[0]
    base = os.path.basename(exe)
    label = ("~/.local/bin/" + base) if "/.local/bin/" in exe else base
    stem = base.rstrip("0123456789.")
    if stem in INTERPRETERS or base in INTERPRETERS:
        for word in words[1:]:
            if word in ("-c", "-m"):
                return f"{label} {word}"
            if word.startswith("-"):
                continue
            return f"{label} {os.path.basename(word)}"
    return label


def descendants(rows: dict[int, dict], roots: set[int]) -> set[int]:
    """`roots` and every process under them in `rows` (pure)."""
    children: dict[int, list[int]] = {}
    for pid, row in rows.items():
        children.setdefault(row["ppid"], []).append(pid)
    found, todo = set(), [p for p in roots if p in rows]
    while todo:
        pid = todo.pop()
        if pid in found:
            continue
        found.add(pid)
        todo.extend(children.get(pid, []))
    return found


def census_of(rows: dict[int, dict], pids=None) -> dict[str, int]:
    counts: dict[str, int] = {}
    for pid, row in rows.items():
        if pids is None or pid in pids:
            name = name_of(row["cmd"])
            counts[name] = counts.get(name, 0) + 1
    return dict(sorted(counts.items(), key=lambda kv: (-kv[1], kv[0])))


def spawns(samples: list[dict[int, dict]], minutes: float, owned_of=None, kind_of_pid=None) -> dict:
    """New pids per minute across consecutive samples (pure). `owned_of(sample) -> set` limits `owned` to the run's
    own processes; `kind_of_pid(sample, pid) -> str` names a new process's parent for `owned_by_parent`."""
    total = owned = 0
    by_name: dict[str, int] = {}
    by_parent: dict[str, int] = {}
    for before, after in zip(samples, samples[1:]):
        mine = owned_of(after) if owned_of else set()
        for pid in after.keys() - before.keys():
            total += 1
            if pid in mine:
                owned += 1
                name = name_of(after[pid]["cmd"])
                by_name[name] = by_name.get(name, 0) + 1
                if kind_of_pid:
                    parent = kind_of_pid(after, after[pid]["ppid"])
                    by_parent[parent] = by_parent.get(parent, 0) + 1
    per = (lambda n: round(n / minutes, 1)) if minutes > 0 else (lambda n: None)
    top = lambda d: {k: per(v) for k, v in sorted(d.items(), key=lambda kv: -kv[1])[:25]}
    return {"machine": per(total), "owned": per(owned), "owned_by_name": top(by_name), "owned_by_parent": top(by_parent)}


def cpu_used(samples: list[dict[int, dict]]) -> dict[int, float]:
    """CPU seconds each pid used across the samples (pure): its last seen cumulative time minus its first (a pid
    that first shows after the first sample started in the window, so all of its time counts)."""
    first, last = {}, {}
    for index, rows in enumerate(samples):
        for pid, row in rows.items():
            if pid not in first:
                first[pid] = row["cpu_s"] if index == 0 else 0.0
            last[pid] = row["cpu_s"]
    return {pid: max(0.0, last[pid] - first[pid]) for pid in last}


def command_delta(before: dict | None, after: dict | None, top: int = 15) -> list[dict]:
    """The tui daemon's per-command growth between two `server-stats` (include commands) replies (pure): one row per
    (name, kind) with count and busy ms added in the window, the most busy time first, `top` rows."""
    def rows(stats):
        found = {}
        for row in ((stats or {}).get("commands") or {}).get("rows") or []:
            found[(row.get("name"), row.get("kind"))] = (row.get("count", 0), row.get("total_ns", 0))
        return found
    old, new = rows(before), rows(after)
    out = []
    for key, (count, ns) in new.items():
        c0, n0 = old.get(key, (0, 0))
        if count - c0 > 0 or ns - n0 > 0:
            out.append({"name": key[0], "kind": key[1], "count": count - c0, "busy_ms": round((ns - n0) / 1e6, 1)})
    out.sort(key=lambda r: (-r["busy_ms"], -r["count"]))
    return out[:top]


def pct(seconds: float, window: float) -> float | None:
    return round(100.0 * seconds / window, 1) if window > 0 else None


# ---- the run (a fleet Mac) ----------------------------------------------------------------------------------------

def ps_now() -> dict[int, dict]:
    out = subprocess.run(["ps", "-axo", "pid=,ppid=,time=,command="], capture_output=True, text=True, timeout=30)
    return parse_ps(out.stdout)


def unix_sockets(pid: int) -> list[str]:
    out = subprocess.run(["lsof", "-a", "-p", str(pid), "-U", "-Fn"], capture_output=True, text=True, timeout=30).stdout
    return sorted({line[1:] for line in out.splitlines() if line.startswith("n/") and os.path.exists(line[1:])})


def tui_server_stats(pid: int) -> tuple[dict | None, str | None]:
    """`server-stats` with the commands section from the tui daemon `pid`, over whichever of its listening sockets
    answers it: (data, socket path)."""
    import socket as _socket
    for path in unix_sockets(pid):
        try:
            with _socket.socket(_socket.AF_UNIX, _socket.SOCK_STREAM) as conn:
                conn.settimeout(10)
                conn.connect(path)
                conn.sendall(b'{"id":1,"cmd":"server-stats","include":["commands"]}\n')
                reply = b""
                while not reply.endswith(b"\n"):
                    chunk = conn.recv(1 << 20)
                    if not chunk:
                        break
                    reply += chunk
            answer = json.loads(reply.splitlines()[0]) if reply else {}
        except (OSError, ValueError, IndexError):
            continue
        if answer.get("ok") and isinstance(answer.get("data"), dict):
            return answer["data"], path
    return None, None


def acp(bm, app, env, *argv, timeout=120) -> subprocess.CompletedProcess:
    return subprocess.run([app.cli_path, "acp", *argv], capture_output=True, text=True, timeout=timeout, env=env)


def new_session(bm, app, env, prompt: str, parent: str | None = None, errors: list | None = None) -> str | None:
    argv = ["new", "--json", "-d", "-m", bm.FAKE_AGENT_ID] + (["--parent", parent] if parent else []) + [prompt]
    made = acp(bm, app, env, *argv)
    try:
        return json.loads(made.stdout)["sessionId"]
    except (ValueError, KeyError, TypeError):
        why = f"acp new{' --parent' if parent else ''} exit {made.returncode}: {(made.stdout + made.stderr).strip()[:300]}"
        print(f"   {why}", file=sys.stderr)
        if errors is not None:
            errors.append(why)  # a run that made nothing says why in its report, not only on stderr
        return None


def open_workspace(bm, app, session: str) -> str | None:
    before = bm.workspace_ids(app)
    reply = app.action("agent.openSessionWorkspace", session=session)
    created = [i for i in reply.get("created", []) if str(i).startswith("ws_")]
    deadline = time.monotonic() + 60
    while not created and time.monotonic() < deadline:
        time.sleep(1)  # test script: the open goes on past the action's deadline
        created = sorted(bm.workspace_ids(app) - before)
    if not created:
        print(f"   agent.openSessionWorkspace: {reply.get('error') or reply}", file=sys.stderr)
    return created[0] if created else None


def main(argv=None) -> int:
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--app", required=True)
    p.add_argument("--out", default="artifacts/session-cost")
    p.add_argument("--json", dest="json_path")
    p.add_argument("--sessions", type=int, default=25)
    p.add_argument("--helpers", type=int, default=20)
    p.add_argument("--bg", type=int, default=30)
    p.add_argument("--window", type=float, default=120)
    p.add_argument("--interval", type=float, default=1.0)
    p.add_argument("--stream-ms", type=int, default=50, help="a streaming session's word interval")
    p.add_argument("--helper-ms", type=int, default=200)
    p.add_argument("--settle", type=float, default=20, help="seconds after the workload is up, before the window")
    p.add_argument("--fake-agent", default=FAKE_AGENT)
    args, _rest = p.parse_known_args(argv)  # split-spring's own (--tag) are not this suite's
    sys.path.insert(0, HERE)
    import bench_memory as bm  # macOS only past import (ctypes libproc)

    os.makedirs(args.out, exist_ok=True)
    bundle = os.path.abspath(args.app)
    # Long enough that every stream outlives setup, settle and window.
    span_s = 600 + args.window + args.settle
    stream = f"ticking:{int(span_s * 1000 / args.stream_ms)}:{args.stream_ms}"
    helper = f"ticking:{int(span_s * 1000 / args.helper_ms)}:{args.helper_ms}"
    report: dict = {"suite": "session-cost", "workload": {"sessions": args.sessions, "helpers": args.helpers,
                    "bg": args.bg, "window_s": args.window, "interval_s": args.interval, "stream": stream,
                    "helper_stream": helper}, "made": {}, "errors": []}
    baseline = ps_now()
    t0 = time.monotonic()
    pid, sock, scratch = bm.launch(bundle, {}, direct=True)
    started = set()
    try:
        app = bm.App(bundle, sock)
        chats = bm.FakeChats(app, bundle, args.fake_agent)  # adds the fake harness, finds the app's acpmux
        env = chats.env
        sessions, helpers, bgs, workspaces = [], [], [], []
        for i in range(args.sessions):
            sid = new_session(bm, app, env, stream, errors=report["errors"])
            if sid:
                sessions.append(sid)
                if open_workspace(bm, app, sid):
                    workspaces.append(sid)
        for i in range(args.helpers):
            if not sessions:
                break
            sid = new_session(bm, app, env, helper, parent=sessions[i % len(sessions)], errors=report["errors"])
            if sid:
                helpers.append(sid)
        for i in range(args.bg):
            if not sessions:
                break
            owner = sessions[i % len(sessions)]
            made = acp(bm, app, dict(env, ACPMUX_SESSION_ID=owner), "bg", "start", "--description",
                       f"scd bg {i}", "--notify", "false", BG_COMMAND)
            if made.returncode == 0:
                bgs.append(made.stdout.strip()[:120])
            else:
                report["errors"].append(f"bg start {i}: {(made.stderr or made.stdout).strip()[:200]}")
        report["made"] = {"sessions": len(sessions), "workspaces": len(workspaces), "helpers": len(helpers),
                          "bg": len(bgs), "setup_s": round(time.monotonic() - t0, 1)}
        print(f"session-cost: made {report['made']}", flush=True)
        time.sleep(args.settle)  # test script: the workload settles before the window
        samples, raw = [], []
        end = time.monotonic() + args.window
        def first_of(rows, kind):
            return next((p for p, r in rows.items()
                         if bm.in_bundle(r["cmd"], bundle) is not None and bm.kind_of(r["cmd"], bundle) == kind), None)

        start_rows = ps_now()
        tui_pid = first_of(start_rows, "tui-daemon")
        # The daemon runs as bin/acpmux, or as the multi-call bin/cmux in a DEV build.
        acpmux_pid = first_of(start_rows, "acpmux-daemon") or first_of(start_rows, "cmux-daemon")
        stats_start, stats_socket = tui_server_stats(tui_pid) if tui_pid else (None, None)
        stacks: list[tuple[str, int, subprocess.Popen, str]] = []
        w0 = time.monotonic()
        while True:
            rows = ps_now()
            samples.append(rows)
            raw.append({"t": round(time.monotonic() - w0, 2), "rows": {str(k): v for k, v in rows.items()}})
            if not stacks and time.monotonic() - w0 >= args.window / 2:
                # Mid-window: 10 s of `sample` on the tui daemon, the acpmux daemon and the busiest renderer so far,
                # all at once and in the background, so the ps cadence goes on.
                so_far = cpu_used(samples)
                busiest = max((p for p, r in rows.items() if bm.in_bundle(r["cmd"], bundle) is not None
                               and bm.kind_of(r["cmd"], bundle) == "cef-renderer"),
                              key=lambda p: so_far.get(p, 0), default=None)
                for label, target in (("tui-daemon", tui_pid), ("acpmux-daemon", acpmux_pid), ("renderer", busiest)):
                    if target:
                        path = os.path.join(args.out, f"sample-{label}-{target}.txt")
                        stacks.append((label, target, subprocess.Popen(["sample", str(target), "10", "-file", path],
                                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL), path))
            if time.monotonic() >= end:
                break
            time.sleep(max(0.0, min(args.interval, end - time.monotonic())))  # test script: sampling cadence
        window = time.monotonic() - w0
        stats_end, _ = tui_server_stats(tui_pid) if tui_pid else (None, None)
        for _label, _target, proc, _path in stacks:
            try:
                proc.wait(timeout=30)
            except subprocess.TimeoutExpired:
                proc.kill()
        acpmux_stats = {}
        for by in ("method", "caller"):
            got = acp(bm, app, env, "daemon", "stats", "--by", by, "--since", f"{int(window)}s", "--top", "30", "--json",
                      timeout=60)
            try:
                acpmux_stats[by] = json.loads(got.stdout)
            except ValueError:
                acpmux_stats[by] = {"error": (got.stderr or got.stdout).strip()[:300]}
        for name, data in (("tui-server-stats-start.json", stats_start), ("tui-server-stats-end.json", stats_end),
                           ("acpmux-daemon-stats.json", acpmux_stats)):
            with open(os.path.join(args.out, name), "w") as f:
                json.dump(data, f, indent=1)
        tui_delta = command_delta(stats_start, stats_end, 1000)
        last = samples[-1]

        def kinds(rows):
            return {p: bm.kind_of(r["cmd"], bundle) for p, r in rows.items() if bm.in_bundle(r["cmd"], bundle) is not None}

        def owned_of(rows):
            roots = set(kinds(rows)) | {pid}
            return descendants(rows, roots)

        def kind_of_pid(rows, p):
            row = rows.get(p)
            if not row:
                return "gone"
            return bm.kind_of(row["cmd"], bundle) if bm.in_bundle(row["cmd"], bundle) is not None else name_of(row["cmd"])

        used = cpu_used(samples)
        all_kinds: dict[int, str] = {}
        for rows in samples:
            all_kinds.update(kinds(rows))
        by_kind: dict[str, float] = {}
        for p, k in all_kinds.items():
            by_kind[k] = by_kind.get(k, 0.0) + used.get(p, 0.0)
        merged_rows: dict[int, dict] = {}
        for rows in samples:
            merged_rows.update(rows)

        def tree(match) -> dict:
            roots = {p for p, k in all_kinds.items() if match(k)}
            sub = descendants(merged_rows, roots)
            return {"pids": len(roots), "self_pct": pct(sum(used.get(p, 0) for p in roots), window),
                    "tree_pct": pct(sum(used.get(p, 0) for p in sub), window), "tree_processes": len(sub)}

        renderers = sorted(((used.get(p, 0), p) for p, k in all_kinds.items() if k == "cef-renderer"), reverse=True)
        owned_now = owned_of(last)
        report.update({
            "window_s": round(window, 1), "samples": len(samples), "app_pid": pid,
            "census": {"machine": census_of(last), "owned": census_of(last, owned_now),
                       "machine_total": len(last), "owned_total": len(owned_now),
                       "machine_before_launch": len(baseline)},
            "spawns_per_min": spawns(samples, window / 60, owned_of, kind_of_pid),
            "cpu_pct": {
                "renderer": tree(lambda k: k == "cef-renderer"),
                "renderer_top": [{"pid": p, "pct": pct(s, window)} for s, p in renderers[:3]],
                "cmux_tui": tree(lambda k: k == "tui-daemon"),
                "acpmux_daemon": tree(lambda k: k in ("acpmux-daemon", "cmux-daemon")),
                "app": tree(lambda k: k == "app"),
                "owned_total": pct(sum(used.get(p, 0) for p in descendants(merged_rows, set(all_kinds) | {pid})), window),
                "by_kind": {k: pct(v, window) for k, v in sorted(by_kind.items(), key=lambda kv: -kv[1])},
            },
            "spawn_method": "pid-delta",
            "tui_commands": {"socket": stats_socket, "pid": tui_pid, "read": bool(stats_start and stats_end),
                             "requests": sum(r["count"] for r in tui_delta),
                             "busy_ms": round(sum(r["busy_ms"] for r in tui_delta), 1), "top": tui_delta[:15]},
            "acpmux_stats": {"read": [by for by, v in acpmux_stats.items() if "error" not in v]},
            "stacks": [{"of": label, "pid": target, "file": os.path.basename(path), "ok": os.path.exists(path)}
                       for label, target, _proc, path in stacks],
        })
        with open(os.path.join(args.out, "tui-commands-delta.json"), "w") as f:
            json.dump(tui_delta, f, indent=1)
        with open(os.path.join(args.out, "samples.json"), "w") as f:
            json.dump(raw, f)
    finally:
        bm.end_bundle(bundle)
        # The bg tasks' python children may outlive the daemon; end only those this run started.
        mine = {p for p, r in ps_now().items() if "bg tick" in r["cmd"] and p not in baseline}
        if mine:
            bm.end_processes(mine)
        report["log_tail"] = bm.tail(os.path.join(scratch, "app.log"), 30) if scratch else ""
    line = json.dumps({k: v for k, v in report.items() if k not in ("log_tail",)}, separators=(",", ":"))
    print("SCD " + line, flush=True)
    for path in filter(None, [args.json_path, os.path.join(args.out, "session-cost.json")]):
        with open(path, "w") as f:
            json.dump(report, f, indent=1)
    with tarfile.open(os.path.join(args.out, "session-cost.tgz"), "w:gz") as tar:
        for name in sorted(os.listdir(args.out)):
            if name.endswith((".json", ".txt")):
                tar.add(os.path.join(args.out, name), arcname=name)
        if scratch and os.path.exists(os.path.join(scratch, "app.log")):
            tar.add(os.path.join(scratch, "app.log"), arcname="app.log")
    return 0 if report.get("made", {}).get("sessions") else 1


if __name__ == "__main__":
    sys.exit(main())
