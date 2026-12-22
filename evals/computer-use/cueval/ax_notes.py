# SPDX-License-Identifier: MIT
"""What a tool author meets in a helper pane that the task scores do not say: whose process an element reports, which
notifications arrive for whom, where menus and popovers are, what a frozen helper costs a reader, and what a handle from
a hidden tab still does. One JSON object per condition in ax-notes.jsonl."""

from __future__ import annotations

import json
import os
import signal
import time

from .ax_tier import SAMPLE, App, Raw, wait

NAMES = ["AXFocusedUIElementChanged", "AXValueChanged", "AXSelectedTextChanged", "AXTitleChanged", "AXMenuOpened", "AXMenuItemSelected",
         "AXWindowCreated", "AXLayoutChanged", "AXUIElementDestroyed", "AXSelectedChildrenChanged", "AXRowCountChanged"]
CONTROLS = [("save", "AXButton", "Save"), ("flag", "AXCheckBox", "Flagged"), ("priority", "AXSlider", "Priority"),
            ("kit-press", "AXButton", "Kit Press"), ("kit-check", "AXCheckBox", "Kit Check"), ("kit-field", "AXTextField", "Kit Field"),
            ("done-2", "AXCheckBox", "call the bank 2"), ("more", "AXMenuButton", "More")]


