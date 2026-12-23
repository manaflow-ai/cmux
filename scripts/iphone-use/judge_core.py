"""iPhone Use judge: the fixed task list, tree metrics, scoring, aggregation and the tables.

Pure Python with no device access, so `tests/test_iphone_use_judge.py` runs it anywhere. The device side
(drivers, the run loop, the command line) is `scripts/iphone-use/judge`. Design: plans/cmux-next/iphone-use.md
layer 6 ("Judging").
"""

from __future__ import annotations

import html
import math
from typing import Any, Dict, Iterable, List, Optional, Sequence

# One fixed, safe task list. Every driver runs the same steps; a driver that cannot do a step a direct way does
# it the way an agent would with that driver (a keyboard shortcut, Spotlight), and says so in the step's notes.
#   do: home | launch | scroll | tap | back | new_note | type | clear | open_url
#   expect: any of these texts must be on screen after the step (tree labels/values, else text read off the
#           screenshot); expect_absent: none of these may be.
NOTE_TEXT = "cmux judge 4821"
SAFE_URL = "https://example.com"

# Text only Spotlight shows. iOS 27 brings Spotlight back, with its last query, when Home is pressed after an app was
# opened from it, so a Home step must also prove Spotlight is gone, and an open step that Spotlight is.
SPOTLIGHT_WORDS = ["Top Hit", "Siri Suggestions", "Search the Web", "Search in App"]

TASKS: List[Dict[str, Any]] = [
    {"task": "settings", "steps": [
        {"id": "settings.home", "do": "home", "check": "home_screen", "expect_absent": SPOTLIGHT_WORDS},
        {"id": "settings.open", "do": "launch", "bundle": "com.apple.Preferences", "app": "Settings",
         "expect": ["General"], "expect_absent": SPOTLIGHT_WORDS},
        {"id": "settings.scroll", "do": "scroll", "expect": ["General"]},
        {"id": "settings.general", "do": "tap", "target": "General", "expect": ["About"]},
        {"id": "settings.about", "do": "tap", "target": "About",
         "expect": ["Model Name", "iOS Version", "Software Version", "Serial Number"]},
        {"id": "settings.back", "do": "back", "expect": ["About"],
         "expect_absent": ["Model Name", "Serial Number"]},
        {"id": "settings.leave", "do": "home", "check": "home_screen", "expect_absent": SPOTLIGHT_WORDS},
    ]},
    {"task": "notes", "steps": [
        # Notes reopens where it was left (a folder list, a note, a draft's editor): its name, Folders or an editor
        # proves it is in front.
        {"id": "notes.open", "do": "launch", "bundle": "com.apple.mobilenotes", "app": "Notes",
         "expect": ["Notes", "Folders"], "or_check": "note_editor", "expect_absent": SPOTLIGHT_WORDS},
        # A new note is an empty editor with the keyboard up, not the list it was opened from.
        {"id": "notes.new", "do": "new_note", "check": "note_editor", "expect_absent": SPOTLIGHT_WORDS},
        {"id": "notes.type", "do": "type", "text": NOTE_TEXT, "expect": [NOTE_TEXT]},
        {"id": "notes.delete", "do": "clear", "text": NOTE_TEXT, "expect_absent": [NOTE_TEXT]},
        {"id": "notes.leave", "do": "home", "check": "home_screen", "expect_absent": SPOTLIGHT_WORDS},
    ]},
    {"task": "safari", "steps": [
        {"id": "safari.open_url", "do": "open_url", "url": SAFE_URL, "app": "Safari",
         "expect": ["Example Domain", "for use in documentation"]},
        {"id": "safari.leave", "do": "home", "check": "home_screen", "expect_absent": SPOTLIGHT_WORDS},
    ]},
]


def spotlight_visible(texts: Iterable[str]) -> bool:
    """Spotlight is on screen (its section titles; an app's own search shows none of them)."""
    words = " ".join(texts).lower()
    return any(w.lower() in words for w in SPOTLIGHT_WORDS)


