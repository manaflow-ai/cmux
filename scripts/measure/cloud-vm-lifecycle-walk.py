#!/usr/bin/env python3
"""The app half of scripts/measure/cloud-vm-lifecycle-walk.sh: one pass of the Cloud machine lifecycle in a NIGHTLY copy.

  cloud-vm-lifecycle-walk.py run --pass fresh|existing --pid-file F --control-socket S --out DIR [--app APP] [--dmg URL]
  cloud-vm-lifecycle-walk.py sweep --out DIR --control-socket S

run drives the copy's own actions (action.run on its control socket: the same registry entries the palette, menus and
`cmux vm` reach), and after each step reads the machine list the app holds and takes a window and desktop shot plus
the accessibility outline, so each step shows what a person sees:
  1 list      cloudListMachines: loaded, signed in, the machines already there
  2 create    newCloudMachine (small, named): seconds to an answer, then to `running` in the list
  3 open      cloudOpenMachine: the machine's workspace in the window
  4 pause     cloudPauseMachine: what the run answers, seconds to `paused` in the list
  5 resume    cloudResumeMachine: what the run answers, seconds to `running` in the list
  6 delete    cloudKillMachine (confirm): what it answers, seconds until the list drops it
  7 failure   cloudResumeMachine on the deleted machine: the error a person (or script) is shown
Each step prints `CVW STEP pass=P name=N ok=… s=… said=…`. Every machine made is written to made-machines and
deleted in a finally; sweep deletes any left (the shell's cleanup).
"""
from __future__ import annotations

import argparse
import importlib.util
import json
import sys
import time
from pathlib import Path

HERE = Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location("cmr", HERE / "cloud-mvp-nightly-readback.py")
cmr = importlib.util.module_from_spec(spec)
spec.loader.exec_module(cmr)
lkr = cmr.lkr

SETTLE_S = 600  # create on a cold provider can take minutes; past this the step reads slow-or-stuck
RESULT: dict = {"passes": []}


def act(sock: str, action: str, target: str | None = None, args: dict | None = None, timeout: float = 120) -> tuple[dict, float]:
    params: dict = {"action": action, "wait": True}
    if target:
        params["target"] = target
    if args:
        params["args"] = args
    t0 = time.monotonic()
    reply = lkr.rpc(sock, "action.run", params, timeout=timeout)
    return answer(reply), round(time.monotonic() - t0, 2)


def answer(reply) -> dict:
    """The handler's fields of an action.run reply. The app puts them under `result` (ControlRouter+ActionRun.swift),
    next to the run's own fields; the walk's first fleet run (cmux run 46599568375) read the top level and saw no list."""
    if not isinstance(reply, dict):
        return {"error": f"action.run answered {type(reply).__name__}: {str(reply)[:200]}"}
    out = dict(reply)
    inner = out.pop("result", None)
    if isinstance(inner, dict):
        if isinstance(inner.get("result"), dict):  # a JSON-RPC envelope around the run's reply
            inner = answer(inner)
        out.update(inner)
    return out


def machines(sock: str) -> dict:
    reply, _ = act(sock, "cloudListMachines", timeout=40)
    return reply


def machine(sock: str, mid: str) -> dict | None:
    for m in machines(sock).get("machines") or []:
        if isinstance(m, dict) and m.get("machine_id") == mid:
            return m
    return None


def wait_status(sock: str, mid: str, want: set, seconds: float, gone: bool = False) -> tuple[str | None, float, list]:
    """Seconds until the list shows MID in a WANT status (or drops it, with gone); the statuses seen on the way."""
    t0, seen = time.monotonic(), []
    while time.monotonic() - t0 < seconds:
        m = machine(sock, mid)
        status = None if m is None else str(m.get("status"))
        if not seen or seen[-1] != status:
            seen.append(status)
        if (gone and m is None) or (status in want):
            return status, round(time.monotonic() - t0, 1), seen
        time.sleep(2)
    return None, round(time.monotonic() - t0, 1), seen


def brief(reply: dict) -> str:
    return json.dumps({k: v for k, v in reply.items() if k not in ("bootstrap", "machine_config", "enrollment")})[:400]


def record(out: Path, pas: str, pid: int, steps: list, name: str, ok: bool | None, secs, said, **extra) -> None:
    shot = cmr.dump(pid, out / pas, f"{len(steps) + 1:02d}-{name}")
    row = {"step": name, "ok": ok, "s": secs, "said": said, **extra, "shot": shot.get("shots"), "outline": shot.get("outline")}
    steps.append(row)
    print(f"CVW STEP pass={pas} name={name} ok={ok} s={secs} said={said}" +
          "".join(f" {k}={json.dumps(v)[:200]}" for k, v in extra.items()), flush=True)


def made(out: Path, mid: str) -> None:
    with open(out / "made-machines", "a") as handle:
        handle.write(mid + "\n")


def delete(sock: str, mid: str) -> dict:
    reply, _ = act(sock, "cloudKillMachine", f"machine:{mid}", {"confirm": True}, timeout=60)
    return reply


