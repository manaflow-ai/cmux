#!/usr/bin/env python3
"""Every stand-in daemon in the cmux-next Swift tests advertises the capability each command it answers needs.

A generated request (cmux-tui/bindings/codegen/swift_app: a command bindings.json lists whose
sdk-schema.json entry names a `capability`) carries that capability as `requiredCapability`, and
`DaemonConnection.request` refuses it with `missingCapabilities` before it leaves the app when the
daemon's `identify` does not list it. A test's stand-in daemon (an inline Python script in a Swift
string that answers `identify`) that answers such a command but leaves the capability out of its
`identify` never receives it: the test fails with "cmux-tui lacks capabilities: X", or worse, passes
without exercising what it claims. #56679 generated the Layout requests; LayoutSizeCommandsTests'
stand-in answered `set-viewport-pane-width` without `viewport-column-resize-v1` and the daemon tests
were red on feat-cmux-next until #69977. check-daemon-capabilities.sh checks only the real daemon.

A stand-in counts a capability as advertised when its name appears anywhere in the test file (a
stand-in often takes its capability list from Swift arguments). A stand-in that answers a command
on purpose without its capability (a test of the refusal) names it on a line in the script:
`# fixture-capability-unadvertised: COMMAND`.

Usage: check-fixture-daemon-capabilities.py [--repo DIR]
Exit 0: every stand-in advertises what its commands need; 1: one does not (each is printed).
"""
from __future__ import annotations

import argparse
import json
import re
import sys
from pathlib import Path

TESTS = Path("Packages/macOS/CmuxNext/Tests")
SCHEMA = Path("cmux-tui/spec/sdk-schema.json")
BINDINGS = Path("cmux-tui/bindings/codegen/swift_app/bindings.json")

# A Swift multi-line string literal, raw (#"""...."""#) or not.
LITERAL = re.compile(r'(#*)"""(.*?)"""\1', re.S)
# A Python stand-in's dispatch on the command name: `cmd == 'x'`, `command in ('x', 'y')`, ...
DISPATCH = re.compile(
    r"\b(?:cmd|command|method|op|name)\s*(?:==\s*|in\s*[\(\[\{])((?:\s*['\"][a-z][a-z0-9-]*['\"]\s*,?)+)")
QUOTED = re.compile(r"['\"]([a-z][a-z0-9-]*)['\"]")
CAPABILITY = re.compile(r"[a-z0-9]+(?:-[a-z0-9]+)*-v\d+")
UNADVERTISED = re.compile(r"#\s*fixture-capability-unadvertised:\s*([a-z0-9-]+)")


def gated_commands(repo: Path) -> dict[str, str]:
    """Command -> capability for every generated request the app refuses to send without it (emit.py)."""
    schema = json.loads((repo / SCHEMA).read_text(encoding="utf-8"))["commands"]
    bindings = json.loads((repo / BINDINGS).read_text(encoding="utf-8"))
    gated: dict[str, str] = {}
    for family in bindings["families"].values():
        for command, binding in (family.get("requests") or {}).items():
            capability = (schema.get(command) or {}).get("capability")
            if capability and isinstance(binding, dict) and "allow_unadvertised_capability" not in binding:
                gated[command] = capability
    return gated


def findings(repo: Path) -> list[str]:
    gated = gated_commands(repo)
    out = []
    for path in sorted((repo / TESTS).rglob("*.swift")):
        text = path.read_text(encoding="utf-8", errors="replace")
        if "identify" not in text:
            continue
        advertised = set(CAPABILITY.findall(text))
        for literal in LITERAL.finditer(text):
            body = literal.group(2)
            if "identify" not in body:
                continue
            answered = {name for match in DISPATCH.finditer(body) for name in QUOTED.findall(match.group(1))}
            allowed = set(UNADVERTISED.findall(body))
            line = text.count("\n", 0, literal.start()) + 1
            for command in sorted(answered - allowed):
                capability = gated.get(command)
                if capability and capability not in advertised:
                    out.append(f"{path.relative_to(repo)}:{line}: the stand-in daemon answers `{command}` but never "
                               f"advertises `{capability}`, which the app's generated request needs before it "
                               f"sends it: add it to the stand-in's identify capabilities (or mark "
                               f"`# fixture-capability-unadvertised: {command}` when the refusal is the test)")
    return out


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--repo", type=Path, default=Path(__file__).resolve().parents[2])
    args = parser.parse_args(argv)
    found = findings(args.repo)
    for finding in found:
        print(f"check-fixture-daemon-capabilities: {finding}", file=sys.stderr)
    if found:
        return 1
    print("check-fixture-daemon-capabilities: every stand-in daemon advertises its commands' capabilities")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
