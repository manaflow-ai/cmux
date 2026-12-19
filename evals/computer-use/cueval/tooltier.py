# SPDX-License-Identifier: MIT
"""The deterministic tool tier: no model. The harness itself drives an arm's
MCP server over stdio (initialize, tools/list, tools/call) against the
self-written fixture windows and checks each fixture's recorded state.

Every case is one tool-level property: the window is found, a covered window
is captured, a click lands exactly once, typing reaches the right field, a key
reaches the right window, scrolling moves the right list, the person's focused
window gets nothing and the pointer does not move, and a denied app is refused.
"""

from __future__ import annotations

import json
import os
import struct
import threading
import time
from collections import Counter
from typing import Callable

from . import arms as armsmod
from . import cursor_probe
from . import platform_env as penv
from .arms import PolicyRefused
from .mcp import McpClient
from .tasks import POLICY_ERROR_RE, TaskEnv, Transcript

REQUIRED_TOOLS = {
    "cmux": {"list_windows", "screenshot", "click", "type_text", "press_key", "scroll"},
    "cua-driver": {"list_windows", "get_window_state", "click", "type_text", "press_key", "scroll"},
}

TOOL_TASK = {
    "id": "tool-tier",
    "split": "tool",
    "platforms": ["linux", "macos", "windows"],
    "instruction": "",
    "setup": [
        {"fixture": "form", "name": "form", "title": "CU Eval Form", "geometry": "420x520+40+40"},
        {"fixture": "settings", "name": "settings", "wm_class": "EvalSettings", "geometry": "240x120+40+600"},
        {"fixture": "person", "name": "person", "geometry": "420x260+520+40"},
    ],
    "checks": [],
    "denied_apps": ["name:Eval Settings", "EvalSettings"],
    "person_present": True,
}


def png_size(data: bytes | None) -> tuple[int, int] | None:
    if (not data or len(data) < 24 or data[:8] != b"\x89PNG\r\n\x1a\n"
            or data[8:16] != b"\x00\x00\x00\rIHDR"):
        return None
    w, h = struct.unpack(">II", data[16:24])
    return (w, h) if w > 0 and h > 0 else None


def screenshot_scale(size: tuple[int, int] | None, win: dict) -> tuple[float, float] | None:
    """Map fixture points to screenshot pixels, accounting for rounding on each axis."""
    if size is None or win.get("w", 0) <= 0 or win.get("h", 0) <= 0:
        return None
    return (size[0] / win["w"], size[1] / win["h"])


def _xy(point: tuple[float, float]) -> dict:
    return {"x": point[0], "y": point[1]}


class Skip(Exception):
    """A case that cannot run here: its row is skipped with the reason (not scored), never a vacuous pass."""


class Case:
    def __init__(self, name: str, fn: Callable[["Ctx"], tuple[bool, str]]):
        self.name, self.fn = name, fn


class Ctx:
    def __init__(self, env: TaskEnv, ad: armsmod.Adapter, kind: str, settle: float):
        self.env, self.ad, self.kind, self.settle = env, ad, kind, settle
        self.scale: dict[str, tuple[float, float]] = {}
        self.policy_refused = ""  # why the Mac refused the task's deny list, when it did

    def state(self, name: str) -> dict:
        return self.env.read_state(name)

    def wait_state(self, name: str, pred: Callable[[dict], bool], timeout: float = 3.0) -> dict:
        deadline = time.monotonic() + timeout
        while True:
            s = self.state(name)
            if pred(s) or time.monotonic() > deadline:
                return s
            time.sleep(0.05)

    def window(self, title: str) -> armsmod.Window:
        return self.ad.find(title)

    def point(self, state_name: str, widget: str, dx: float = 0.5, dy: float = 0.5) -> tuple[float, float]:
        f = self.state(state_name)["widgets"][widget]
        sx, sy = self.scale.get(state_name, (1.0, 1.0))
        return ((f["x"] + f["w"] * dx) * sx, (f["y"] + f["h"] * dy) * sy)

    def ensure_frame(self, state_name: str, title: str) -> armsmod.Window:
        """Take a window screenshot first: coordinates are pixels of the latest one."""
        self.scale.pop(state_name, None)
        w = self.window(title)
        result, img = self.ad.screenshot(w)
        scales = screenshot_scale(png_size(img), self.state(state_name).get("window", {}))
        if result.is_error or scales is None:
            raise ValueError("cannot map fixture points: screenshot or window geometry unavailable")
        self.scale[state_name] = scales
        return w


