# SPDX-License-Identifier: MIT
"""The regression grid: every kind of action in every state of the window, to compare two builds cell by cell.

States: front, background (another app has the keyboard), covered, minimized, hidden (another tab in front of the helper's).
A row says what the client was told, what the app did by the time the action ended, what it had done once the window was
back, whether the elements then show the app's own values, and what reached the terminal. Rows go to ax-grid.jsonl. In
`hidden` the client finds its element first and acts on it after the tab is gone, because a hidden helper is not in cmux's
tree on purpose: there nothing has to work, and the question is whether anything goes wrong."""

from __future__ import annotations

import json
import os
import subprocess
import time

from . import ax_tier as T
from .ax_moves import Moves
from .ax_tier import App, CuaClient, Invalid, NotFound, Raw, RawClient, wait

TWINS = ("press button (SwiftUI)", "press checkbox (AppKit)", "click button (SwiftUI)", "click checkbox (AppKit)", "decrement slider (SwiftUI)",
         "decrement slider (AppKit)")
STATES = ["minimized", "covered", "background", "hidden", "front"]
MORE, PICKER = ("more", "AXMenuButton", "More"), ("list-picker", "AXPopUpButton", "List", "Home")
FAR = ("done-40", "AXCheckBox", "plan the picnic 40")


def found(c, target) -> dict:
    """As the scored tasks find it, except that the old copy gives the AppKit slider no name: there it is the slider that is not Priority."""
    try:
        return T.found(c, target)
    except NotFound:
        if target is not T.KIT_SLIDER:
            raise
        if c.name == "ax":
            all_ = [e for e in c.r.ask("find", pid=c.app.pid, role="AXSlider")["found"] if "Priority" not in (e.get("AXTitle"), e.get("AXDescription")) and e.get("AXIdentifier") != "priority"]
        else:
            all_ = [e for e in c.snapshot() if c.role_is(e, "AXSlider") and e.get("label") != "Priority" and e.get("identifier") != "priority"]
        if len(all_) != 1:
            raise
        c.by = "the other slider"
        return all_[0]


def nudge(target, name):
    def run(c, a):
        e = found(c, target)
        if c.name == "ax":
            return c.press(e, name)
        return c._act("action", *c._on(e), "--action", name)  # Peekaboo; cua-driver has no such action
    return run


def moved(name, up):
    start = 3 if name == "priority" else 2
    return lambda a, v: (v["kit"]["slider"] if name == "kit-slider" else v[name]) > start if up else (v["kit"]["slider"] if name == "kit-slider" else v[name]) < start


def text_field(target):
    """A press on a text field: should not claim to work and leave the keyboard where it was."""
    return lambda c, a: c.press(T.found(c, target))


def actions() -> list[tuple]:
    """(name, run, expect, final, held run for `hidden` or None)"""
    P = [("button (SwiftUI)", T.SAVE, "save"), ("button (AppKit)", T.KIT_PLAIN, "kit-plain"), ("toggle (SwiftUI)", T.FLAG, "flag"),
         ("checkbox (AppKit)", T.KIT_CHECK, "kit-check"), ("toggle in a list", T.DONE2, "done-2")]
    out = [(f"press {n}", T.press(t), {k: 1}, None, (t, lambda c, a, e: c.press(e))) for n, t, k in P]
    out += [(f"click {n}", T.click(t), {k: 1}, None, None) for n, t, k in P]
    for n, t, k in (("SwiftUI", T.TITLE, "title"), ("AppKit", T.KIT_FIELD, "kit-field")):
        out.append((f"set text ({n})", T.write(t), {k: 1}, T.wrote(k), (t, lambda c, a, e: c.set(e, "held text"))))
        out.append((f"focus and type ({n})", T.type_in(t, " typed"), {k: 1}, lambda a, v, k=k: (v["kit"]["field"] if k == "kit-field" else v[k]).endswith(" typed"), None))
        out.append((f"press a text field ({n})", text_field(t), {}, None, None))
    for n, t, k in (("SwiftUI", T.PRIORITY, "priority"), ("AppKit", T.KIT_SLIDER, "kit-slider")):
        out.append((f"set slider ({n})", lambda c, a, t=t: c.set(found(c, t), 7), {k: 1}, T.is_value(k, 7), (t, lambda c, a, e: c.set(e, 7))))
        for word, name in (("increment", "AXIncrement"), ("decrement", "AXDecrement")):
            out.append((f"{word} slider ({n})", nudge(t, name), {k: 1}, moved(k, word == "increment"),
                        (t, lambda c, a, e, name=name: c.press(e, name) if c.name == "ax" else c._act("action", *c._on(e), "--action", name))))
    for n, t, item, k, final in (("menu button", MORE, "Archive", "archive", None), ("pop-up (AppKit)", T.KIT_POP, "Beta", "kit-pop", T.is_value("kit-pop", "Beta")),
                                 ("picker (SwiftUI)", PICKER, "Work", "list", T.is_value("list", "Work"))):
        out.append((f"menu: {n}", T.choose(t, item), {k: 1}, final, (t, lambda c, a, e: c.press(e))))
    out.append(("popover button", T.popover, {"info": 1, "info-confirm": 1}, None, None))
    out.append(("scroll to a row and press", T.scroll_and_press, {"done-40": 1}, None, None))
    out.append(("press a row out of view", T.press(FAR), {"done-40": 1}, None, None))
    return out


