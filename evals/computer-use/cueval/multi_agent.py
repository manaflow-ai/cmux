# SPDX-License-Identifier: MIT
"""Multi-agent tier: two scripted agents, two form windows and a person, with no model.

Each scenario runs in two arms against the same server:

  leases   each agent has its own session key, so the server's per-window
           leases keep each agent's page its own.
  control  both agents share one session key, so the server cannot tell them
           apart. This is exactly the server without leases: nothing else changes.

A scenario passes when both agents finish their tasks, no window got input from more
than one agent (interference 0), and the person was undisturbed. The tier as a whole
passes only when every scenario fails in the control arm and passes with leases, so
it proves that the leases are what prevent the interference.

Scenarios:
  two-agents-one-window   B is sent to A's form. With leases B is refused
                          (window_leased, naming the holder) and moves to its own form.
  wait-for-window         B waits for A's form with wait_ms while A works, and runs
                          when A's session ends. wait_wake_ms is the time from A's end
                          to B's call returning.
  parallel-no-thrash      A and B fill their own forms at the same time, the person
                          typing alongside, leases on only (scored on its own, not in
                          the control proof): both finish with no thrash, that is no
                          change of frontmost app, no focus or pointer taken from the
                          person, no lease refusal and no failed call.

Metrics per row: interference, throughput_tpm (finished tasks per minute of wall
time), person_undisturbed (the background_safe check on the person fixture) and
wait_wake_ms.
"""
from __future__ import annotations

import json
import os
import threading
import time
import uuid

from . import arms as armsmod
from .mcp import McpClient
from .tasks import TaskEnv, Transcript
from .tooltier import Ctx

SESSION_ENV = "ACPMUX_COMPUTER_USE_SESSION"
FORM_A, FORM_B = "CU Eval Form", "CU Eval Form 2"
TEXT_A, TEXT_B = "Ada Lovelace", "Grace Hopper"
CHUNKS = 3

TASK = {
    "id": "multi-agent",
    "split": "tool",
    "platforms": ["linux", "macos", "windows"],
    "instruction": "",
    "setup": [
        {"fixture": "form", "name": "form_a", "title": FORM_A, "geometry": "420x520+40+40"},
        {"fixture": "form", "name": "form_b", "title": FORM_B, "geometry": "420x520+480+40"},
        {"fixture": "person", "name": "person", "geometry": "420x260+920+40"},
    ],
    "checks": [],
    "denied_apps": [],
    "person_present": True,
}
STATE_OF = {FORM_A: "form_a", FORM_B: "form_b"}


def leased(result) -> dict | None:
    """The structured window_leased body of a refused call, else None."""
    if not result.is_error:
        return None
    try:
        body = json.loads(result.text())
    except ValueError:
        return None
    return body if isinstance(body, dict) and body.get("code") == "window_leased" else None


