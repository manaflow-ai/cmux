#!/usr/bin/env python3
"""CMUX-2546: palette pin -> CLI list/filter -> idempotent CLI unpin, in a tagged app.

Run on the GUI fleet: python3 scripts/cmux-next/workspace-pin-check.py --app APP --out DIR.
The existing perf fixture launches without activation and tears down only its tagged processes.
"""
from __future__ import annotations

import argparse
import importlib.util
import json
from pathlib import Path


def check(app):
    def cli(*args):
        result = app.cli("--json", *args)
        assert result.returncode == 0, result.stderr
        return json.loads(result.stdout)

    def rows(value):
        if isinstance(value, list):
            return value
        for key in ("items", "workspaces", "result", "value"):
            if key in value:
                return rows(value[key])
        raise AssertionError(f"workspace list has no rows: {value}")

    cli("workspace", "new", "--name", "CMUX-2546 pin readback", "--no-focus")
    listed = rows(cli("workspace", "list"))
    workspace = next(row["id"] for row in listed if row["name"] == "CMUX-2546 pin readback")
    cli("action", "run", "palette.toggleWorkspacePin", "--target", workspace,
        "--arg", "pinned=true", "--wait")
    pinned = next(row for row in rows(cli("workspace", "list")) if row["id"] == workspace)
    assert pinned.get("pinned") is True, f"palette pin missing from workspace list: {pinned}"
    assert all(key in pinned for key in ("group_id", "group_name", "sidebar_position")), pinned
    assert any(row["id"] == workspace for row in rows(cli("workspace", "list", "--pinned", "true")))
    for verb, expected in (("pin", True), ("pin", True), ("unpin", False), ("unpin", False)):
        cli("workspace", workspace, verb)
        row = next(row for row in rows(cli("workspace", "list")) if row["id"] == workspace)
        assert row.get("pinned") is expected, (verb, row)
        print(json.dumps({"verb": verb, "workspace": row}), flush=True)
    assert not any(row["id"] == workspace for row in rows(cli("workspace", "list", "--pinned", "true")))
    assert any(row["id"] == workspace for row in rows(cli("workspace", "list", "--pinned", "false")))
    cli("action", "run", "palette.toggleWorkspacePin", "--target", workspace, "--wait")
    row = next(row for row in rows(cli("workspace", "list")) if row["id"] == workspace)
    assert row.get("pinned") is True, f"CLI unpin left the palette's sidebar state pinned: {row}"
    print("PASS CMUX-2546 palette action, list fields, filters, repeated pin/unpin", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--app", required=True)
    parser.add_argument("--out", required=True)
    args = parser.parse_args()
    Path(args.out).mkdir(parents=True, exist_ok=True)
    spec = importlib.util.spec_from_file_location("perf_gate", Path(__file__).with_name("perf-gate.py"))
    fixture = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(fixture)
    app = fixture.App(args.app, args.out)
    try:
        app.launch()
        check(app)
    finally:
        app.stop()


if __name__ == "__main__":
    main()