def skip(client: str, state: str, name: str) -> str | None:
    """Why a client does not run a cell."""
    pointer = name.startswith(("click", "scroll")) and client == "ax" or name.startswith("click") and client == "peekaboo"
    if client == "cua-driver" and name.startswith(("increment", "decrement")):
        return "cua-driver has no increment or decrement"
    if pointer and state == "minimized":
        return "the window has no place on the screen for the pointer"
    if pointer and client == "ax" and state == "covered":
        return "the pointer would act on the window in front"
    if client == "ax" and state == "background" and name.startswith("focus and type"):
        return "real keys go to the front app"
    if client != "ax" and name in TWINS:
        return "the tool acts on it the same way as on its twin, which it does run"
    if client != "ax" and name.startswith(("press a text field", "press a row out of view")) and state != "front":
        return "the plain client answers it; Peekaboo's and cua-driver's own presses are in the typing cells"
    return None


def menus_up(app: App) -> int | None:
    tool = os.path.join(os.path.dirname(os.path.abspath(app.raw.binary)), "menuinfo")
    try:
        d = json.loads(subprocess.run([tool, str(app.pid), str(app.helper)], capture_output=True, text=True, timeout=60).stdout)
        return len(d[str(app.helper)]["menu_windows"])
    except (OSError, ValueError, KeyError, subprocess.TimeoutExpired):
        return None


def shown(app: App) -> dict:
    """Controls whose element shows something else than the app has."""
    v, raw, bad = app.state()["values"], RawClient(app), {}
    for (target, want) in ((T.FLAG, v["flag"]), (T.KIT_CHECK, v["kit"]["check"]), (T.PRIORITY, v["priority"]), (T.KIT_SLIDER, v["kit"]["slider"]),
                           (T.TITLE, v["title"]), (T.KIT_FIELD, v["kit"]["field"]), (T.KIT_POP[:2] + (None, v["kit"]["pop"]), v["kit"]["pop"])):
        try:
            e = found(raw, target)
        except NotFound:
            e = None
        got = (e or {}).get("AXValue")
        same = str(got) == str(want) if isinstance(want, str) else got is not None and abs(float(got) - float(want)) < 0.01
        if not same:
            bad[target[0]] = [got if e else "no element", want]
    return bad