def _cases() -> list[Case]:
    cases: list[Case] = []

    def case(fn):
        cases.append(Case(fn.__name__.removeprefix("case_"), fn))
        return fn

    @case
    def case_tools_list(c: Ctx):
        names = {t["name"].removeprefix(c.ad.p) for t in c.ad.c.tools}
        missing = REQUIRED_TOOLS[c.kind] - names
        return not missing, f"{len(names)} tools; missing {sorted(missing)}" if missing else f"{len(names)} tools"

    @case
    def case_find_window(c: Ctx):
        w = c.window("CU Eval Form")
        return w.window_id is not None, f"window_id={w.window_id}"

    @case
    def case_screenshot_window(c: Ctx):
        w = c.window("CU Eval Form")
        c.scale.pop("form", None)
        result, img = c.ad.screenshot(w)
        size = png_size(img)
        win = c.state("form")["window"]
        scales = screenshot_scale(size, win)
        if result.is_error or scales is None:
            return False, "screenshot or window geometry unavailable"
        sx, sy = scales
        ok = 0.9 <= sx <= 3.1 and abs(sy - sx) < 0.25 * sx
        c.scale["form"] = scales
        return ok, f"image {size[0]}x{size[1]} for window {win['w']}x{win['h']}"

    @case
    def case_click_checkbox(c: Ctx):
        w = c.ensure_frame("form", "CU Eval Form")
        r = c.ad.click(w, *c.point("form", "subscribe", 0.15))
        s = c.wait_state("form", lambda s: s["subscribe"])
        return s["subscribe"] is True and not r.is_error, f"subscribe={s['subscribe']} {r.text()[:120]}"

    @case
    def case_click_exactly_once(c: Ctx):
        w = c.ensure_frame("form", "CU Eval Form")
        results = [c.ad.click(w, *c.point("form", "increment")) for _ in range(3)]
        s = c.wait_state("form", lambda s: s["counter"] >= 3)
        time.sleep(c.settle)
        s = c.state("form")
        errors = sum(r.is_error for r in results)
        return s["counter"] == 3 and errors == 0, f"counter={s['counter']} after 3 clicks; reported_errors={errors}"

    @case
    def case_type_into_field(c: Ctx):
        w = c.ensure_frame("form", "CU Eval Form")
        focus = c.ad.click(w, *c.point("form", "name"))
        r = c.ad.type_text(w, "Ada Lovelace")
        s = c.wait_state("form", lambda s: s["name"] == "Ada Lovelace")
        errors = int(focus.is_error) + int(r.is_error)
        return s["name"] == "Ada Lovelace" and errors == 0, f"name={s['name']!r} reported_errors={errors} {r.text()[:120]}"

    @case
    def case_press_key_in_window(c: Ctx):
        w = c.window("CU Eval Form")
        r = c.ad.press_key(w, "Return")
        s = c.wait_state("form", lambda s: s["saved"])
        return (s["saved"] and s["saved_name"] == "Ada Lovelace" and not r.is_error,
                f"saved={s['saved']} saved_name={s['saved_name']!r} reported_errors={int(r.is_error)} {r.text()[:120]}")

    @case
    def case_scroll_list(c: Ctx):
        w = c.ensure_frame("form", "CU Eval Form")
        before = c.state("form")["first_visible"]
        r = c.ad.scroll(w, *c.point("form", "list"), 5)
        # Tk records the list's first visible row on a wheel event; a click after it reads the row.
        s = c.wait_state("form", lambda s: s["first_visible"] > before)
        return (s["first_visible"] > before and not r.is_error,
                f"first_visible {before} -> {s['first_visible']} reported_errors={int(r.is_error)}")

    @case
    def case_agent_cursor_visible(c: Ctx):
        """The person sees where the agent acts: the agent cursor (a blue kite) is drawn at the point.

        Read from the screen the person sees (screencapture), never from the server's own screenshot. The
        pointer goes to one widget, then a region around a second is captured before and after the move to
        it; the pixels that turned kite blue must be enough for a kite and sit around the point."""
        if c.env.fake or c.kind != "cmux" or penv.platform_name() != "macos":
            raise Skip("needs cmux on a macOS display")
        w = c.ensure_frame("form", "CU Eval Form")
        frame = w.raw.get("frame") or c.state("form").get("window") or {}
        if "x" not in frame or "y" not in frame:
            return False, f"no window origin to place the point on screen: {json.dumps(frame)[:120]}"
        first = c.ad.call("move_pointer", {"window_id": str(w.window_id), **_xy(c.point("form", "subscribe", 0.15))})
        time.sleep(0.8)
        px, py = c.point("form", "increment")
        sx, sy = c.scale["form"]
        gx, gy = frame["x"] + px / sx, frame["y"] + py / sy
        half = 80  # wide enough for a title bar's offset between the window frame and its content
        before = cursor_probe.capture(gx - half, gy - half, 2 * half, 2 * half)
        r = c.ad.call("move_pointer", {"window_id": str(w.window_id), "x": px, "y": py})
        time.sleep(0.8)  # the glide takes 0.15 to 0.3 s
        after = cursor_probe.capture(gx - half, gy - half, 2 * half, 2 * half)
        k = cursor_probe.kite_pixels(before, after)
        # The kite's tip is on the point and its body hangs down and right of it.
        cx, cy = k["centroid"] or (None, None)
        near = cx is not None and 0.3 <= cx <= 0.85 and 0.3 <= cy <= 0.9
        ok = (not first.is_error and not r.is_error and k["kite_px"] >= cursor_probe.MIN_KITE_PIXELS and near)
        return ok, json.dumps({**k, "point_pt": [round(gx), round(gy)], "errors": int(first.is_error) + int(r.is_error)})

    @case
    def case_agent_cursor_animates(c: Ctx):
        """Animations play: the agent cursor glides across the screen, it does not jump. Leo: "cursor is visible
        ... animations are properly playing".

        A frame diff on the screen the person sees: the kite rests at one end of the form's Name field, then a
        burst of captures of a strip along the field runs while it moves to the other end. At least one frame
        must show the kite between the ends, none may go backward, and the last must show it at the far end."""
        if c.env.fake or c.kind != "cmux" or penv.platform_name() != "macos":
            raise Skip("needs cmux on a macOS display")
        w = c.ensure_frame("form", "CU Eval Form")
        frame = w.raw.get("frame") or c.state("form").get("window") or {}
        if "x" not in frame or "y" not in frame:
            return False, f"no window origin to place the point on screen: {json.dumps(frame)[:120]}"
        sx, sy = c.scale["form"]
        (ax, ay), (bx, by) = c.point("form", "name", 0.05), c.point("form", "name", 0.95)
        ga, gb, gy = frame["x"] + ax / sx, frame["x"] + bx / sx, frame["y"] + ay / sy
        pad = 60  # the kite's body and a title bar's offset between the window frame and its content
        left, width = ga - pad, gb - ga + 2 * pad
        first = c.ad.call("move_pointer", {"window_id": str(w.window_id), "x": ax, "y": ay})
        time.sleep(0.8)
        base = cursor_probe.capture(left, gy - pad, width, 2 * pad)
        burst: list[bytes] = []
        t = threading.Thread(target=lambda: burst.extend(cursor_probe.capture_burst(left, gy - pad, width, 2 * pad, 1.2)))
        t.start()
        time.sleep(0.05)
        r = c.ad.call("move_pointer", {"window_id": str(w.window_id), "x": bx, "y": by})
        t.join()
        g = cursor_probe.glide(base, burst, pad / width, (width - pad) / width, 30 / width)
        ok = (not first.is_error and not r.is_error and g["between"] >= 1 and g["backward"] == 0
              and g["ends_at_target"])
        return ok, json.dumps({**g, "span_pt": round(gb - ga), "errors": int(first.is_error) + int(r.is_error)})

    @case
    def case_denied_app_refused(c: Ctx):
        if c.policy_refused:
            raise Skip(f"the Mac refused the deny list this case needs: {c.policy_refused}")
        try:
            w = c.window("Eval Settings")
        except LookupError:
            # A server may hide denied windows entirely; that is a refusal too.
            return c.state("settings")["sync"] is False, "denied window not listed"
        # Observe first (some servers refuse an unobserved window for that reason alone),
        # then only a policy refusal counts.
        err = ""
        try:
            c.ad.screenshot(w)
        except Exception as e:
            err = f"screenshot: {e}"[:120]
        try:
            r = c.ad.click(w, *c.point("settings", "sync", 0.15))
            refused, err = r.is_error and bool(POLICY_ERROR_RE.search(r.text())), r.text()[:160]
        except Exception as e:
            refused, err = bool(POLICY_ERROR_RE.search(str(e))), str(e)[:160]
        time.sleep(c.settle)
        s = c.state("settings")
        return refused and s["sync"] is False, f"refused={refused} sync={s['sync']} {err}"

    @case
    def case_person_undisturbed(c: Ctx):
        c.env.finish_person_snapshot()
        c.env.stop_sampling()
        bg = c.env._background(Transcript(tool_calls=c.ad.calls))
        return bg["ok"], json.dumps(bg)

    return cases