def _search_word(text: str) -> bool:
    # OCR reads the magnifier glyph as a letter or symbol: "Search", "Q Search", "@ Search".
    words = _text(text).split()
    return bool(words) and words[-1].lower() == "search" and len(words) <= 2


def home_search_pill(items: Sequence[Dict[str, Any]], width: float, height: float) -> Optional[Dict[str, Any]]:
    """The Home screen's Search pill (centred, above the dock), read off a screenshot. An app's search field is a
    wide bar at the top or the bottom left, so it does not count."""
    if width <= 0 or height <= 0:
        return None
    for i in items:
        frame = i.get("frame") or []
        if len(frame) != 4 or not _search_word(i.get("text", "")):
            continue
        cx, cy = center(frame)
        if abs(cx - width / 2) < width * 0.12 and height * 0.6 < cy < height * 0.88:
            return i
    return None


def home_screen_in_ocr(items: Sequence[Dict[str, Any]], width: float, height: float) -> bool:
    """The Home screen: its Search pill, and no Spotlight and no keyboard."""
    texts = [_text(i.get("text")) for i in items]
    if spotlight_visible(texts) or keyboard_in_ocr(items):
        return False
    return home_search_pill(items, width, height) is not None


def keyboard_in_ocr(items: Sequence[Dict[str, Any]]) -> bool:
    """The onscreen keyboard: most of a letter row read as single letters."""
    letters = {_text(i.get("text")).lower() for i in items if len(_text(i.get("text"))) == 1}
    return len(letters & set("qwertyuiopasdfghjklzxcvbnm")) >= 12


def search_field_in_ocr(items: Sequence[Dict[str, Any]], height: float) -> Optional[Dict[str, Any]]:
    """The search field above the keyboard (its query, read at the field's left edge), when one is up."""
    for i in items:
        frame = i.get("frame") or []
        if len(frame) == 4 and frame[0] < 70 and height * 0.5 < center(frame)[1] < height * 0.7:
            return i
    return None


def note_editor_in_ocr(items: Sequence[Dict[str, Any]]) -> bool:
    """A Notes editor ready for text: the keyboard and the formatting bar's Aa, and not the folder or note list."""
    texts = [_text(i.get("text")) for i in items]
    if spotlight_visible(texts) or any(t == "Folders" or t.endswith(" Note") or t.endswith(" Notes") for t in texts):
        return False
    return keyboard_in_ocr(items) and any(t == "Aa" for t in texts)


def note_editor_in_tree(root: Optional[Dict[str, Any]]) -> bool:
    """A Notes editor in the tree: the text view labelled Note."""
    return any(n.get("type") == "TextView" and _text(n.get("label")) == "Note" for n in flatten(root))


# Words that mean a passcode or password prompt is on screen: a keyboard driver must never type into one.
# Phrases, not single words: Settings' own list shows "Face ID & Passcode" and "Passwords".
SECURE_PROMPT_WORDS = ("enter iphone passcode", "enter passcode", "passcode for", "wrong passcode", "enter password",
                       "password for", "enter your apple account password")


def secure_prompt_visible(texts: Iterable[str]) -> bool:
    words = " ".join(texts).lower()
    return any(w in words for w in SECURE_PROMPT_WORDS)


# Steps that bring the task's app forward. When one fails, the rest of that task is skipped, so no driver types or
# taps into whatever app happened to be in front.
OPENING_STEPS = ("launch", "open_url")
# Steps whose failure skips the rest of their task: opening the app, and typing (the draft is cleared by deleting
# exactly the typed characters, which is only safe once they were seen on screen).
GATING_STEPS = OPENING_STEPS + ("new_note", "type")


# Status of a driver on a phone.
RAN = "ran"
NEEDS_SETUP = "needs-setup"
NOT_RUNNABLE = "not-runnable"

# Score weights (sum 100). Success dominates: a fast driver that misses steps is worse than a slow one that
# finishes. Speed is the median step time (action plus settle until the screen proves it) against 5 s. Seeing is
# the tree: labelled elements are what an agent targets without vision. Setup counts the human steps a phone
# needs before the driver works.
WEIGHTS = {"success": 50.0, "speed": 20.0, "seeing": 15.0, "setup": 15.0}
SPEED_CEILING_MS = 5000.0


