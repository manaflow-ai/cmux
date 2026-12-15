#!/usr/bin/env python3
"""The screens `cmux ui goto` knows (cmux-tui/crates/cmux-tui/src/cli/app/ui_goto/routes.json), read from Python: which
route a change's paths show, and the steps that put a running copy on it. hot-verify.py look runs them before its
before/after shots, and scripts/ci/ui_shot_check.py fails a look whose shots stayed on Chief Home.

Leo, 2026-12-08: "you guys need to be able to directly go form one place to the other."

    ui_routes.py pick PATH...      the route those changed paths show (JSON)
    ui_routes.py steps ROUTE[/V]   the steps that open it, as hot-verify steps (JSON)

One table for the Rust command, the looks and the check: a route added there is picked here with no other change.
"""

from __future__ import annotations

import json
import os
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
ROUTES = ROOT / "cmux-tui/crates/cmux-tui/src/cli/app/ui_goto/routes.json"
CHIEF = "chief"
MAX_REPEAT = 60


class RouteError(Exception):
    """A route or variant the table does not have, or a table that is not one."""


def load(path: Path = ROUTES) -> dict:
    """The routes table at PATH."""
    try:
        table = json.loads(Path(path).read_text())
    except (OSError, ValueError) as error:
        raise RouteError(f"{path}: {error}") from error
    if not isinstance(table, dict) or not isinstance(table.get("routes"), list):
        raise RouteError(f"{path}: a routes table is {{\"routes\": [...]}}")
    return table


def route(table: dict, route_id: str) -> dict:
    for entry in table["routes"]:
        if entry.get("id") == route_id:
            return entry
    raise RouteError(f"no route {route_id!r}; routes: {', '.join(r['id'] for r in table['routes'])}")


def covers(prefix: str, path: str) -> bool:
    """Whether PATH is PREFIX (a file) or under it (a folder)."""
    prefix = prefix.rstrip("/")
    return path == prefix or path.startswith(prefix + "/")


def matched(entry: dict, changed: list[str]) -> list[str]:
    """The changed paths ENTRY's paths cover."""
    return [p for p in changed if any(covers(prefix, p) for prefix in entry.get("paths") or [])]


def pick(table: dict, changed: list[str]) -> tuple[dict | None, list[str]]:
    """(the route the change shows, the paths that picked it), or (None, []): the route covering the most changed
    paths; a tie goes to the route listed first, and Chief only wins when no other route covers as many."""
    best, best_paths = None, []
    for entry in sorted(table["routes"], key=lambda r: r.get("id") == CHIEF):
        paths = matched(entry, changed)
        if len(paths) > len(best_paths):
            best, best_paths = entry, paths
    return best, best_paths


# Filename hints that narrow a Settings change from the default General tab to the section the change renders on.
SETTINGS_VARIANT_HINTS: tuple[tuple[str, tuple[str, ...]], ...] = (
    ("sidebar", ("workspacerow", "sidebar")),
    ("browser", ("choiceset", "toolbarbutton", "siteengine", "browser")),
    ("appearance", ("visualchoice", "theme", "accent", "background", "wallpaper", "backdrop", "density", "textsize", "appearance")),
    ("notifications", ("notification", "sound")),
    ("tabs", ("tabbar", "chromestyle", "splitsizing")),
    ("chat", ("chatroot", "composer")),
    ("terminal", ("ghostty", "terminal")),
    ("editor", ("codeeditor", "fontpicker", "fontpreview")),
    ("agents", ("agentharness", "agenttool", "agentskill", "agenthook", "mcpserver", "worktreesetup")),
    ("keyboard", ("keyboard", "shortcut")),
)


