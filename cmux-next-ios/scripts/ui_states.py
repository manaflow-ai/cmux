#!/usr/bin/env python3
"""Named iOS UI states for screenshots (CMUX-2258).

The catalog is CmuxMobileKit/Sources/CmuxMobileShell/UIStates.swift, one state per line:
`.init("name", [flags], touches: [paths]),`. This reads it and says which states a change touches
and how to open each one, so a UI change shows those states before and after.

  python3 -I cmux-next-ios/scripts/ui_states.py --list
  python3 -I cmux-next-ios/scripts/ui_states.py --base origin/feat-cmux-next --head HEAD
  python3 -I cmux-next-ios/scripts/ui_states.py --base origin/feat-cmux-next --launch UDID BUNDLE_ID
  python3 -I cmux-next-ios/scripts/ui_states.py --check
"""
import argparse
import json
import re
import subprocess
import sys
from pathlib import Path

IOS = Path(__file__).resolve().parent.parent
CATALOG = IOS / "CmuxMobileKit/Sources/CmuxMobileShell/UIStates.swift"
LINE = re.compile(r'^\s*\.init\("(?P<name>[^"]+)",\s*\[(?P<args>[^\]]*)\],\s*touches:\s*\[(?P<touches>[^\]]*)\]\),\s*$')
STRING = re.compile(r'"((?:[^"\\]|\\.)*)"')


def parse(text):
    """The catalog's states, in order: name, flags, touched paths."""
    states = []
    for line in text.splitlines():
        match = LINE.match(line)
        if match:
            states.append({"name": match["name"], "arguments": STRING.findall(match["args"]),
                           "touches": STRING.findall(match["touches"])})
    return states


def check(states, text):
    """Problems with the catalog: a line in its list that does not parse, a repeated name, a bad path."""
    problems = []
    body = text.split("catalog: [Entry] = [", 1)[-1].split("\n    ]", 1)[0]
    for line in body.splitlines():
        if line.strip().startswith(".init(") and not LINE.match(line):
            problems.append(f"not one state per line in the parsed form: {line.strip()}")
    names = [state["name"] for state in states]
    problems += [f"repeated name: {name}" for name in sorted({n for n in names if names.count(n) > 1})]
    for state in states:
        for path in state["touches"]:
            if not path.endswith("/") or not (IOS / path).is_dir():
                problems.append(f"{state['name']}: {path} is no folder under cmux-next-ios/")
    if not states:
        problems.append("no states parsed")
    return problems


def touched(states, changed):
    """The states whose paths a change to `changed` (paths from the repository root) can alter."""
    under = [path[len("cmux-next-ios/"):] for path in changed if path.startswith("cmux-next-ios/")]
    return [state for state in states if any(path.startswith(prefix) for path in under for prefix in state["touches"])]


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--list", action="store_true", help="every state, one per line")
    parser.add_argument("--check", action="store_true", help="the catalog parses, names are unique, paths exist")
    parser.add_argument("--base", help="the change's base (git ref)")
    parser.add_argument("--head", default="HEAD")
    parser.add_argument("--launch", nargs=2, metavar=("UDID", "BUNDLE_ID"), help="print an xcrun simctl launch line per state")
    parser.add_argument("--json", action="store_true")
    args = parser.parse_args()
    text = CATALOG.read_text()
    states = parse(text)
    if args.check:
        problems = check(states, text)
        for problem in problems:
            print(problem, file=sys.stderr)
        print(f"{len(states)} states, {len(problems)} problems")
        return 1 if problems else 0
    if args.base:
        names = subprocess.run(["git", "diff", "--name-only", f"{args.base}...{args.head}"], cwd=IOS, check=True,
                               capture_output=True, text=True).stdout.split()
        states = touched(states, names)
    elif not args.list:
        parser.error("pass --list, --check or --base")
    if args.json:
        print(json.dumps(states, indent=2))
    for state in states if not args.json else []:
        if args.launch:
            udid, bundle = args.launch
            print(f"xcrun simctl launch {udid} {bundle} -CmuxState {state['name']}")
        else:
            print(f"{state['name']:32} {' '.join(state['arguments'])}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