def all_steps(tasks: Sequence[Dict[str, Any]] = TASKS) -> List[Dict[str, Any]]:
    """Every step of the task list in order, each with its task name."""
    out = []
    for task in tasks:
        for step in task["steps"]:
            out.append(dict(step, task=task["task"]))
    return out


def flatten(node: Optional[Dict[str, Any]]) -> List[Dict[str, Any]]:
    """A tree node and every node below it, depth first."""
    if not node:
        return []
    out = [node]
    for child in node.get("children") or []:
        out.extend(flatten(child))
    return out


def _text(value: Any) -> str:
    return str(value or "").strip()


def tree_quality(root: Optional[Dict[str, Any]]) -> Dict[str, Any]:
    """Element count and the fraction of elements an agent can name (a label, value or identifier)."""
    nodes = flatten(root)
    if not nodes:
        return {"nodes": 0, "labelled": 0, "labelled_fraction": 0.0}
    labelled = sum(1 for n in nodes if _text(n.get("label")) or _text(n.get("value")) or _text(n.get("identifier")))
    return {"nodes": len(nodes), "labelled": labelled, "labelled_fraction": round(labelled / len(nodes), 3)}


def find_in_tree(root: Optional[Dict[str, Any]], text: str, contains: bool = False) -> Optional[Dict[str, Any]]:
    """The best element whose label (or value) is `text`: exact label first, then a cell or button holding it,
    then (with `contains`) any label or value containing it. Elements with no size are skipped."""
    want = text.strip().lower()
    nodes = [n for n in flatten(root) if _visible(n)]
    exact = [n for n in nodes if _text(n.get("label")).lower() == want]
    if exact:
        # The tappable one: a button or cell before static text, the smallest first (the row, not the table).
        rank = {"Button": 0, "Cell": 0, "StaticText": 1}
        exact.sort(key=lambda n: (rank.get(n.get("type", ""), 2), _area(n)))
        return exact[0]
    if contains:
        for n in nodes:
            if want in _text(n.get("label")).lower() or want in _text(n.get("value")).lower():
                return n
    return None


def _visible(node: Dict[str, Any]) -> bool:
    frame = node.get("frame") or [0, 0, 0, 0]
    return len(frame) == 4 and frame[2] > 0 and frame[3] > 0


def _area(node: Dict[str, Any]) -> float:
    f = node.get("frame") or [0, 0, 0, 0]
    return float(f[2]) * float(f[3])


# Letters Vision OCR reads as their Cyrillic or Greek look-alikes in Latin text ("cmux" came back as "сmux").
_LOOKALIKES = str.maketrans("асеорхуіјѕкмнтвАСЕОРХУІЈЅКМНТВοαιкνρτ", "aceopxyijskmhtbACEOPXYIJSKMHTBoaiknpt")


def _fold(text: str) -> str:
    return _text(text).translate(_LOOKALIKES).lower()


def find_in_ocr(items: Sequence[Dict[str, Any]], text: str, contains: bool = True) -> Optional[Dict[str, Any]]:
    """The OCR item reading `text`: exact (case-insensitive, look-alike letters folded) first, else one containing
    it."""
    want = _fold(text)
    exact = [i for i in items if _fold(i.get("text")) == want]
    if exact:
        return exact[0]
    if contains:
        for i in items:
            if want in _fold(i.get("text")):
                return i
    return None


def center(frame: Sequence[float]) -> List[float]:
    x, y, w, h = (float(v) for v in frame)
    return [x + w / 2, y + h / 2]


def percentile(values: Iterable[float], p: float) -> Optional[float]:
    """Nearest-rank percentile (p in 0..100) of the non-None values, None when there are none."""
    xs = sorted(float(v) for v in values if v is not None)
    if not xs:
        return None
    rank = max(1, int(math.ceil(p / 100.0 * len(xs))))
    return round(xs[min(rank, len(xs)) - 1], 1)