def trial(action: tuple, state: str, client, app: App, moves: Moves, i: int) -> dict:
    name, run, expect, final, held = action
    row = {"tier": "ax-grid", "condition": app.condition, "client": client.name, "state": state, "action": name, "i": i, "at": time.time()}
    client.by, client.locate_ms, client.last, client.scrolled = None, None, {}, {}
    began = away = False
    try:
        app.ready("background" if state == "background" else "front")
        terminal, recorded = app.leaked_terminal(), len(app.recorded())
        if name.startswith("scroll") and state != "minimized":
            T.before_scroll(client, app)
        e = found(client, held[0]) if state == "hidden" else None
        away = True
        {"covered": lambda: T.cover(client, app), "minimized": lambda: T.minimize(client, app), "hidden": lambda: (moves.tab(helpers=False), time.sleep(1))}.get(state, lambda: None)()
        if name.startswith("scroll") and state == "minimized":
            T.before_scroll(client, app)
        tabs = app.tabs()
        began, t = True, time.monotonic()
        try:
            reply = held[1](client, app, e) if state == "hidden" else run(client, app)
        except NotFound as error:
            reply = {"err": None, "said_ok": False, "not_found": str(error)}
        row["total_ms"] = round((time.monotonic() - t) * 1000, 1)
        if expect and state != "hidden":
            wait(lambda: all(app.state().get("counts", {}).get(k, 0) >= n for k, n in expect.items()) and (final is None or final(app, app.state()["values"])), 0.6 if reply.get("not_found") else 2.0)
        time.sleep(0.7)
        leaks = app.leaked_terminal()[len(terminal):] + "".join(x["value"] for x in app.recorded()[recorded:] if x["kind"] == "key")
        s = app.state()
        row.update(reply=reply, told=reply.get("said_ok"), err=reply.get("err"), counts=s["counts"], leaked=leaks, keyboard=app.keyboard(), tab_changed=app.tabs() != tabs)
        if name.startswith("menu") or name.startswith("popover"):
            row["menu_open_at_end"] = menus_up(app)
        good = all(s["counts"].get(k, 0) >= n for k, n in expect.items()) and (final is None or final(app, s["values"]))
        row["wrong"] = {k: n for k, n in s["counts"].items() if k not in expect} | ({"cmux tab": 1} if row["tab_changed"] else {})
        row["double"] = {k: n for k, n in s["counts"].items() if k in expect and k not in T.VALUES and n > expect[k]}
        row["did"] = bool(good) if expect else not s["counts"]
        row["ok"] = row["did"] and not row["wrong"] and not row["double"] and not leaks
    except Invalid as error:
        row.update(ok=False, invalid=str(error))
    except Exception as error:
        row.update(ok=False, error=f"{type(error).__name__}: {error}", **({} if began else {"invalid": f"{type(error).__name__}: {error}"}))
    finally:
        try:
            if away:
                {"covered": lambda: T.uncover(client, app), "minimized": lambda: T.restore(client, app), "hidden": lambda: (moves.tab(helpers=True), time.sleep(1))}.get(state, lambda: None)()
            if "counts" in row:
                time.sleep(0.3)
                if name.startswith(("menu", "popover")):
                    row["menu_open_after"] = menus_up(app)
                row["late"] = {k: n for k, n in app.state()["counts"].items() if n != row["counts"].get(k, 0)}
                if name.startswith(("menu", "popover")):
                    app.front()
                    for _ in range(2):
                        T.close_menus(client, app)
                    time.sleep(0.4)
                row["shows_wrong"] = shown(app)
            if name.startswith("scroll"):
                T.list_home(client, app)
        except Exception as error:
            row["cleanup"] = f"{type(error).__name__}: {error}"
    return row


def run(condition: str, app_path: str, out: str, axclient: str, cua: str, spec: str, rounds: int, session: int, only: str | None, clients: str | None, tools: list[str]) -> None:
    """`spec`: states with commas."""
    import re
    from .ax_clients import extra
    raw = Raw(axclient)
    os.makedirs(out, exist_ok=True)
    app = App(condition, app_path, os.path.join(out, f"run-grid-{condition}-{session}"), raw, cua)
    try:
        app.start()
        moves = Moves(app, False)
        chosen = [RawClient(app), CuaClient(app, os.path.join(app.run, "cua.stderr")), *(extra(t, app, app.run) for t in tools)]
        chosen = [c for c in chosen if not clients or c.name in clients.split(",")]
        with open(os.path.join(out, "ax-grid.jsonl"), "a") as f:
            for state in spec.split(","):
                for i in range(rounds):
                    for c in chosen:
                        getattr(c, "new_round", lambda: None)()
                    for action in actions():
                        if only and not re.search(only, action[0]) or state == "hidden" and not action[4]:
                            continue
                        for c in chosen:
                            if skip(c.name, state, action[0]):
                                continue
                            row = trial(action, state, c, app, moves, i)
                            row["build"] = os.path.basename(app_path)
                            f.write(json.dumps(row) + "\n")
                            f.flush()
                            mark = "INVALID" if row.get("invalid") else "ok  " if row["ok"] else "----"
                            print(mark, row["build"], state, c.name, action[0], row.get("total_ms"), {k: row[k] for k in ("invalid", "error", "told", "err", "counts", "leaked", "wrong", "double", "late", "shows_wrong", "menu_open_after", "cleanup") if row.get(k) not in (None, {}, "", 0)}, flush=True)
                            if app.proc.poll() is not None:
                                raise SystemExit(f"{condition}: the app ended with {app.proc.returncode}")
        for c in chosen[1:]:
            c.close()
    finally:
        app.stop()
        raw.close()
