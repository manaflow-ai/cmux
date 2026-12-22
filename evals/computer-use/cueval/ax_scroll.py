# SPDX-License-Identifier: MIT
"""Where the time goes in "scroll to a row and press" with Peekaboo: the task as the tier runs it, with a longer limit and
every step written down. In half of the trials a second client asks cmux (or the app) and the helper one simple thing over
and over, so a process that stops answering shows; and after each reading a plain client asks for the row by itself.
The other half runs with nothing else reading, for the times. Rows go to ax-scroll.jsonl."""

from __future__ import annotations

import json
import os
import statistics
import threading
import time

from .ax_clients import Peekaboo
from .ax_tier import App, Raw, box, found, list_home

ROW = ("done-40", "AXCheckBox", "plan the picnic 40")


class Watch(threading.Thread):
    """One read of the app's own window and one of a control in the helper, about four times a second, each timed."""

    def __init__(self, axclient: str, app: App):
        super().__init__(daemon=True)
        self.raw, self.app, self.over, self.rows = Raw(axclient), app, threading.Event(), []

    def run(self):
        ask = self.raw.ask
        window = ask("windows", pid=self.app.pid)["windows"][0]["h"]
        save = ask("find", pid=self.app.pid, id="save", first=True)["found"][0]["h"]
        t0 = time.monotonic()
        while not self.over.is_set():
            row = {"at": round(time.monotonic() - t0, 2)}
            for name, h, attribute in (("app", window, "AXTitle"), ("helper", save, "AXEnabled")):
                t = time.monotonic()
                r = ask("get", h=h, name=attribute)
                row[name] = [round((time.monotonic() - t) * 1000, 1), r.get("err")]
            if self.app.in_pane:
                t = time.monotonic()
                r = self.app.rpc("debug.focus", timeout=20)
                row["socket"] = [round((time.monotonic() - t) * 1000, 1), r.get("error")]
            self.rows.append(row)
            self.over.wait(0.25)

    def end(self) -> list[dict]:
        self.over.set()
        self.join(30)
        self.raw.close()
        return self.rows


def run(condition: str, app_path: str, out: str, axclient: str, cua_bin: str, trials: int, session: int, tools: list[str], limit: float = 90) -> None:
    raw = Raw(axclient)
    os.makedirs(out, exist_ok=True)
    app = App(condition, app_path, os.path.join(out, f"run-scroll-{condition}-{session}"), raw, cua_bin)
    path = next(t.partition("=")[2] for t in tools if t.startswith("peekaboo="))
    f = open(os.path.join(out, "ax-scroll.jsonl"), "a")

    def plain(c) -> dict:
        """The row as a plain client finds it: in the tree or not, and what its reads answer."""
        t = time.monotonic()
        r = raw.ask("find", pid=app.pid, first=True, id=ROW[0])
        e = (r["found"] or [None])[0]
        d = {"in_tree": bool(e), "walk_ms": round(r["ms"]), "seen": r["seen"]}
        if e:
            d["reads"] = {n: raw.ask("get", h=e["h"], name=n).get("err") for n in ("AXRole", "AXFrame", "AXValue", "AXIdentifier")}
            d["frame"] = e.get("frame")
        d["ms"] = round((time.monotonic() - t) * 1000)
        return d

    def trial(c, watched: bool) -> dict:
        app.ready()
        start = time.monotonic()
        since = lambda: round(time.monotonic() - start, 2)
        t = time.monotonic()
        spot = found(c, ("done-4", "AXCheckBox", "book dentist 4"))
        first_look = round((time.monotonic() - t) * 1000)
        x, y, _, h = box(spot)
        app.list_at = (x + 20, y + h / 2)
        top = y + h / 2 - 90
        steps, aside = [], 0.0
        row = {"first_look_ms": first_look, "finished": False, "steps": steps}
        while time.monotonic() - start < limit:
            step = {"at": since()}
            steps.append(step)
            e, by, ms = c.locate(*ROW)
            step.update(look_ms=round(ms), elements=c.last.get("element_count"), row_found=bool(e), by=by, row_y=e and e.get("frame") and round(box(e)[1] - top), look_error=c.last.get("error"))
            if watched:
                step["plain"] = plain(c)
                aside += step["plain"]["ms"]
            if e and e.get("frame") and top - 5 < box(e)[1] + box(e)[3] / 2 < top + 220:
                r = c.press(e)
                row["press"] = {k: r.get(k) for k in ("err", "said_ok", "ms", "reply")}
                row["finished"] = True
                break
            t = time.monotonic()
            c.wheel(spot, 200)
            step.update(wheel_ms=round((time.monotonic() - t) * 1000), scroll_ms=round(c.scrolled.get("ms") or 0), scroll_said=c.scrolled.get("said_ok"),
                        effect=c.scrolled.get("effect"), scroll_error=None if c.scrolled.get("said_ok") else c.scrolled.get("reply"))
            time.sleep(0.15)
        row["seconds"], row["seconds_of_plain_reads"] = since(), round(aside / 1000, 2)
        time.sleep(0.5)
        row["acted"] = app.state()["counts"]
        row["ok"] = row["acted"] == {"done-40": 1}
        return row

    try:
        app.start()
        c = Peekaboo(app, path)
        for i in range(trials):
            row = {"tier": "ax-scroll", "condition": condition, "session": session, "at": time.time(), "i": i, "watched": i % 2 == 1}
            watch = None
            try:
                c.new_round()
                if row["watched"]:
                    app.ready()
                    watch = Watch(axclient, app)
                    watch.start()
                row |= trial(c, row["watched"])
            except Exception as error:
                row["invalid"] = f"{type(error).__name__}: {error}"
            if watch:
                row["watch"] = watch.end()
            f.write(json.dumps(row) + "\n")
            f.flush()
            s = row.get("steps") or []
            med = lambda k: statistics.median([x[k] for x in s if x.get(k) is not None] or [0])
            slow = {k: max((w[k][0] for w in row.get("watch") or [] if k in w), default=None) for k in ("app", "helper", "socket")}
            print(condition, i, "watched" if row["watched"] else "alone", row.get("invalid") or f"ok {row['ok']} {row['seconds']} s, {len(s)} looks, look {med('look_ms')} ms, scroll {med('scroll_ms')} ms, slowest answers {slow}", flush=True)
            list_home(c, app)
            app.command(op="reset")
    finally:
        f.close()
        app.stop()
        raw.close()
