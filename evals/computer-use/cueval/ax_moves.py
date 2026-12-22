# SPDX-License-Identifier: MIT
"""Whether an element a client already holds keeps its true place when the window or the pane moves. After each move the
held element's frame is read for up to 3 s with nothing else read, then either clicked by that frame or, in the other half
of the trials, the first element at its true place is asked for. Rows go to ax-moves.jsonl.

The true place is not read before the click or the hit test, because reading the tree is what may repair the frame: moves go
back and forth between two places, and the place of the element at each is read at the end of an earlier trial."""

from __future__ import annotations

import json
import os
import re
import subprocess
import time

from .ax_tier import SAMPLE, App, Invalid, Raw, cover, uncover, wait

WINDOW = {"window set": 30, "title bar drag": 10, "left edge drag": 10, "bottom edge drag": 10, "other display": 10, "during a title bar drag": 10,
          "background: window set": 10, "covered: window set": 10}
PANE = {"divider drag": 10, "hidden tab: window set": 10, "sidebar": 10, "background: sidebar": 10, "covered: sidebar": 10}


def close(a, b) -> bool:
    return bool(a and b) and abs(a[0] - b[0]) < 1.5 and abs(a[1] - b[1]) < 1.5


class Moves:
    def __init__(self, app: App, right: bool):
        self.app, self.raw, self.right = app, app.raw, right
        self.home, self.known = app.window["frame"], {}

    def target(self) -> dict:
        """Kit Plain, of the right-hand pane when there are two, by a fresh search from the application."""
        q = {"pid": self.app.pid, "role": "AXButton", "label": "Kit Plain"}
        found = [e for e in self.raw.ask("find", **q)["found"] if e.get("frame")]
        if not found:
            raise Invalid("no Kit Plain")
        return max(found, key=lambda e: e["frame"][0]) if self.right else found[0]

    def drag(self, x, y, tx, ty):
        self.raw.ask("drag", x=x, y=y, tx=tx, ty=ty)

    def tab(self, helpers: bool) -> None:
        """Selects the helper's tab, or the other one of its pane."""
        ours = self.app.tab
        tabs = [e for e in self.raw.ask("find", pid=self.app.pid, role="AXRadioButton")["found"]
                if str(e.get("AXIdentifier")).startswith("cmux.tabs.tab.") and e["frame"][0] < 900]
        pick = [e for e in tabs if (ours in e["AXIdentifier"]) == helpers]
        if not pick or self.raw.ask("action", h=pick[0]["h"], name="AXPress")["err"]:
            raise Invalid(f"no tab to select: {[e['AXIdentifier'] for e in tabs]}")

    def follow(self, i: int) -> dict:
        """How far the held element's frame is behind the window while a hand drags it. Two readings of the window, before
        and after the element's, bound where it can truly be."""
        there, (x, y, w, _) = i % 2 == 0, self.home
        held, win = self.target(), self.app.find_window()
        dx, dy = (held["frame"][k] - win["frame"][k] for k in (0, 1))
        bar = x + 0.7 * w
        a, b = (bar, y + 12), (bar + 160, y + 92)
        a, b = (a, b) if there else (b, a)
        rows = self.raw.ask("follow", h=held["h"], window=win["h"], x=a[0], y=a[1], tx=b[0], ty=b[1])["rows"]

        def off(lo, hi, v):
            lo, hi = min(lo, hi), max(lo, hi)
            return max(0.0, lo - v, v - hi)
        behind = [max(off(r[1] + dx, r[5] + dx, r[3]), off(r[2] + dy, r[6] + dy, r[4])) for r in rows]
        moving = [v for r, q, v in zip(rows, rows[1:], behind[1:]) if r[1] != q[1]]
        truth = self.target()["frame"]
        return {"moved": bool(moving), "samples": len(rows), "behind_max": max(behind), "behind_moving": sorted(moving)[len(moving) // 2] if moving else None,
                "behind_at_the_end": behind[-1], "truth": truth, "first_read_right": not moving or max(moving) < 1.5,
                "right_after_ms": 0.0 if behind[-1] < 1.5 else None}

    def go(self, case: str, there: bool) -> None:
        x, y, w, h = self.home
        kind = case.split(": ")[-1]
        win = self.app.window
        if kind == "window set":
            r = self.raw.ask("set", h=win["h"], name="AXPosition", point=[x + 40 * there, y + 40 * there])
        elif kind == "other display":
            r = self.raw.ask("set", h=win["h"], name="AXPosition", point=[x + 1500 * there, y + 100 * there])
        elif kind == "title bar drag":
            bar = x + 0.7 * w
            a, b = (bar, y + 12), (bar + 40, y + 52)
            r = self.drag(*(a + b if there else b + a))
        elif kind == "left edge drag":
            r = self.drag(*((x + 1, y + 350, x + 41, y + 350) if there else (x + 41, y + 350, x + 1, y + 350)))
        elif kind == "bottom edge drag":
            r = self.drag(*((x + 500, y + h - 1, x + 500, y + h - 41) if there else (x + 500, y + h - 41, x + 500, y + h - 1)))
        elif kind == "divider drag":
            d = self.divider
            r = self.drag(*((d, y + 350, d - 60, y + 350) if there else (d - 60, y + 350, d, y + 350)))
        else:
            toggle = self.raw.ask("find", pid=self.app.pid, id="cmux.titlebar.toggleSidebar", first=True)["found"]
            r = self.raw.ask("action", h=toggle[0]["h"], name="AXPress") if toggle else {"err": "no sidebar button"}
        if (r or {}).get("err"):
            raise Invalid(f"the move was refused: {r}")

    def prepare(self, case: str) -> None:
        a = self.app
        a.command(op="reset")
        self.raw.ask("forget")
        a.window = a.find_window()
        a.front(a.recorder.pid if case.startswith("background") else a.pid)
        if case.startswith("covered"):
            cover(None, a)
        if case == "divider drag":
            panes = sorted((n["frame"] for n in self.raw.ask("tree", pid=a.pid)["nodes"] if n.get("AXRole") == "AXGroup" and n.get("frame")
                            and n["frame"][3] > 500 and 300 < n["frame"][2] < 1000), key=lambda f: f[0])
            if len(panes) < 2:
                raise Invalid(f"no two panes: {panes}")
            self.divider = (panes[0][0] + panes[0][2] + panes[-1][0]) / 2

    def trial(self, case: str, i: int) -> dict:
        if case.startswith("during"):
            return self.follow(i)
        there = i % 2 == 0
        row = {"case": case, "i": i, "to": "there" if there else "back"}
        held = self.target()
        from_ = held["frame"]
        if case.startswith("hidden"):
            self.tab(helpers=False)
            time.sleep(0.8)
            if self.raw.ask("find", pid=self.app.pid, role="AXButton", label="Kit Plain", first=True)["found"]:
                raise Invalid("the helper's tab still shows")
        self.go(case, there)
        if case.startswith("hidden"):
            time.sleep(0.8)
            self.tab(helpers=True)
        start, samples = time.monotonic(), []
        while (s := time.monotonic() - start) < 3:
            f = self.raw.ask("describe", h=held["h"]).get("frame")
            samples.append((s, f))
            time.sleep(0.02 if s < 0.6 else 0.1)
        kind, known = "click" if i % 4 < 2 else "hit", self.known.get((case, there))
        before = dict(self.app.state(self.app.pane).get("counts") or {})
        if kind == "hit" and known and not case.startswith("covered"):
            x, y = known[0] + known[2] / 2, known[1] + known[3] / 2
            for name, q in (("app", {"pid": self.app.pid}), ("system", {})):
                if name == "app" or i % 8 > 5:  # one of them first in half of the trials would need twice as many; the app's is what tools use
                    e = self.raw.ask("hit", x=x, y=y, **q).get("element") or {}
                    row.setdefault("hit", {})[name] = {"role": e.get("AXRole"), "right": "Kit Plain" in (e.get("AXTitle"), e.get("AXDescription"))}
        elif kind == "click" and samples[-1][1] and not case.startswith(("covered", "background")):
            f = samples[-1][1]
            self.raw.ask("click", x=f[0] + f[2] / 2, y=f[1] + f[3] / 2)
            time.sleep(0.9)
            after = self.app.state(self.app.pane).get("counts") or {}
            row["clicked"] = {k: v - before.get(k, 0) for k, v in after.items() if v != before.get(k, 0)}
            row["click_ok"] = row["clicked"] == {"kit-plain": 1}
        truth = self.target()["frame"]
        self.known[case, there] = truth
        wrong = [s for s, f in samples if not close(f, truth)]
        row.update(moved=not close(from_, truth), truth=truth, last_held=samples[-1][1], samples=len(samples),
                   first_read_right=close(samples[0][1], truth), right_after_ms=None if not close(samples[-1][1], truth) else round(1000 * (wrong[-1] if wrong else 0), 1))
        return row


def run(condition: str, app_path: str, out: str, axclient: str, cua_bin: str, session: int, only: str | None, helper_from: str | None) -> None:
    raw = Raw(axclient)
    os.makedirs(out, exist_ok=True)
    f = open(os.path.join(out, "ax-moves.jsonl"), "a")
    try:
        for right in (False, True) if condition != "standalone" else (False,):
            app = App(condition, app_path, os.path.join(out, f"run-moves-{condition}-{session}-{int(right)}"), raw, cua_bin, helper_from)
            try:
                app.start()
                if right:  # a second helper in the right-hand pane, so that the divider moves its corner
                    app.action("focusRight")
                    app.tab, app.pane = app.open(os.path.join(helper_from or app_path, SAMPLE)), 2
                    wait(lambda: app.state(), 10)
                    time.sleep(2)
                m = Moves(app, right)
                cases = {"divider drag": 10} if right else WINDOW | ({} if condition == "standalone" else {k: v for k, v in PANE.items() if k != "divider drag"})
                for case, n in cases.items():
                    if only and not re.search(only, case):
                        continue
                    try:
                        m.prepare(case)
                        for i in range(n):
                            row = {"tier": "ax-moves", "condition": condition, "session": session, "at": time.time(), "case": case, "i": i}
                            try:
                                row |= m.trial(case, i)
                            except Exception as e:
                                row["invalid"] = f"{type(e).__name__}: {e}"
                            f.write(json.dumps(row) + "\n")
                            f.flush()
                            print(condition, case, i, {k: row.get(k) for k in ("invalid", "moved", "behind_max", "behind_moving", "first_read_right", "right_after_ms", "clicked", "hit") if row.get(k) is not None}, flush=True)
                    except Exception as e:
                        f.write(json.dumps({"tier": "ax-moves", "condition": condition, "case": case, "invalid": f"{type(e).__name__}: {e}"}) + "\n")
                        print(condition, case, "INVALID", e, flush=True)
                    finally:
                        if case.startswith("covered") and getattr(app, "cover", None):
                            uncover(None, app)
                            app.cover = None
                        w = app.find_window()
                        raw.ask("set", h=w["h"], name="AXPosition", point=m.home[:2])
                        raw.ask("set", h=w["h"], name="AXSize", size=m.home[2:])
                        time.sleep(0.5)
            finally:
                app.stop()
    finally:
        f.close()
        raw.close()
