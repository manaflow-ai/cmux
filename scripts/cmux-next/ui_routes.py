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