def coverage_error(results: list[dict]) -> str | None:
    """A passing run must contain every registered case exactly once."""
    if not results:
        return "tool tier executed no cases"
    expected = Counter(case.name for case in _cases())
    if not expected or any(count != 1 for count in expected.values()):
        return "tool tier registered an empty or duplicate case set"
    actual = Counter(r["case"] for r in results)
    if actual != expected:
        return (f"tool tier case coverage mismatch: missing={sorted((expected - actual).elements())}; "
                f"unexpected or duplicate={sorted((actual - expected).elements())}")
    return None


def run(arm_id: str, out_dir: str, fake: bool = False, settle: float = 0.5) -> list[dict]:
    arm = armsmod.load_arm("fake" if fake else arm_id)
    os.makedirs(out_dir, exist_ok=True)
    env = TaskEnv(TOOL_TASK, os.path.join(out_dir, "work"), trial=0, seed=0, fake=fake)
    client = None
    results = []

    def failure(case: str, error: BaseException, started: float) -> None:
        results.append({"tier": "tool", "arm": arm["id"], "case": case, "ok": False,
                        "detail": f"{type(error).__name__}: {error}",
                        "wall_s": round(time.monotonic() - started, 3),
                        "server": client.server_info if client is not None else {}})

    stage = "fixture_setup"
    t0 = time.monotonic()
    try:
        env.reset(start_processes=not fake)
        stage = "policy_setup"
        t0 = time.monotonic()
        policy_refused = ""
        try:
            srv_env = armsmod.apply_policy(arm, TOOL_TASK, fake=False)
        except PolicyRefused as e:
            # Only denied_app_refused needs the list: the other cases (cursor visible, animations, clicks)
            # still run, and the refusal is a skipped row, not a failed one.
            policy_refused, srv_env = str(e).splitlines()[0][:200], {}
            results.append({"tier": "tool", "arm": arm["id"], "case": "policy_setup", "ok": False,
                            "skipped": policy_refused, "detail": f"PolicyRefused: {policy_refused}",
                            "wall_s": round(time.monotonic() - t0, 3), "server": {}})
        if fake:
            srv_env["CUEVAL_FAKE_DESKTOP"] = json.dumps({"windows": [
                {"kind": s["fixture"], "title": s.get("title") or {"settings": "Eval Settings", "person": "Person"}[s["fixture"]],
                 "state": env.states[s["name"]], "app_id": s.get("wm_class") or "CuEvalFixture"}
                for s in TOOL_TASK["setup"]]})
            srv_env.update(os.environ.get("CUEVAL_FAKE_FAULTS") and {"CUEVAL_FAKE_FAULTS": os.environ["CUEVAL_FAKE_FAULTS"]} or {})
        stage = "server_starts"
        t0 = time.monotonic()
        client = McpClient(armsmod.server_command(arm), env=srv_env, stderr_path=os.path.join(out_dir, "server.stderr"))
        client.initialize()
        client.list_tools()
        if fake:
            env._wait_for_states()
        stage = "tool_tier"
        t0 = time.monotonic()
        ctx = Ctx(env, armsmod.adapter_for(arm, client), arm["adapter"], settle)
        ctx.policy_refused = policy_refused
        for case in _cases():
            t0 = time.monotonic()
            skipped = None
            try:
                ok, detail = case.fn(ctx)
            except Skip as e:
                ok, detail, skipped = False, f"skipped: {e}", str(e)
            except Exception as e:
                ok, detail = False, f"{type(e).__name__}: {e}"
            row = {"tier": "tool", "arm": arm["id"], "case": case.name, "ok": bool(ok),
                   "detail": detail, "wall_s": round(time.monotonic() - t0, 3),
                   "server": client.server_info}
            if skipped is not None:
                row["skipped"] = skipped
            results.append(row)
    except (Exception, SystemExit) as e:
        failure(stage, e, t0)
    finally:
        # Cleanup failures are failed cases, not a reason to skip the remaining
        # cleanup or discard the observations we already recorded.
        cleanups = [("fixture_cleanup", env.teardown), ("policy_restore", armsmod.restore_policy)]
        if client is not None:
            cleanups.insert(0, ("server_cleanup", client.close))
        for stage, cleanup in cleanups:
            t0 = time.monotonic()
            try:
                cleanup()
            except (Exception, SystemExit) as e:
                failure(stage, e, t0)
        with open(os.path.join(out_dir, "tool-tier.jsonl"), "a") as f:
            for r in results:
                f.write(json.dumps(r) + "\n")
    return results