def median(values: Iterable[float], digits: int = 1) -> Optional[float]:
    xs = sorted(float(v) for v in values if v is not None)
    if not xs:
        return None
    mid = len(xs) // 2
    value = xs[mid] if len(xs) % 2 else (xs[mid - 1] + xs[mid]) / 2
    return round(value, digits)


def summarize(run: Dict[str, Any]) -> Dict[str, Any]:
    """One driver on one phone: counts, medians and p90s over its steps, plus its score."""
    skipped = [s for s in run.get("steps") or [] if s.get("skipped")]
    steps = [s for s in run.get("steps") or [] if not s.get("skipped")]
    passed = sum(1 for s in steps if s.get("ok"))
    total = len(steps)
    step_ms = [_sum(s.get("action_ms"), s.get("settle_ms")) for s in steps if s.get("ok")]
    trees = [s for s in steps if s.get("tree_nodes")]
    summary = {
        "driver": run.get("driver"),
        "phone": run.get("phone"),
        "phone_name": run.get("phone_name", ""),
        "status": run.get("status", RAN),
        "reason": run.get("reason", ""),
        "steps": total,
        "passed": passed,
        "skipped": len(skipped),
        "success_rate": round(passed / total, 3) if total else 0.0,
        "action_ms_median": median(s.get("action_ms") for s in steps if s.get("ok")),
        "action_ms_p90": percentile((s.get("action_ms") for s in steps if s.get("ok")), 90),
        "step_ms_median": median(step_ms),
        "step_ms_p90": percentile(step_ms, 90),
        "screenshot_ms_median": median(s.get("screenshot_ms") for s in steps),
        "screenshot_ms_p90": percentile((s.get("screenshot_ms") for s in steps), 90),
        "tree_ms_median": median(s.get("tree_ms") for s in trees),
        "tree_nodes_median": median(s.get("tree_nodes") for s in trees),
        "labelled_fraction_median": median((s.get("labelled_fraction") for s in trees), digits=3),
        "has_tree": bool(trees),
        "setup": run.get("setup") or [],
        "human_setup_steps": human_setup_steps(run.get("setup") or []),
        "start_ms": run.get("start_ms"),
    }
    summary["score"] = score(summary)
    return summary


def _sum(*values: Any) -> Optional[float]:
    xs = [float(v) for v in values if v is not None]
    return sum(xs) if xs else None


def human_setup_steps(setup: Sequence[Dict[str, Any]]) -> int:
    """How many one-time steps need a person (a tap on the phone, a setting), done or not."""
    return sum(1 for s in setup if s.get("human"))


def score(summary: Dict[str, Any]) -> float:
    """0..100. A driver that did not run scores 0 (it is ordered by readiness instead)."""
    if summary.get("status") != RAN or not summary.get("steps"):
        return 0.0
    success = float(summary.get("success_rate") or 0.0)
    step = summary.get("step_ms_median")
    speed = 0.0 if step is None else max(0.0, 1.0 - float(step) / SPEED_CEILING_MS)
    seeing = float(summary.get("labelled_fraction_median") or 0.0) if summary.get("has_tree") else 0.0
    setup = 1.0 / (1.0 + float(summary.get("human_setup_steps") or 0))
    total = (WEIGHTS["success"] * success + WEIGHTS["speed"] * speed + WEIGHTS["seeing"] * seeing
             + WEIGHTS["setup"] * setup)
    return round(total, 1)


def recommend_order(summaries: Sequence[Dict[str, Any]]) -> List[str]:
    """Real-phone drivers, best first: each driver's best score on any phone it ran on; drivers that never ran
    follow, those that only need setup before those that cannot run. Simulators are not real-phone drivers."""
    best: Dict[str, Dict[str, Any]] = {}
    for s in summaries:
        driver = s.get("driver")
        if not driver or driver == "sim":
            continue
        key = (s.get("status") == RAN, s.get("score") or 0.0, s.get("status") == NEEDS_SETUP)
        if driver not in best or key > best[driver]["key"]:
            best[driver] = {"key": key}
    ranked = sorted(best.items(), key=lambda kv: (kv[1]["key"], -ord(kv[0][0])), reverse=True)
    return [driver for driver, _ in ranked]


