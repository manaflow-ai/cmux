# SPDX-License-Identifier: MIT
"""Screenshot, OCR (Apple Vision) and accessibility together, as a vision-first tool works: each recognized text box is
matched to the element that shows that text under it, and the match is clicked. Rows go to ax-ocr.jsonl."""

from __future__ import annotations

import json
import os
import random
import re
import subprocess
import time

from .ax_tier import App, CuaClient, Invalid, Raw, scroll_at

EXACT = {"add", "save", "flagged", "info", "more", "home", "alpha", "edit", "list", "60shown", "reminder1", "priority3",
         "kitpress", "kitplain", "kitcheck"}
TEXT_ROLES = {"AXButton", "AXMenuButton", "AXPopUpButton"}  # their text is centered in the frame
CLICKS = {"save": "save", "kitplain": "kit-plain", "flagged": "flag", "kitcheck": "kit-check"}


def key(text) -> str:
    return re.sub(r"[^a-z0-9]", "", str(text or "").lower())


def known(k: str, titles: set[str]) -> bool:
    return k in EXACT or k in titles or re.fullmatch(r"(open|item)\d+", k) is not None


def look(app: App, cua: CuaClient, path: str) -> dict:
    """One look: the picture, then the elements, then the words."""
    t0 = time.monotonic()
    data, error, text, _ = cua.call("get_window_state", pid=app.pid, window_id=cua.window_id or cua.window(), include_screenshot=True,
                                    screenshot_out_file=path, include_accessibility_tree=False)
    if error or not os.path.exists(path):
        raise RuntimeError(f"no screenshot: {text[:200]}")
    t1 = time.monotonic()
    nodes = app.raw.ask("tree", pid=app.pid)["nodes"]
    t2 = time.monotonic()
    words = app.raw.ask("ocr", path=path)
    t3 = time.monotonic()
    b = app.find_window()["frame"]
    return {"nodes": nodes, "words": words, "window": b, "scale": words["width"] / b[2],
            "shot_ms": (t1 - t0) * 1000, "tree_ms": (t2 - t1) * 1000, "ocr_ms": (t3 - t2) * 1000}


def match(seen: dict, titles: set[str]) -> list[dict]:
    wx, wy, *_ = seen["window"]
    elements = []
    for n in seen["nodes"]:
        if n.get("frame") and n["frame"][2] > 0:
            for name in {key(n.get(a)) for a in ("AXTitle", "AXDescription", "AXValue")} - {""}:
                elements.append((name, n))
    out = []
    for w in seen["words"]["boxes"]:
        k = key(w["text"])
        if not known(k, titles):
            continue
        x, y, width, height = (v / seen["scale"] for v in w["box"])
        cx, cy = wx + x + width / 2, wy + y + height / 2
        best = far = None
        for name, n in elements:
            if name != k:
                continue
            f = n["frame"]
            off = abs(f[1] + f[3] / 2 - cy)
            if abs(f[0] - cx) < f[2] + 60 and (far is None or off < far["dy"]):
                far = {"dy": round(off, 2), "h": n["h"], "frame": f}  # the same text, wherever it has moved to
            if f[0] - 4 <= cx <= f[0] + f[2] + 4 and f[1] - 4 <= cy <= f[1] + f[3] + 4:
                dy = abs(f[1] + f[3] / 2 - cy)
                dx = abs(f[0] + f[2] / 2 - cx) if n.get("AXRole") in TEXT_ROLES else 0.0
                error = (dx * dx + dy * dy) ** 0.5
                if best is None or error < best["error"]:
                    best = {"error": round(error, 2), "dy": round(dy, 2), "h": n["h"], "role": n.get("AXRole"), "frame": f, "pid": n["pid"]}
        out.append({"text": k, "at": [round(cx, 1), round(cy, 1)], "match": best, "same_text": far})
    return out


def click_and_judge(app: App, want: str, x: float, y: float) -> tuple[bool, dict]:
    before = dict(app.state().get("counts") or {})
    app.raw.ask("click", x=x, y=y)
    time.sleep(0.9)
    after = app.state().get("counts") or {}
    changed = {k: v - before.get(k, 0) for k, v in after.items() if v != before.get(k, 0)}
    return changed == {want: 1}, changed