def pick_target(table: dict, changed: list[str]) -> tuple[dict | None, str | None, list[str]]:
    """(route entry, ROUTE[/VARIANT] target, matched paths) for CHANGED. When the matched route is `settings`,
    narrows to a section variant if the changed filenames name a specific Settings section."""
    entry, paths = pick(table, changed)
    if entry is None:
        return None, None, []
    target = entry["id"]
    if target == "settings":
        variants = entry.get("variants") or {}
        names = [Path(p).name.lower() for p in paths]
        for variant, hints in SETTINGS_VARIANT_HINTS:
            if variant in variants and any(any(hint in name for hint in hints) for name in names):
                target = f"settings/{variant}"
                break
    return entry, target, paths


def touches_chief(table: dict, changed: list[str]) -> bool:
    """Whether the change touches a path the Chief route covers (a look on Chief Home is then the right screen)."""
    return bool(matched(route(table, CHIEF), changed))


def split(target: str) -> tuple[str, str | None]:
    """ROUTE[/VARIANT] as (route, variant or None); a whole id that names a route wins over the split."""
    if "/" in target:
        head, _, tail = target.rpartition("/")
        return head, tail or None
    return target, None


def _variant(entry: dict, name: str | None) -> tuple[str, dict, int | None]:
    """(variant key, its spec, its count for a counted variant) for NAME, else the route's default."""
    variants = entry.get("variants") or {}
    name = name or entry.get("default_variant")
    if not name:
        return "", {}, None
    if name in variants:
        spec = variants[name]
        count = (spec.get("repeat") or {}).get("default") if "{n}" in name else None
        return name, spec, count
    for key, spec in variants.items():
        if "{n}" not in key:
            continue
        head, _, tail = key.partition("{n}")
        middle = name[len(head):len(name) - len(tail) if tail else None]
        if name.startswith(head) and name.endswith(tail) and middle.isdigit():
            count = int(middle)
            most = min(int((spec.get("repeat") or {}).get("max", MAX_REPEAT)), MAX_REPEAT)
            if not 1 <= count <= most:
                raise RouteError(f"{entry['id']}/{name}: the count is 1 to {most}")
            return key, spec, count
    raise RouteError(f"{entry['id']} has no variant {name!r}; variants: {', '.join(variants) or 'none'}")


def is_debug(step: dict) -> bool:
    """A step only a debug build answers (debug.* methods, `cmux app call`)."""
    rpc = step.get("rpc")
    if isinstance(rpc, dict):
        return str(rpc.get("method", "")).startswith("debug.")
    words = [str(w) for w in step.get("cmux") or []]
    return words[:2] == ["app", "call"]


def expand(table: dict, target: str, debug: bool = False) -> tuple[str, list[dict], list[str]]:
    """(the route/variant id, its steps as {"cmux": words, "wait": s} or {"rpc": method, "params": {}, "wait": s},
    the debug-only steps left out when DEBUG is false). Counted steps repeat with {i} filled in."""
    route_id, name = split(target)
    try:
        entry = route(table, target)
        name = None
    except RouteError:
        entry = route(table, route_id)
    key, spec, count = _variant(entry, name)
    shown = key.replace("{n}", str(count)) if count is not None else key
    target = f"{entry['id']}/{shown}" if shown else entry["id"]
    route_steps = [*(entry.get("steps") or []), *(spec.get("steps") or [])]
    if any("terminal_workspace" in step for step in route_steps):
        # The CLI reads the workspace ID from the app, then targets the selected pane for splits.
        return target, [{"cmux": ["ui", "goto", target, "--no-verify"], "wait": 0.0}], []
    steps, skipped = [], []
    for step in route_steps:
        times = range(1, count + 1) if step.get("each") and count else [None]
        for index in times:
            fill = (lambda s: s.replace("{i}", str(index))) if index is not None else (lambda s: s)
            if isinstance(step.get("rpc"), dict):
                made = {"rpc": step["rpc"]["method"], "params": json.loads(fill(json.dumps(step["rpc"].get("params") or {})))}
            else:
                made = {"cmux": [fill(str(w)) for w in step.get("cmux") or []]}
            made["wait"] = float(step.get("wait", 0))
            if is_debug(step) and not debug:
                skipped.append(made.get("rpc") or " ".join(made["cmux"]))
                continue
            steps.append(made)
    return target, steps, skipped


