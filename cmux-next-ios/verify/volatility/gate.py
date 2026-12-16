#!/usr/bin/env python3
"""The Workspaces volatility bench's gate (cmux-next-ios/verify/volatility/README.md, "Gate").

Reads every `VOLATILITY <case> <json>` result the UI test printed (ui-test.log, ui-console.txt
and the attachments under an evidence directory), and fails when:

- a case it expected ran to no result, or its result has an error;
- any target the result measured missed (`pass: false`); report-only rows (`pass: null`) never fail.

Usage: gate.py EVIDENCE_DIR [--expect CASE ...] [--summary FILE] [--json OUT]
Exit 0: every case ran and met every target. Exit 1: a miss (each named). Exit 2: no result at all.
"""
from __future__ import annotations

import argparse
import json
import pathlib
import re
import sys

LINE = re.compile(r"VOLATILITY (\S+) (\{.*\})\s*$")


def results(evidence: pathlib.Path) -> dict[str, dict]:
    """The last result of each case found under `evidence` (logs and text attachments)."""
    found: dict[str, dict] = {}
    paths = sorted(p for p in evidence.rglob("*") if p.is_file() and p.suffix in {".log", ".txt", ".json"})
    for path in paths:
        try:
            text = path.read_text(errors="replace")
        except OSError:
            continue
        for line in text.splitlines():
            match = LINE.search(line)
            if not match:
                continue
            try:
                result = json.loads(match.group(2))
            except json.JSONDecodeError:
                continue
            if isinstance(result, dict):
                found[match.group(1)] = result
    # The UI test also keeps each result as an attachment, `VOLATILITY-<case>` (ui-attachments/,
    # named by manifest.json): read when no log line carried it.
    for manifest in evidence.rglob("manifest.json"):
        try:
            tests = json.loads(manifest.read_text())
        except (OSError, json.JSONDecodeError):
            continue
        for test in tests if isinstance(tests, list) else []:
            for attachment in test.get("attachments", []):
                name = attachment.get("suggestedHumanReadableName", "")
                match = re.match(r"VOLATILITY-(.+?)_\d+_[0-9A-F-]+\.txt$", name)
                if not match or match.group(1) in found:
                    continue
                try:
                    result = json.loads((manifest.parent / attachment.get("exportedFileName", "")).read_text())
                except (OSError, json.JSONDecodeError):
                    continue
                if isinstance(result, dict):
                    found[match.group(1)] = result
    return found


def misses(result: dict) -> list[str]:
    """Each target the result missed, as one line."""
    out = []
    if result.get("error"):
        out.append(f"error: {result['error']}")
    targets = result.get("targets")
    if not isinstance(targets, list) or not targets:
        out.append("no targets in the result")
        return out
    for target in targets:
        if target.get("pass") is False:
            out.append(f"{target.get('metric')} = {target.get('value')} (target {target.get('target')})")
    motion = (result.get("total") or {}).get("motion") or {}
    if out and motion.get("examples"):
        out.append("motion: " + "; ".join(motion["examples"][:6]))
    return out


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    parser.add_argument("evidence", type=pathlib.Path)
    parser.add_argument("--expect", nargs="*", default=[], help="case names that must have a result")
    parser.add_argument("--summary", type=pathlib.Path, help="append a Markdown table here (GITHUB_STEP_SUMMARY)")
    parser.add_argument("--json", type=pathlib.Path, help="write the verdict as JSON here")
    args = parser.parse_args(argv)
    found = results(args.evidence)
    verdict: dict[str, list[str]] = {}
    for case in args.expect:
        if case not in found:
            verdict[case] = ["no result: the case did not run to its end"]
    for case, result in sorted(found.items()):
        verdict[case] = misses(result)
    lines = ["| case | verdict |", "| --- | --- |"]
    for case, problems in sorted(verdict.items()):
        lines.append(f"| {case} | {'pass' if not problems else '<br>'.join(problems)} |")
    table = "\n".join(lines)
    print(table)
    if args.summary:
        with args.summary.open("a") as handle:
            handle.write("### Workspaces volatility gate\n\n" + table + "\n")
    if args.json:
        args.json.write_text(json.dumps({"cases": verdict}, indent=1, sort_keys=True))
    if not found and not args.expect:
        print("volatility gate: no VOLATILITY result found under", args.evidence, file=sys.stderr)
        return 2
    failed = [case for case, problems in verdict.items() if problems]
    for case in failed:
        print(f"::error::volatility {case}: " + "; ".join(verdict[case]), file=sys.stderr)
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