def run(a) -> int:
    out, pas = Path(a.out), a.pass_
    pid = int(lkr.wait_for(lambda: Path(a.pid_file).is_file() and Path(a.pid_file).read_text().strip(), 60) or 0)
    sock = lkr.wait_for(lambda: lkr.control_socket(pid, a.control_socket), 120, step=0.5) if pid else None
    if not sock:
        print("CVW FAIL rig: no control socket")
        return 3
    steps: list = []
    this = {"pass": pas, "steps": steps}
    RESULT["passes"].append(this)
    mid = None
    status = 0
    try:
        time.sleep(4)
        t0 = time.monotonic()
        listed = lkr.wait_for(lambda: (lambda r: r if r.get("loaded") else None)(machines(sock)), 90, step=2) or machines(sock)
        before = [(m.get("machine_id"), m.get("status")) for m in listed.get("machines") or [] if isinstance(m, dict)]
        record(out, pas, pid, steps, "list", bool(listed.get("loaded")), round(time.monotonic() - t0, 1),
               f"loaded={listed.get('loaded')} signed_in={(listed.get('account') or {}).get('signed_in')} count={listed.get('count')}",
               machines=before)
        if not listed.get("loaded"):
            raise cmr.ProductFailure(f"the machine list never loaded: {brief(listed)}")

        name = f"p4walk-{pas}-{int(time.time()) % 100000}"
        reply, secs = act(sock, "newCloudMachine", None, {"name": name, "size": "small"}, timeout=180)
        mid = reply.get("machine_id")
        if mid:
            made(out, mid)
        record(out, pas, pid, steps, "create", bool(mid) and not reply.get("error"), secs, brief(reply))
        if not mid:
            raise cmr.ProductFailure(f"create answered no machine_id: {brief(reply)}")
        st, s2, seen = wait_status(sock, mid, {"running"}, SETTLE_S)
        record(out, pas, pid, steps, "create-running", st == "running", s2, f"statuses {seen}")
        if st != "running":
            raise cmr.ProductFailure(f"create never read running in {SETTLE_S} s: {seen}")

        reply, secs = act(sock, "cloudOpenMachine", f"machine:{mid}", timeout=120)
        time.sleep(5)
        record(out, pas, pid, steps, "open", not reply.get("error"), secs, brief(reply))

        reply, secs = act(sock, "cloudPauseMachine", f"machine:{mid}", timeout=120)
        st, s2, seen = wait_status(sock, mid, {"paused"}, 300)
        record(out, pas, pid, steps, "pause", st == "paused" and not reply.get("error"), secs, brief(reply),
               list_paused_s=s2, statuses=seen)

        reply, secs = act(sock, "cloudResumeMachine", f"machine:{mid}", timeout=180)
        st, s2, seen = wait_status(sock, mid, {"running"}, 300)
        time.sleep(3)
        record(out, pas, pid, steps, "resume", st == "running" and not reply.get("error"), secs, brief(reply),
               list_running_s=s2, statuses=seen)

        reply, secs = act(sock, "cloudKillMachine", f"machine:{mid}", {"confirm": True}, timeout=120)
        st, s2, seen = wait_status(sock, mid, set(), 300, gone=True)
        record(out, pas, pid, steps, "delete", machine(sock, mid) is None and not reply.get("error"), secs, brief(reply),
               list_gone_s=s2, statuses=seen)
        gone = machine(sock, mid) is None
        dead = mid
        if gone:
            mid = None

        reply, secs = act(sock, "cloudResumeMachine", f"machine:{dead}", timeout=60)
        err = reply.get("error")
        record(out, pas, pid, steps, "resume-deleted", bool(err), secs, brief(reply))
    except cmr.ProductFailure as why:
        print(f"CVW FAIL pass={pas}: {why}", flush=True)
        this["failure"] = str(why)
        status = 1
    except cmr.RigFailure as why:
        print(f"CVW FAIL rig pass={pas}: {why}", flush=True)
        this["rig"] = str(why)
        status = 3
    finally:
        if mid:
            print(f"CVW cleanup delete {mid}: {brief(delete(sock, mid))}", flush=True)
        if any(s.get("ok") is False for s in steps) and status == 0:
            status = 1
        path = out / "result.json"
        prior = json.loads(path.read_text()) if path.is_file() else {"passes": []}
        prior["passes"].append(this)
        prior.update({"dmg": a.dmg})
        path.write_text(json.dumps(prior, indent=2))
        print("CLOUD_VM_WALK " + json.dumps({"pass": pas, "steps": [{k: s.get(k) for k in ("step", "ok", "s")} for s in steps],
                                              "failure": this.get("failure") or this.get("rig")}), flush=True)
    return status


def sweep(a) -> int:
    path = Path(a.out) / "made-machines"
    if not path.is_file() or not a.control_socket:
        return 0
    for mid in dict.fromkeys(path.read_text().split()):
        if machine(a.control_socket, mid) is not None:
            print(f"CVW sweep delete {mid}: {brief(delete(a.control_socket, mid))}")
    return 0


def main() -> int:
    p = argparse.ArgumentParser()
    p.add_argument("mode", choices=["run", "sweep"])
    p.add_argument("--pass", dest="pass_", default="fresh")
    p.add_argument("--pid-file")
    p.add_argument("--control-socket")
    p.add_argument("--out", required=True)
    p.add_argument("--app", default="")
    p.add_argument("--dmg", default="")
    a = p.parse_args()
    Path(a.out).mkdir(parents=True, exist_ok=True)
    return run(a) if a.mode == "run" else sweep(a)


if __name__ == "__main__":
    raise SystemExit(main())
