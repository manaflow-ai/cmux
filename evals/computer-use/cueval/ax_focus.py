# SPDX-License-Identifier: MIT
"""What a client gets when it asks for the focused element while a helper's field has the keyboard, and after the terminal
takes it back: from the app's own element and system-wide, with the app in front and behind another. Rows go to
ax-focus.jsonl. The answer is the field itself when its identifier, role and frame are the field's."""

from __future__ import annotations

import json
import os
import time

from .ax_tier import App, Invalid, Raw, wait

FIELDS = [("kit-field", "Kit Field"), ("detail-title", "Title")]


def run(condition: str, app_path: str, out: str, axclient: str, cua_bin: str, rounds: int, session: int) -> None:
    raw = Raw(axclient)
    os.makedirs(out, exist_ok=True)
    app = App(condition, app_path, os.path.join(out, f"run-focus-{condition}-{session}"), raw, cua_bin)
    f = open(os.path.join(out, "ax-focus.jsonl"), "a")

    def field(id: str, label: str) -> dict:
        for q in ({"id": id}, {"role": "AXTextField", "label": label}):
            if found := raw.ask("find", pid=app.pid, first=True, **q)["found"]:
                return found[0]
        raise Invalid(f"no {id}")

    def reads(want: dict) -> dict:
        got = {}
        for name, q in (("app", {"pid": app.pid}), ("system", {})):
            a = raw.ask("focused", **q)
            e = a.get("element") or {}
            same = e.get("AXRole") == want.get("AXRole") and e.get("frame") == want.get("frame") and e.get("AXIdentifier") == want.get("AXIdentifier")
            owner = {app.pid: "app", app.helper: "helper", app.recorder.pid: "recorder"}.get(e.get("pid"), e.get("pid"))
            got[name] = {"err": a.get("err"), "role": e.get("AXRole"), "id": e.get("AXIdentifier"), "says_pid_of": owner, "the_field": same}
        return got

    def trial(id: str, label: str, how: str, place: str) -> dict:
        app.ready()
        e, row = field(id, label), {}
        row["at_the_start"] = reads(e)
        if how == "accessibility":
            row["set_err"] = raw.ask("set", h=e["h"], name="AXFocused", value=True)["err"]
        else:
            x, y, w, h = e["frame"]
            raw.ask("click", x=x + w / 2, y=y + h / 2)
        time.sleep(0.5)
        row["keyboard"] = app.keyboard() if app.in_pane else None
        if place == "background":
            app.front(app.recorder.pid)
            time.sleep(0.4)
        row["field_says_focused"] = raw.ask("get", h=e["h"], name="AXFocused").get("value")
        row["focused_field"] = reads(e)
        app.front()
        time.sleep(0.4)
        # Who really has the keyboard: one key, and where it went.
        which = lambda: (lambda v: v["kit"]["field"] if id == "kit-field" else v["title"])(app.state()["values"])
        before, leaked = which(), app.leaked_terminal()
        raw.ask("type", text="q")
        time.sleep(0.5)
        row["key_reached"] = {"field": which() != before, "terminal": app.leaked_terminal() != leaked}
        if app.in_pane:
            e = field(id, label)
            app.action("focusRight")
            if not wait(lambda: app.keyboard()["terminal"], 3):
                raise Invalid(f"the terminal did not take the keyboard: {app.keyboard()}")
            time.sleep(0.4)
            if place == "background":
                app.front(app.recorder.pid)
                time.sleep(0.4)
            row["terminal_focused"] = reads(e)
            app.front()
        return row

    try:
        app.start()
        for i in range(rounds):
            for id, label in FIELDS:
                for how in ("accessibility", "click"):
                    for place in ("front", "background"):
                        row = {"tier": "ax-focus", "condition": condition, "session": session, "at": time.time(), "round": i, "field": id, "how": how, "place": place}
                        try:
                            row |= trial(id, label, how, place)
                        except Exception as error:
                            row["invalid"] = f"{type(error).__name__}: {error}"
                        f.write(json.dumps(row) + "\n")
                        f.flush()
                        print(condition, i, id, how, place, {k: v for k, v in row.items() if k in ("invalid", "focused_field", "terminal_focused", "key_reached")}, flush=True)
    finally:
        f.close()
        app.stop()
        raw.close()