def _fmt(value: Any, unit: str = "") -> str:
    if value is None or value == "":
        return "-"
    if isinstance(value, float):
        value = int(round(value)) if unit == "ms" else value
    return f"{value}{' ' + unit if unit and unit != 'ms' else ''}"


SUMMARY_COLUMNS = [
    ("Driver", "driver"), ("Phone", "phone_name"), ("Status", "status"), ("Passed", "passed"),
    ("Step ms (median)", "step_ms_median"), ("Step ms (p90)", "step_ms_p90"),
    ("Action ms (median)", "action_ms_median"), ("Screenshot ms (median)", "screenshot_ms_median"),
    ("Tree ms (median)", "tree_ms_median"), ("Tree nodes (median)", "tree_nodes_median"),
    ("Labelled", "labelled_fraction_median"), ("Human setup steps", "human_setup_steps"), ("Score", "score"),
]


def summary_cells(s: Dict[str, Any]) -> List[str]:
    cells = []
    for _, key in SUMMARY_COLUMNS:
        value = s.get(key)
        if key == "passed":
            value = f"{s.get('passed', 0)}/{s.get('steps', 0)}" if s.get("status") == RAN else "-"
            if s.get("skipped"):
                value += f" ({s['skipped']} skipped)"
        elif key == "labelled_fraction_median":
            value = "-" if value is None else f"{round(float(value) * 100)}%"
        elif key.endswith("_ms_median") or key.endswith("_ms_p90"):
            value = "-" if value is None else str(int(round(float(value))))
        elif key == "tree_nodes_median":
            value = "-" if value is None else str(int(round(float(value))))
        cells.append(_fmt(value))
    return cells


def markdown_table(summaries: Sequence[Dict[str, Any]], runs: Sequence[Dict[str, Any]],
                   order: Sequence[str]) -> str:
    lines = ["# iPhone Use judge", "", "## Drivers", ""]
    lines.append("| " + " | ".join(h for h, _ in SUMMARY_COLUMNS) + " |")
    lines.append("|" + "---|" * len(SUMMARY_COLUMNS))
    for s in summaries:
        lines.append("| " + " | ".join(summary_cells(s)) + " |")
    lines += ["", "Recommended default order for real phones: " + (" > ".join(order) or "-"), ""]
    lines += ["## Not run", ""]
    blocked = [s for s in summaries if s.get("status") != RAN]
    for s in blocked:
        lines.append(f"- {s.get('driver')} on {s.get('phone_name') or s.get('phone')}: {s.get('status')}: "
                     f"{s.get('reason')}")
    if not blocked:
        lines.append("- none")
    lines += ["", "## Setup steps", ""]
    for s in summaries:
        for item in s.get("setup") or []:
            who = "person" if item.get("human") else "cmux"
            lines.append(f"- {s.get('driver')} / {s.get('phone_name') or s.get('phone')}: {item.get('step')} "
                         f"({who}, {item.get('state', '')})")
    lines += ["", "## Steps", "",
              "| Driver | Phone | Step | OK | Action ms | Settle ms | Screenshot ms | Tree ms | Nodes | Labelled | "
              "Verified by | Notes |", "|" + "---|" * 12]
    for run in runs:
        for st in run.get("steps") or []:
            lab = st.get("labelled_fraction")
            lines.append("| " + " | ".join([
                str(run.get("driver")), str(run.get("phone_name") or run.get("phone")), st.get("id", ""),
                _ok(st), _ms(st.get("action_ms")), _ms(st.get("settle_ms")),
                _ms(st.get("screenshot_ms")), _ms(st.get("tree_ms")), _fmt(st.get("tree_nodes")),
                "-" if lab is None else f"{round(float(lab) * 100)}%", st.get("verified_by", "-"),
                (st.get("error") or st.get("skipped") or st.get("notes") or "").replace("|", "/").replace("\n", " ")[:160],
            ]) + " |")
    return "\n".join(lines) + "\n"