# ---------------------------------------------------------------- the Settings page a change shows
# Leo, 2026-12-15, on cutting the gate's noise. A Settings change's look clicked Settings, landed on General, shot the same
# pixels before and after and posted nothing (cmux#83006: thumbnail tiles on Appearance; cmux#83948: the cursor
# picker on Terminal; cmux#84001: the Tabs and Panes preview). The page is read off the Settings page registry (the
# schema export's `page`: each category's rows), never a hand list: the setting keys the change's lines name vote for
# the category that holds them; a stylesheet goes with the file that imports it; a file that names no key is matched
# by its name's words against the categories' ids and titles. The release socket's `settings.open {"setting": KEY}`
# opens the page holding KEY with that row shown.
SCHEMA = ROOT / "schemas/settings/settings-schema.json"
SETTINGS_WEB = "webviews/src/pages/settings/"
SETTINGS_KEY = re.compile(r"""["'`]([a-z][A-Za-z0-9]*(?:\.[A-Za-z0-9]+)+)["'`]""")
CSS_IMPORT = re.compile(r"""import\s+["']([^"']+\.css)["']""")
# Words a settings file's name shares with every page: they name no page.
NAME_NOISE = frozenset({"editor", "editors", "picker", "keys", "key", "preview", "card", "cards", "row", "rows",
                        "settings", "setting", "page", "components", "component", "view", "panel", "kind", "face",
                        "choice", "choices", "test", "gallery", "and", "the", "index", "types", "model", "look"})
SURFACE_NEXT = "next step: add click-through steps (state64) or `Visual: none (WHY)`"


def settings_registry(path: Path = SCHEMA, text: str | None = None) -> dict:
    """{"order": [category ids], "titles": {id: text}, "homes": {row key: category id}, "rows": {row key: title}}
    from the schema export's `page` (the categories the Settings page draws, webviews/src/pages/settings/categories.ts
    reads the same). TEXT is the schema itself (a commit's copy, read with git show), else PATH is read."""
    try:
        schema = json.loads(text if text is not None else Path(path).read_text())
        page = schema["page"]["categories"]
    except (OSError, ValueError, KeyError, TypeError) as error:
        raise RouteError(f"{path}: no Settings page registry ({error})") from error
    sections = {s.get("id"): (s.get("title") or {}).get("text") for s in schema.get("sections") or []
                if isinstance(s, dict)}
    rows = {r["key"]: (r.get("title") or {}).get("text") or r["key"] for r in schema.get("rows") or []
            if isinstance(r, dict) and isinstance(r.get("key"), str)}
    order, titles, homes = [], {}, {}
    for category in page:
        cid = category.get("id")
        if not isinstance(cid, str):
            continue
        order.append(cid)
        title = category.get("title") or {}
        titles[cid] = title.get("text") or sections.get(title.get("section")) or cid
        for group in category.get("groups") or []:
            for key in group.get("rows") or []:
                homes.setdefault(key, cid)
    return {"order": order, "titles": titles, "homes": homes, "rows": rows}


def _words(name: str) -> list[str]:
    stem = Path(name).name.split(".")[0]
    return [w.lower() for w in re.findall(r"[A-Z]+(?![a-z])|[A-Z]?[a-z]+|\d+", stem)]


def _owners(css: str, texts: dict) -> list[str]:
    """The changed files whose lines import CSS (by its path from theirs)."""
    found = []
    for path, text in texts.items():
        for spec in CSS_IMPORT.findall(text or ""):
            if spec.startswith(".") and os.path.normpath(os.path.join(os.path.dirname(path), spec)) == css:
                found.append(path)
    return found


