#!/usr/bin/env python3
"""Fail a UI look whose screenshots are only the Chief intro screen when the change is not Chief's.

Leo, 2026-12-08: "i feel like our screenshots are generally extremely [bad] and don't even take any useful screenshots
other than the intro screen of chief. like. you guys need to be able to directly go form one place to the other."

A launch opens Chief Home, so a look that shoots the window it launched shows Chief whatever the change was. The
change's paths pick a route in the `cmux ui goto` table (scripts/cmux-next/ui_routes.py); a look whose shots never left
Chief Home while the change shows another route is not a look at the change. It fails with the route to open:

    cmux ui goto ROUTE --shot PATH        (a debug build: sized, fixtures, the screen read back)
    hot-verify.py look                    opens the route itself before its before/after shots

What it reads, per look:
  a hot-verify look's out dir      receipt.json: plan.changed, flow.steps_source, route {id, arrived, ...}
  `cmux ui goto --shot` sidecars   PNG.json: {where: {top_page}} (the screen the app said it showed)
  a tour manifest                  manifest.json: steps[].where.top_page

    ui_shot_check.py --paths-file CHANGED.txt LOOK...     exit 1 on a Chief-only look, 0 otherwise

scripts/ci/ui_proof_verdict.py runs `problem()` on every look it records, so the `cmux/ui-proof` gate fails too.
"""

from __future__ import annotations

import argparse
import json
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent / "cmux-next"))
import ui_routes  # noqa: E402

HOME = "home"


def _read(path: Path):
    try:
        return json.loads(path.read_text())
    except (OSError, ValueError):
        return None


def screens(look: Path) -> list[str | None]:
    """The top page each shot of LOOK said it showed ("home" for Chief Home; None when the shot did not say)."""
    if look.is_file() and look.suffix == ".json":
        data = _read(look)
        if isinstance(data, dict) and isinstance(data.get("steps"), list):
            return [((s.get("where") or {}).get("top_page")) for s in data["steps"]
                    if isinstance(s, dict) and s.get("shot")]
        if isinstance(data, dict) and isinstance(data.get("where"), dict):
            return [data["where"].get("top_page")]
        return []
    found = []
    for sidecar in sorted(look.rglob("*.png.json")) if look.is_dir() else []:
        data = _read(sidecar)
        if isinstance(data, dict) and isinstance(data.get("where"), dict):
            found.append(data["where"].get("top_page"))
    manifest = look / "manifest.json" if look.is_dir() else None
    if manifest is not None and manifest.is_file():
        found.extend(screens(manifest))
    return found


def problem(changed: list[str], receipt: dict | None = None, shown: list[str | None] | None = None,
            table: dict | None = None) -> str | None:
    """Why the look's shots are not the change's screen, or None. RECEIPT is a hot-verify look's receipt.json;
    SHOWN the top pages its shots said they showed."""
    table = table or ui_routes.load()
    if not changed or ui_routes.touches_chief(table, changed):
        return None
    entry, paths = ui_routes.pick(table, changed)
    if entry is None:
        return None  # no route shows these paths: nothing to say which screen is the change's
    goto = f"`cmux ui goto {entry['id']}`"
    why = f"the change shows {entry['id']} ({', '.join(paths[:3])}{', ...' if len(paths) > 3 else ''})"
    known = [s for s in shown or [] if s]
    if known:
        if all(s == HOME for s in known):
            return f"every shot is Chief Home, but {why}: open it with {goto} before shooting"
        return None
    if receipt is None:
        return None
    source = str((receipt.get("flow") or {}).get("steps_source") or "")
    if source and source != "generic walk" and not source.startswith("generic walk:"):
        return None  # a flow or --state steps file shoots the screens it names
    route = receipt.get("route") or {}
    if route.get("arrived"):
        return None
    said = f" (the look: {route['note']})" if route.get("note") else ""
    return (f"the look shot Chief Home, the screen a launch opens, but {why}{said}: "
            f"hot-verify.py look opens it before its shots; by hand, {goto}")


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--paths-file", required=True, help="the change's paths, one per line")
    parser.add_argument("looks", nargs="+", help="a look's out dir, a tour manifest or a ui goto sidecar")
    args = parser.parse_args(argv)
    changed = [l.strip() for l in Path(args.paths_file).read_text().splitlines() if l.strip()]
    failed = 0
    for look in map(Path, args.looks):
        receipt = _read(look / "receipt.json") if look.is_dir() else None
        why = problem(changed, receipt if isinstance(receipt, dict) else None, screens(look))
        if why:
            failed += 1
            print(f"::error::{look}: {why}")
        else:
            print(f"{look}: ok")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