class Typesafe:
    """typesafe-computer-use's perception, in its own Python (ax/typesafe_look.py)."""

    def __init__(self, python: str):
        here = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "ax", "typesafe_look.py")
        self.p = subprocess.Popen([python, here], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)

    def ask(self, **q) -> dict:
        self.p.stdin.write(json.dumps(q) + "\n")
        self.p.stdin.flush()
        return json.loads(self.p.stdout.readline())

    def close(self):
        self.p.stdin.close()
        self.p.wait(10)


def tool_look(tool: Typesafe, app: App, cua: CuaClient, speed: int, path: str, titles: set[str], rng: random.Random) -> dict:
    """The same look through the public tool: how many of its items it tied to an element, how far off they are, and
    whether acting on one, its own way, does the right thing once."""
    data, error, text, _ = cua.call("get_window_state", pid=app.pid, window_id=cua.window_id or cua.window(), include_screenshot=True,
                                    screenshot_out_file=path, include_accessibility_tree=False)
    if error or not os.path.exists(path):
        raise RuntimeError(f"no screenshot: {text[:200]}")
    seen = tool.ask(op="look", shot=os.path.abspath(path), window=app.find_window()["frame"], pid=app.pid, app="app")
    if seen.get("error"):
        raise RuntimeError(seen["error"])
    frames = [(key(n.get(a)), n["frame"]) for n in app.raw.ask("tree", pid=app.pid)["nodes"] if n.get("frame") and n["frame"][2] > 0
              for a in ("AXTitle", "AXDescription", "AXValue") if n.get(a)]
    found = [i for i in seen["items"] if known(key(i["text"]), titles)]
    off = []
    for i in found:
        near = [abs(f[1] + f[3] / 2 - i["at"][1]) for k, f in frames if k == key(i["text"]) and abs(f[0] - i["at"][0]) < f[2] + 60]
        if near:
            off.append([key(i["text"]), round(min(near), 2)])
    row = {"items": len(seen["items"]), "boxes": len(found), "matched": sum(i["source"] != "ocr" for i in found),
           "both": sum(i["source"] == "ax+ocr" for i in found), "off": off, "look_ms": seen["ms"], "timing": seen["timing"], "clicks": []}
    rows = sorted((i for i in found if re.fullmatch(r"open\d+", key(i["text"]))), key=lambda i: i["at"][1])
    inside = [i for i in rows if app.feed_top + 20 < i["at"][1] < app.feed_top + 180] if speed else rows[1:-1]
    if speed:
        picks = inside[len(inside) // 2:][:1]
    else:
        picks = [i for i in found if key(i["text"]) in CLICKS] + inside
        picks = rng.sample(picks, min(2, len(picks)))
    for i in picks:
        k = key(i["text"])
        want = CLICKS.get(k) or f"feed-open-{k[4:]}"
        before = dict(app.state().get("counts") or {})
        did = tool.ask(op="act", i=i["i"])
        time.sleep(0.9)
        after = app.state().get("counts") or {}
        changed = {c: v - before.get(c, 0) for c, v in after.items() if v != before.get(c, 0)}
        row["clicks"].append({"how": did.get("by") or did.get("error"), "source": i["source"], "want": want, "ok": changed == {want: 1}, "changed": changed})
    return row


def run(condition: str, app_path: str, out: str, axclient: str, cua_bin: str, looks: int, session: int, typesafe: str | None = None) -> None:
    raw = Raw(axclient)
    os.makedirs(out, exist_ok=True)
    app = App(condition, app_path, os.path.join(out, f"run-ocr-{condition}-{session}"), raw, cua_bin)
    rng = random.Random(session)
    try:
        app.start()
        cua = CuaClient(app, os.path.join(app.run, "cua.stderr"))
        tool = Typesafe(typesafe) if typesafe else None
        titles = {key(f"{WORDS[i % len(WORDS)]} {i + 1}") for i in range(60)}
        with open(os.path.join(out, "ax-ocr.jsonl"), "a") as f:
            for speed in (0, 120, 600):
                for i in range(looks):
                    row = {"tier": "ax-ocr", "condition": condition, "session": session, "speed": speed, "look": i, "at": time.time()}
                    try:
                        app.ready()
                        if speed:
                            scroll_at(speed)(None, app)
                        path = os.path.join(app.run, f"look-{speed}-{i}.png")
                        seen = look(app, cua, path)
                        found = match(seen, titles)
                        row.update({k: round(seen[k], 1) for k in ("shot_ms", "tree_ms", "ocr_ms")}, scale=seen["scale"],
                                   boxes=len(found), matched=sum(b["match"] is not None for b in found),
                                   moving_boxes=sum(b["text"].startswith(("open", "item")) for b in found),
                                   moving_matched=sum(b["match"] is not None and b["text"].startswith(("open", "item")) for b in found),
                                   errors=[[b["text"], b["match"]["error"], b["match"]["dy"]] for b in found if b["match"]],
                                   same_text=sum(b["same_text"] is not None for b in found),
                                   moving_off=[b["same_text"]["dy"] for b in found if b["same_text"] and b["text"].startswith(("open", "item"))],
                                   unmatched=[b["text"] for b in found if not b["match"]], clicks=[])
                        rows = sorted((b for b in found if re.fullmatch(r"open\d+", b["text"]) and b["same_text"]), key=lambda b: b["at"][1])
                        if speed == 0:
                            picks = [b for b in found if b["text"] in CLICKS and b["match"]] + rows[1:-1]
                            for b in rng.sample(picks, min(3, len(picks))):
                                want = CLICKS.get(b["text"]) or f"feed-open-{b['text'][4:]}"
                                ok, changed = click_and_judge(app, want, *b["at"])
                                row["clicks"].append({"how": "text box", "want": want, "ok": ok, "changed": changed})
                        elif rows:
                            b = rows[len(rows) // 2]
                            want = f"feed-open-{b['text'][4:]}"
                            fr = b["same_text"]["frame"]
                            ok, changed = click_and_judge(app, want, fr[0] + fr[2] / 2, fr[1] + fr[3] / 2)
                            row["clicks"].append({"how": "frame from the look", "want": want, "ok": ok, "changed": changed})
                            fresh = raw.ask("find", pid=app.pid, role="AXButton", first=False)["found"]
                            fresh = [e for e in fresh if str(e.get("AXTitle") or e.get("AXDescription")).startswith("Open ") and e.get("frame")]
                            inside = [e for e in fresh if app.feed_top + 40 < e["frame"][1] < app.feed_top + 100]
                            if inside:
                                e = inside[0]
                                again = raw.ask("describe", h=e["h"]).get("frame")
                                want = "feed-open-" + (e.get("AXTitle") or e["AXDescription"]).split()[-1]
                                if again:
                                    ok, changed = click_and_judge(app, want, again[0] + again[2] / 2, again[1] + again[3] / 2)
                                    row["clicks"].append({"how": "frame read just before", "want": want, "ok": ok, "changed": changed})
                        if i:
                            os.unlink(path)
                    except Invalid as e:
                        row["invalid"] = str(e)
                    except Exception as e:
                        row["error"] = f"{type(e).__name__}: {e}"
                    raw.ask("forget")
                    app.window = app.find_window()
                    f.write(json.dumps(row) + "\n")
                    f.flush()
                    print(condition, speed, i, row.get("matched"), "/", row.get("boxes"), "moving", row.get("moving_matched"), "/", row.get("moving_boxes"), "off", row.get("moving_off", [])[:3],
                          [(c["how"], c["ok"], c["changed"]) for c in row.get("clicks", [])], row.get("invalid") or row.get("error") or "",
                          row.get("unmatched"), flush=True)
                    if not tool:
                        continue
                    row = {k: row[k] for k in ("condition", "session", "speed", "look")} | {"tier": "ax-ocr-typesafe", "at": time.time()}
                    try:
                        app.ready()
                        if speed:
                            scroll_at(speed)(None, app)
                        path = os.path.join(app.run, f"typesafe-{speed}-{i}.png")
                        row.update(tool_look(tool, app, cua, speed, path, titles, rng))
                        if i:
                            os.unlink(path)
                    except Invalid as e:
                        row["invalid"] = str(e)
                    except Exception as e:
                        row["error"] = f"{type(e).__name__}: {e}"
                    raw.ask("forget")
                    app.window = app.find_window()
                    f.write(json.dumps(row) + "\n")
                    f.flush()
                    print(condition, "typesafe", speed, i, row.get("matched"), "/", row.get("boxes"), row.get("off", [])[:3], row.get("look_ms"),
                          row.get("clicks"), row.get("invalid") or row.get("error") or "", flush=True)
        cua.close()
        if tool:
            tool.close()
    finally:
        app.stop()
        raw.close()


WORDS = ["water plants", "call the bank", "buy stamps", "book dentist", "renew passport", "fix the lamp", "return library books",
         "clean the oven", "order printer ink", "pay the rent", "wash the car", "back up photos", "sharpen knives", "sell the bike",
         "visit grandma", "learn a chord", "paint the fence", "test smoke alarm", "write to Sam", "plan the picnic"]