def settings_surface(changed: list[str], read, registry: dict | None = None) -> dict:
    """The Settings page CHANGED shows: {"category", "title", "setting", "row", "how", "votes"}, or
    {"category": None, "why"} when no page can be named. READ(path) is the change's own lines of PATH (a new file's
    whole text), None when unread."""
    registry = registry or settings_registry(SCHEMA)  # SCHEMA read now: a test or caller may point it elsewhere
    homes, titles = registry["homes"], registry["titles"]
    mine = [p for p in changed if p.startswith(SETTINGS_WEB) and not re.search(r"\.(test|gallery)\.", p)]
    if not mine:
        return {"category": None, "why": "no Settings page file is in the change"}
    texts = {p: read(p) for p in mine}
    votes: dict[str, int] = {}
    first: dict[str, tuple[int, str]] = {}
    seen = 0
    for path in mine:
        if path.endswith(".css"):
            continue  # a stylesheet votes through the file that imports it (that file's own keys)
        for key in SETTINGS_KEY.findall(texts.get(path) or ""):
            home = homes.get(key)
            if home is None:
                continue
            votes[home] = votes.get(home, 0) + 1
            seen += 1
            first.setdefault(home, (seen, key))
    how = "the setting keys the change's lines name"
    if not votes:
        # No key: the file names' words against the pages' ids and titles. A stylesheet that a changed file imports
        # goes by that file's name, so terminalCursor.css and TerminalCursorPicker.tsx name the same page.
        how = "the changed file names against the Settings pages' names"
        names = {}
        for path in mine:
            owners = _owners(path, texts) if path.endswith(".css") else []
            names[path] = [w for p in (owners or [path]) for w in _words(p)]
        for path, words in names.items():
            for cid in registry["order"]:
                page = set(_words(cid)) | {w.lower() for w in re.findall(r"[A-Za-z]+", titles.get(cid) or "")}
                hit = [w for w in words if w not in NAME_NOISE and w in page]
                if hit:
                    votes[cid] = votes.get(cid, 0) + len(hit)
                    first.setdefault(cid, (len(first), ""))
    if not votes:
        return {"category": None, "why": (f"none of {', '.join(Path(p).name for p in mine[:4])} names a setting key "
                                          "or a Settings page")}
    best = sorted(votes, key=lambda c: (-votes[c], first[c][0]))[0]
    setting = first[best][1] or next((k for k, home in homes.items() if home == best), "")
    if not setting:
        return {"category": None, "why": f"Settings > {titles.get(best, best)} has no setting row to open"}
    return {"category": best, "title": titles.get(best, best), "setting": setting,
            "row": registry["rows"].get(setting, setting), "how": how, "votes": votes}


def surface_steps(surface: dict) -> list[dict]:
    """The release socket steps that open SURFACE's page with its row shown."""
    return [{"rpc": "settings.open", "params": {"setting": surface["setting"]}, "wait": 3.0}]


def surface_unreached(surface: str, why: str) -> str:
    """The loud reason a look that could not get to SURFACE posts (ui_proof_verdict.py LOOK_FAILED's words)."""
    return f"UI look could not run: could not reach {surface} ({why}); {SURFACE_NEXT}"


def main(argv: list[str]) -> int:
    if len(argv) >= 2 and argv[0] == "pick":
        table = load()
        entry, target, paths = pick_target(table, argv[1:])
        print(json.dumps({"route": entry and entry["id"], "target": target, "matched_paths": paths,
                          "touches_chief": touches_chief(table, argv[1:])}, indent=2))
        return 0
    if len(argv) == 2 and argv[0] == "steps":
        shown, steps, skipped = expand(load(), argv[1])
        print(json.dumps({"id": shown, "steps": steps, "debug_only": skipped}, indent=2))
        return 0
    print(__doc__.strip(), file=sys.stderr)
    return 2


if __name__ == "__main__":
    try:
        sys.exit(main(sys.argv[1:]))
    except RouteError as error:
        print(f"ui_routes: {error}", file=sys.stderr)
        sys.exit(2)