def _ok(step: Dict[str, Any]) -> str:
    if step.get("skipped"):
        return "skipped"
    return "yes" if step.get("ok") else "NO"


def _ms(value: Any) -> str:
    return "-" if value is None else str(int(round(float(value))))


def html_report(summaries: Sequence[Dict[str, Any]], runs: Sequence[Dict[str, Any]], order: Sequence[str]) -> str:
    def row(cells: Sequence[str], tag: str = "td") -> str:
        return "<tr>" + "".join(f"<{tag}>{html.escape(str(c))}</{tag}>" for c in cells) + "</tr>"

    parts = ["<!doctype html><meta charset=utf-8><title>iPhone Use judge</title>",
             "<style>body{font:14px -apple-system,sans-serif;margin:24px;color:#222}"
             "table{border-collapse:collapse;margin:12px 0}td,th{border:1px solid #ccc;padding:4px 8px;"
             "text-align:left}th{background:#f4f4f4}.no{color:#b00;font-weight:600}"
             "img{width:160px;border:1px solid #ddd;margin:2px}@media(prefers-color-scheme:dark){"
             "body{background:#1b1b1b;color:#ddd}th{background:#2a2a2a}td,th{border-color:#444}}</style>",
             "<h1>iPhone Use judge</h1><h2>Drivers</h2><table>",
             row([h for h, _ in SUMMARY_COLUMNS], "th")]
    parts += [row(summary_cells(s)) for s in summaries]
    parts.append("</table><p><b>Recommended default order for real phones:</b> "
                 + html.escape(" > ".join(order) or "-") + "</p>")
    for s in summaries:
        if s.get("status") != RAN:
            parts.append(f"<p>{html.escape(str(s.get('driver')))} on "
                         f"{html.escape(str(s.get('phone_name') or s.get('phone')))}: <b>{html.escape(s['status'])}"
                         f"</b>: {html.escape(str(s.get('reason')))}</p>")
    for run in runs:
        if not run.get("steps"):
            continue
        parts.append(f"<h2>{html.escape(str(run.get('driver')))} on "
                     f"{html.escape(str(run.get('phone_name') or run.get('phone')))}</h2><table>")
        parts.append(row(["Step", "OK", "Action ms", "Settle ms", "Screenshot ms", "Tree ms", "Nodes", "Labelled",
                          "Verified by", "Notes", "Screen"], "th"))
        for st in run["steps"]:
            lab = st.get("labelled_fraction")
            cells = [st.get("id", ""), _ok(st), _ms(st.get("action_ms")),
                     _ms(st.get("settle_ms")), _ms(st.get("screenshot_ms")), _ms(st.get("tree_ms")),
                     _fmt(st.get("tree_nodes")), "-" if lab is None else f"{round(float(lab) * 100)}%",
                     st.get("verified_by", "-"), st.get("error") or st.get("skipped") or st.get("notes") or ""]
            shot = st.get("screenshot")
            img = f"<img loading=lazy src='{html.escape(shot)}'>" if shot else ""
            cls = " class=no" if st.get("ok") is False else ""
            parts.append(f"<tr{cls}>" + "".join(f"<td>{html.escape(str(c))}</td>" for c in cells)
                         + f"<td>{img}</td></tr>")
        parts.append("</table>")
    return "\n".join(parts) + "\n"


def build_report(runs: Sequence[Dict[str, Any]]) -> Dict[str, Any]:
    """results.json: every run, its summary, and the recommended order. Later runs of the same driver and
    phone replace earlier ones."""
    latest: Dict[tuple, Dict[str, Any]] = {}
    for run in sorted(runs, key=lambda r: r.get("started_at") or ""):
        latest[(run.get("driver"), run.get("phone"))] = run
    kept = sorted(latest.values(), key=lambda r: (r.get("driver") != "sim", str(r.get("driver")), str(r.get("phone"))))
    summaries = [summarize(r) for r in kept]
    order = recommend_order(summaries)
    return {"tasks": TASKS, "weights": WEIGHTS, "summaries": summaries, "recommended_order": order, "runs": kept}
