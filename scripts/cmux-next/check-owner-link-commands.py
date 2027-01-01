#!/usr/bin/env python3
"""Every command the cmux NEXT app sends its daemon is decided for the link to a person's own remote machine.

The daemon takes only the commands on `COMMANDS` (native_owner.rs) over that link and refuses every other one with
`remote_denied`. A command the app adds and nobody decides fails only there: `new-tab` and `set-default-colors` were
missing on 2026-11-05, and `cmux cloud ssh` met `remote_denied`. So each command stands on exactly one of two lists:
`COMMANDS`, or `NOT_OVER_NATIVE_OWNER` (remote_entry_native_dispatch_tests.rs), the ones refused on purpose.

The app's commands are each `static let command = "..."` under CmuxNextDaemon and each request the build generates
(bindings.json). `fs.*` has its own gate. A Rust test held this, but no job ran it when only Swift changed.

Usage: check-owner-link-commands.py [--repo DIR]
Exit 0: every command is decided; 1: one is not (each is printed, with the list it belongs on).
"""
from __future__ import annotations

import argparse
import json
import re
import sys
from pathlib import Path

SWIFT = Path("Packages/macOS/CmuxNext/Sources/CmuxNextDaemon")
BINDINGS = Path("cmux-tui/bindings/codegen/swift_app/bindings.json")
SERVER = Path("cmux-tui/crates/cmux-tui-core/src/server")
TAKEN = (SERVER / "native_owner.rs", "COMMANDS")
REFUSED = (SERVER / "remote_entry_native_dispatch_tests.rs", "NOT_OVER_NATIVE_OWNER")

DECLARED = re.compile(r'\bstatic let command(?:\s*:\s*String)?\s*=\s*"([^"\\]+)"')
QUOTED = re.compile(r'"([^"]+)"')


def rust_list(repo: Path, source: tuple[Path, str]) -> list[str]:
    path, name = source
    text = (repo / path).read_text(encoding="utf-8")
    found = re.search(rf"^const {name}: &\[&str\] = &\[\n(.*?)^\];", text, re.S | re.M)
    if found is None:
        raise SystemExit(f"{path}: no list `const {name}: &[&str] = &[...]` (this check reads it by that form)")
    lines = (line.split("//", 1)[0] for line in found.group(1).splitlines())
    return [command for line in lines for command in QUOTED.findall(line)]


def app_commands(repo: Path) -> dict[str, str]:
    """Command -> where the app declares it."""
    where: dict[str, str] = {}
    for path in sorted((repo / SWIFT).rglob("*.swift")):
        text = path.read_text(encoding="utf-8")
        for match in DECLARED.finditer(text):
            where.setdefault(match.group(1), f"{path.relative_to(repo)}:{text.count(chr(10), 0, match.start()) + 1}")
    for family in json.loads((repo / BINDINGS).read_text(encoding="utf-8"))["families"].values():
        for command in family.get("requests") or {}:
            where.setdefault(command, str(BINDINGS))
    return where


def problems(repo: Path) -> list[str]:
    taken, refused = rust_list(repo, TAKEN), rust_list(repo, REFUSED)
    app = app_commands(repo)
    if not (taken and refused and app):
        return [f"read {len(taken)} taken, {len(refused)} refused and {len(app)} app commands: one of them is empty"]
    found = [
        f"`{command}` ({where}) is on neither owner link list, so a person's own remote machine refuses it and nobody "
        f"decided that. Add it to `{REFUSED[1]}` in {REFUSED[0]} (refused, the usual choice). To let it through "
        f"instead, it needs review: `{TAKEN[1]}` and `raw_command` in {TAKEN[0]}, and a test."
        for command, where in sorted(app.items())
        if command not in taken and command not in refused and not command.startswith("fs.")
    ]
    found += [
        f"`{command}` is on both owner link lists, and the machine takes it. Take it off `{REFUSED[1]}` in {REFUSED[0]}, "
        f"or off `{TAKEN[1]}` in {TAKEN[0]} if it must be refused."
        for command in sorted(set(taken) & set(refused))
    ]
    return found


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--repo", type=Path, default=Path(__file__).resolve().parents[2])
    repo = parser.parse_args().repo
    found = problems(repo)
    for problem in found:
        print(f"::error title=owner link commands::{problem}")
    if not found:
        print(f"owner link commands: {len(app_commands(repo))} app commands, each decided")
    return 1 if found else 0


if __name__ == "__main__":
    sys.exit(main())