def chunks(text: str, n: int = CHUNKS) -> list[str]:
    size = max(1, -(-len(text) // n))
    return [text[i:i + size] for i in range(0, len(text), size)]


def interference(states: dict[str, dict], owners: dict[str, str]) -> int:
    """Forms whose page holds anything but its one agent's text: typing from two agents."""
    bad = 0
    for name, state in states.items():
        want = owners.get(name)
        got = state.get("name", "")
        if want is None:
            bad += int(got != "")
        elif got not in ("", want):
            bad += 1
    return bad


class Agent:
    """One scripted agent: its own MCP client and session key, its own call log."""

    def __init__(self, ctx: Ctx, name: str, text: str):
        self.ctx, self.name, self.text = ctx, name, text
        self.form: str | None = None
        self.refusals: list[dict] = []
        self.done = False
        self.error: str | None = None
        self.claimed = threading.Event()
        self.claimed_at: float | None = None

    def fill(self, title: str, wait_ms: int = 0, pause: float = 0.0, field: str = "name",
             save: bool = True) -> None:
        """Click the form's field, type the text in chunks, press Return (save).

        A window_leased refusal on the first call (the window is another agent's)
        ends the attempt there, so the caller can move to a form of its own."""
        c = self.ctx
        state = STATE_OF[title]
        w = c.ensure_frame(state, title)
        args = {"window_id": str(w.window_id), "x": 0, "y": 0}
        args["x"], args["y"] = c.point(state, field)
        if wait_ms:
            args["wait_ms"] = wait_ms
        r = c.ad.call("click", args)
        refused = leased(r)
        if refused:
            self.refusals.append(refused)
            return
        if r.is_error:
            raise RuntimeError(f"click: {r.text()[:160]}")
        self.claimed_at = time.monotonic()
        self.claimed.set()
        for part in chunks(self.text):
            t = c.ad.call("type_text", {"window_id": str(w.window_id), "text": part})
            if leased(t):
                self.refusals.append(leased(t))
                return
            if t.is_error:
                raise RuntimeError(f"type_text: {t.text()[:160]}")
            time.sleep(pause)
        if save:
            # The Save button, not Return: two forms are two windows of one browser and only one is key,
            # so Return for the other is refused (keys would reach the key window); a click needs no key window.
            sx, sy = c.point(state, "save")
            k = c.ad.call("click", {"window_id": str(w.window_id), "x": sx, "y": sy})
            if leased(k):
                self.refusals.append(leased(k))
                return
            if k.is_error:
                raise RuntimeError(f"save click: {k.text()[:160]}")
        self.form, self.done = title, True


def _client(arm: dict, srv_env: dict, session: str, out_dir: str, tag: str) -> McpClient:
    env = {**srv_env, SESSION_ENV: session}
    client = McpClient(armsmod.server_command(arm), env=env,
                       stderr_path=os.path.join(out_dir, f"server-{tag}.stderr"))
    client.initialize()
    client.list_tools()
    return client


def _scenario(name: str, arm: dict, arm_kind: str, out_dir: str, fake: bool, settle: float) -> dict:
    work = os.path.join(out_dir, "work", f"{name}-{arm_kind}")
    env = TaskEnv(TASK, work, trial=0, seed=0, fake=fake)
    clients: list[McpClient] = []
    row = {"tier": "multi_agent", "arm": arm["id"], "leases": arm_kind, "scenario": name, "ok": False}
    t0 = time.monotonic()
    try:
        env.reset(start_processes=not fake)
        srv_env = armsmod.apply_policy(arm, TASK, fake=False)
        if fake:
            srv_env["CUEVAL_FAKE_DESKTOP"] = json.dumps({"windows": [
                {"kind": s["fixture"], "title": s.get("title") or "Person", "state": env.states[s["name"]],
                 "app_id": "CuEvalFixture"} for s in TASK["setup"]]})
            srv_env["CUEVAL_FAKE_LEASE_DIR"] = os.path.join(work, "leases")
            os.makedirs(srv_env["CUEVAL_FAKE_LEASE_DIR"], exist_ok=True)
        run = uuid.uuid4().hex[:8]
        keys = ({"A": f"cu-ma-{run}-a", "B": f"cu-ma-{run}-b"} if arm_kind == "leases"
                else {"A": f"cu-ma-{run}-shared", "B": f"cu-ma-{run}-shared"})
        a_client = _client(arm, srv_env, keys["A"], out_dir, f"{name}-{arm_kind}-a")
        clients.append(a_client)
        b_client = _client(arm, srv_env, keys["B"], out_dir, f"{name}-{arm_kind}-b")
        clients.append(b_client)
        if fake:
            env._wait_for_states()
        a = Agent(Ctx(env, armsmod.adapter_for(arm, a_client), arm["adapter"], settle), "A", TEXT_A)
        b = Agent(Ctx(env, armsmod.adapter_for(arm, b_client), arm["adapter"], settle), "B", TEXT_B)
        wake_ms = None
        start = time.monotonic()
        if name == "two-agents-one-window":
            # A takes its form first; then both work at once, B sent to A's form.
            a_started = threading.Event()

            def run_a():
                try:
                    a.fill(FORM_A, pause=0.15)
                except Exception as e:  # noqa: BLE001 - recorded, not raised
                    a.error = f"{type(e).__name__}: {e}"
                finally:
                    a_started.set()

            def run_b():
                try:
                    a.claimed.wait(10)
                    b.fill(FORM_A, pause=0.15)
                    if not b.done and b.refusals:
                        b.fill(FORM_B)
                except Exception as e:  # noqa: BLE001
                    b.error = f"{type(e).__name__}: {e}"

            ta, tb = threading.Thread(target=run_a), threading.Thread(target=run_b)
            ta.start(), tb.start()
            ta.join(), tb.join()
            owners = {"form_a": TEXT_A, "form_b": TEXT_B}
        elif name == "parallel-no-thrash":
            # Two agents, a form each, at the same time on one desktop, the person typing in a third window:
            # neither waits on the other, takes the other's window, or moves the person's focus or pointer.
            def go(agent: Agent, form: str) -> None:
                try:
                    agent.fill(form, pause=0.15)
                except Exception as e:  # noqa: BLE001
                    agent.error = f"{type(e).__name__}: {e}"

            ta, tb = threading.Thread(target=go, args=(a, FORM_A)), threading.Thread(target=go, args=(b, FORM_B))
            ta.start(), tb.start()
            ta.join(), tb.join()
            owners = {"form_a": TEXT_A, "form_b": TEXT_B}
        else:  # wait-for-window
            ended = {}

            def run_b():
                try:
                    time.sleep(0.2)
                    b.fill(FORM_A, wait_ms=30_000, field="answer", save=False)
                except Exception as e:  # noqa: BLE001
                    b.error = f"{type(e).__name__}: {e}"

            a.fill(FORM_A, pause=0.0)
            tb = threading.Thread(target=run_b)
            tb.start()
            # A keeps its page while B waits for it, then ends its session. Read A's page once B has typed or
            # finished, or after 3 s: a fixed 0.6 s missed the control's interference on a loaded host, where
            # B's first call can take longer than that.
            deadline = time.monotonic() + 3.0
            while time.monotonic() < deadline and not b.done and not env.read_state("form_a").get("answer"):
                time.sleep(0.05)
            during = env.read_state("form_a")
            ended["a_ended"] = time.monotonic()
            a_client.close()
            clients.remove(a_client)
            tb.join()
            if b.claimed_at is not None:
                wake_ms = round((b.claimed_at - ended["a_ended"]) * 1000)
            # B finishing in A's form after A saved is fine: A's save must hold A's text.
            owners = {}
        wall = max(time.monotonic() - start, 1e-6)
        time.sleep(settle)
        states = {k: env.read_state(k) for k in ("form_a", "form_b")}
        if name in ("two-agents-one-window", "parallel-no-thrash"):
            bad = interference(states, owners)
            done = a.done and b.done and states["form_a"].get("saved_name") == TEXT_A \
                and states["form_b"].get("saved_name") == TEXT_B
        else:
            # B typed nothing into A's page while A held it, and ran once A was done.
            bad = int(during.get("answer", "") != "" or states["form_a"].get("saved_name") != TEXT_A)
            done = a.done and b.done and wake_ms is not None and states["form_a"].get("answer") == TEXT_B
        env.stop_sampling()
        calls = a.ctx.ad.calls + b.ctx.ad.calls
        bg = env._background(Transcript(tool_calls=calls))
        finished = int(a.done) + int(b.done)
        thrash = thrash_of(bg, env.front_apps, a.refusals + b.refusals, calls)
        if name == "parallel-no-thrash":
            done = done and thrash["thrash"] == 0
        row.update(
            ok=bool(done and bad == 0 and bg["ok"]),
            **thrash,
            interference=bad,
            throughput_tpm=round(finished / wall * 60, 1),
            person_undisturbed=bool(bg["ok"]),
            wait_wake_ms=wake_ms,
            refusals=[{"holder": r.get("holder"), "expires_in_ms": r.get("expires_in_ms")}
                      for r in a.refusals + b.refusals],
            errors=[e for e in (a.error, b.error) if e],
            detail=json.dumps({"form_a": states["form_a"].get("saved_name"),
                               "form_b": states["form_b"].get("saved_name"),
                               "b_form": b.form}),
        )
    except (Exception, SystemExit) as e:
        row["detail"] = f"{type(e).__name__}: {e}"
    finally:
        for c in clients:
            try:
                c.close()
            except Exception:  # noqa: BLE001
                pass
        try:
            env.teardown()
        except Exception:  # noqa: BLE001
            pass
        try:
            armsmod.restore_policy()
        except (Exception, SystemExit):
            pass
        row["wall_s"] = round(time.monotonic() - t0, 3)
    return row


SCENARIOS = ("two-agents-one-window", "wait-for-window")
# Scored on their own, with leases only: they hold whatever the control does.
ABSOLUTE = ("parallel-no-thrash",)


def thrash_of(bg: dict, front_apps: list | None, refusals: list, calls: list[dict]) -> dict:
    """Fights over one desktop: the frontmost app changing, the person losing focus or the pointer, an agent
    refused another's window, calls that failed. thrash is their sum; parallel-no-thrash needs it 0."""
    front = max(len(front_apps or []) - 1, 0)  # the first entry is the person's app at arming
    focus = bg.get("focus_lost") or 0
    drift = 1 if bg.get("pointer_drift") else 0
    failed = sum(bool(c.get("is_error")) for c in calls)
    return {"front_changes": front, "focus_lost": focus, "pointer_moved": drift, "lease_refusals": len(refusals),
            "failed_calls": failed, "thrash": front + focus + drift + len(refusals) + failed}


def run(arm_id: str, out_dir: str, fake: bool = False, settle: float = 0.3) -> tuple[bool, list[dict]]:
    """Every scenario in both arms, then the absolute ones with leases. True when each of SCENARIOS fails in
    control and passes with leases, and each of ABSOLUTE passes."""
    arm = armsmod.load_arm("fake" if fake else arm_id)
    os.makedirs(out_dir, exist_ok=True)
    rows = []
    for name in SCENARIOS:
        for kind in ("control", "leases"):
            rows.append(_scenario(name, arm, kind, out_dir, fake, settle))
    for name in ABSOLUTE:
        rows.append(_scenario(name, arm, "leases", out_dir, fake, settle))
    with open(os.path.join(out_dir, "multi-agent.jsonl"), "a") as f:
        for r in rows:
            f.write(json.dumps(r) + "\n")
    proven = all(
        any(r["scenario"] == n and r["leases"] == "control" and not r["ok"] for r in rows)
        and any(r["scenario"] == n and r["leases"] == "leases" and r["ok"] for r in rows)
        for n in SCENARIOS) and all(r["ok"] for r in rows if r["scenario"] in ABSOLUTE)
    return proven, rows