def run(condition: str, app_path: str, out: str, axclient: str, cua_bin: str, session: int) -> None:
    raw = Raw(axclient)
    os.makedirs(out, exist_ok=True)
    app = App(condition, app_path, os.path.join(out, f"run-notes-{condition}-{session}"), raw, cua_bin)
    note: dict = {"tier": "ax-notes", "condition": condition, "session": session, "at": time.time()}

    def one(id, role, label, pid=None):
        for q in ({"id": id}, {"role": role, "label": label}):
            hits = raw.ask("find", pid=pid or app.pid, first=True, **q)["found"]
            if hits:
                return hits[0]
        return None

    def step(name, fn):
        try:
            note[name] = fn()
        except Exception as e:
            note[name] = {"error": f"{type(e).__name__}: {e}"}
        print(condition, name, json.dumps(note[name])[:900], flush=True)

    try:
        app.start()
        helper, main = app.helper, app.pid
        who = lambda pid: "helper" if pid == helper and helper != main else "app" if pid == main else str(pid)

        def processes():
            whole = raw.ask("find", pid=main, count=True)
            kept = raw.ask("find", pid=main, only_pid=main, count=True)
            ours = [one(*c) for c in CONTROLS]
            return {"elements_by_process": {who(int(k)): v for k, v in whole["by_pid"].items()}, "walk_ms": whole["ms"],
                    "kept_by_a_client_that_filters_by_the_apps_pid": sum(kept["by_pid"].values()),
                    "controls_found": sum(e is not None for e in ours),
                    "controls_kept_by_that_client": sum(e is not None and e["pid"] == main for e in ours)}
        step("processes", processes)

        def through_helper():
            windows = raw.ask("windows", pid=helper)["windows"]
            return {"helper_windows": [{k: w.get(k) for k in ("AXRole", "AXSubrole", "AXTitle", "frame")} for w in windows],
                    "controls_through_helper_pid": sum(one(*c, pid=helper) is not None for c in CONTROLS)}
        step("asking_the_helper_process", through_helper)

        def reading():
            e = one(*CONTROLS[0])
            names = ["AXRole", "AXTitle", "AXFrame", "AXEnabled", "AXIdentifier"]
            single = sorted(raw.ask("get", h=e["h"], name="AXFrame")["ms"] for _ in range(200))
            batch = [raw.ask("batch", h=e["h"], names=names) for _ in range(200)]
            return {"get_ms_median": single[100], "get_ms_p95": single[190], "batch_err": batch[0]["err"], "batch_values": batch[0].get("values"),
                    "batch_ms_median": sorted(b["ms"] for b in batch)[100], "window": raw.ask("get", h=e["h"], name="AXWindow"),
                    "top": raw.ask("get", h=e["h"], name="AXTopLevelUIElement"), "chain": raw.ask("chain", h=e["h"])["chain"]}
        step("reading", reading)

        def hits():
            rows = []
            for c in CONTROLS:
                e = one(*c)
                if not e:
                    rows.append([c[0], "not found"])
                    continue
                x, y, w, h = e["frame"]
                r = [c[0]]
                for q in ({"pid": main}, {}):
                    a = raw.ask("hit", x=x + (9 if c[1] == "AXCheckBox" else w / 2), y=y + h / 2, **q)
                    got = a.get("element") or {}
                    r.append([a["err"], got.get("AXRole"), got.get("AXIdentifier") == c[0] or c[2] in (got.get("AXTitle"), got.get("AXDescription")), who(got.get("pid", 0)), round(a["ms"], 1)])
                rows.append(r)
            return rows
        app.ready()
        step("element_at_a_point_through_app_then_systemwide", hits)

        def notifications():
            app.ready()
            fields = one("kit-field", "AXTextField", "Kit Field"), one("detail-title", "AXTextField", "Title")
            asked = {"app": raw.ask("observe", pid=main, names=NAMES)}
            time.sleep(0.3)

            def acts():
                raw.ask("events")
                for c in (CONTROLS[1], CONTROLS[3], CONTROLS[4]):
                    e = one(*c)
                    if e:
                        raw.ask("action", h=e["h"])
                for f in fields:
                    if f:
                        raw.ask("set", h=f["h"], name="AXFocused", value=True)
                        time.sleep(0.2)
                        raw.ask("type", text="z")
                time.sleep(1.0)
                seen: dict = {}
                for e in raw.ask("events")["events"]:
                    k = f"{e['name']} from {who(e['pid'])}"
                    seen[k] = seen.get(k, 0) + 1
                return seen
            result = {"observing_the_app_only": acts(), "added": asked["app"]}
            if helper != main:
                app.ready()
                result["added_helper"] = raw.ask("observe", pid=helper, names=NAMES)
                result["observing_the_app_and_the_helper"] = acts()
            return result
        step("notifications", notifications)

        def focus():
            app.ready()
            e = one("kit-field", "AXTextField", "Kit Field")
            before = app.keyboard() if app.in_pane else None
            r = raw.ask("set", h=e["h"], name="AXFocused", value=True)
            time.sleep(0.4)
            brief = lambda a: {"err": a.get("err"), **{k: (a.get("element") or {}).get(k) for k in ("AXRole", "AXIdentifier", "AXTitle")}, "pid": who((a.get("element") or {}).get("pid", 0))}
            return {"before": before, "set_err": r["err"], "set_ms": r["ms"], "after": app.keyboard() if app.in_pane else None,
                    "field_says_focused": raw.ask("get", h=e["h"], name="AXFocused"), "app_focused_element": brief(raw.ask("focused", pid=main)),
                    "systemwide_focused_element": brief(raw.ask("focused"))}
        step("focus", focus)

        def menu():
            app.ready()
            e = one("more", "AXMenuButton", "More")
            r = raw.ask("action", h=e["h"], name="AXPress")
            time.sleep(0.6)
            under = raw.ask("find", under=e["h"], role="AXMenuItem")["found"]
            in_app = raw.ask("find", pid=main, role="AXMenuItem", label="Archive")["found"]
            in_helper = raw.ask("find", pid=helper, role="AXMenuItem", label="Archive")["found"]
            shape = [{k: m.get(k) for k in ("AXTitle", "frame")} | {"pid": who(m["pid"])} for m in under]
            raw.ask("key", code=53)
            time.sleep(0.3)
            return {"err": r["err"], "ms": r["ms"], "button_frame": e.get("frame"), "items_under_the_button": shape, "through_the_app": len(in_app), "through_the_helper": len(in_helper)}
        step("menu", menu)

        def popover():
            app.ready()
            e = one("info", "AXButton", "Info")
            r = raw.ask("action", h=e["h"], name="AXPress")
            time.sleep(0.8)
            spots = {}
            for name, pid in {"app": main, "helper": helper}.items():
                hit = raw.ask("find", pid=pid, role="AXButton", label="Got it", first=True)["found"]
                spots[name] = hit[0].get("frame") if hit else None
            return {"err": r["err"], "button_frame": e.get("frame"), "confirm_button_frame_through": spots}
        step("popover", popover)

        def many():
            app.ready()
            e = one("kit-plain", "AXButton", "Kit Plain")
            errors: dict = {}
            for _ in range(100):
                k = str(raw.ask("action", h=e["h"])["err"])
                errors[k] = errors.get(k, 0) + 1
            wait(lambda: app.state()["counts"].get("kit-plain", 0) >= 100, 5)
            time.sleep(0.5)
            return {"asked": 100, "acted": app.state()["counts"], "errors": errors}
        step("a_hundred_presses", many)

        def frozen():
            app.ready()
            e = one(*CONTROLS[0])
            os.kill(helper, signal.SIGSTOP)
            rows = []
            try:
                for _ in range(8):
                    t = time.monotonic()
                    a = raw.ask("find", pid=main, count=True)
                    t1 = time.monotonic()
                    r = app.rpc("debug.focus", timeout=20) if app.in_pane else {}
                    rows.append({"walk_ms": round((t1 - t) * 1000), "elements": sum(a["by_pid"].values()),
                                 "cmux_answers_ms": round((time.monotonic() - t1) * 1000) if app.in_pane else None, "cmux_error": r.get("error")})
                    time.sleep(1.0)
                held = raw.ask("action", h=e["h"])
            finally:
                os.kill(helper, signal.SIGCONT)
            back = wait(lambda: one(*CONTROLS[0]), 15)
            time.sleep(1)
            return {"walks": rows, "press_of_a_held_element": held, "back": back is not None, "late_effect": app.state()["counts"]}
        step("frozen_helper", frozen)

        def tabs():
            """Two tabs of one helper: only the front one shows, a press lands in it, and a handle of the hidden one is probed."""
            app.ready()
            binary = os.path.join(app_path, SAMPLE)
            field, plain = one("kit-field", "AXTextField", "Kit Field"), one("kit-plain", "AXButton", "Kit Plain")
            app.action("focusLeft")
            time.sleep(0.5)
            first = app.tab
            second = app.open(binary)
            wait(lambda: app.state(2), 10)
            time.sleep(1.5)
            result = {"same_process": app.layer(first).get("pid") == app.layer(second).get("pid"),
                      "save_buttons_seen": len(raw.ask("find", pid=main, role="AXButton", label="Kit Plain")["found"])}
            for i in range(5):
                e = one("kit-plain", "AXButton", "Kit Plain")
                raw.ask("action", h=e["h"])
            time.sleep(0.6)
            result["five_presses"] = {"tab 1": app.state(1)["counts"], "tab 2": app.state(2)["counts"]}
            # A tool still holding elements of the tab that is now hidden.
            result["held_press"] = raw.ask("action", h=plain["h"]) if plain else None
            time.sleep(0.6)
            result["after_held_press"] = {"tab 1": app.state(1)["counts"], "tab 2": app.state(2)["counts"]}
            app.action("focusRight")
            wait(lambda: app.keyboard()["terminal"], 3)
            before = app.leaked_terminal()
            result["held_focus"] = raw.ask("set", h=field["h"], name="AXFocused", value=True) if field else None
            time.sleep(0.4)
            result["keyboard_after_held_focus"] = app.keyboard()
            raw.ask("type", text="HIDDEN")
            time.sleep(0.8)
            result["typed_after_it_went_to"] = {"terminal": app.leaked_terminal()[len(before):], "tab 1": app.state(1)["values"]["kit"]["field"],
                                                "tab 2": app.state(2)["values"]["kit"]["field"], "counts": [app.state(1)["counts"], app.state(2)["counts"]]}
            return result
        if app.in_pane:
            step("two_tabs_of_one_helper", tabs)
    finally:
        with open(os.path.join(out, "ax-notes.jsonl"), "a") as f:
            f.write(json.dumps(note) + "\n")
        app.stop()
        raw.close()
