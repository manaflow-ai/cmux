#!/usr/bin/env python3
"""Main-thread work proportional to the change: the CI ratchet over guardrails.py's session-scale rules.

The rule (plans/cmux-next/main-thread-scheduling.md 1.4): main-thread work for a change is proportional to what
changed, never to the size of the session. One unguarded `fronts.removeValue(forKey:)` in CloudFrontedChats.rekey
re-ran every tab title, sidebar row and link-place item for each new agent chat tab: 0.7 to 1.3 s of main-thread
stall per new tab at 1,451 workspaces (2026-12-05). guardrails.py's line rules name the shapes a line shows; the
pre-push hook judges only the lines a push adds, and a push can skip it. This runs the same rules over the whole
tree on every pull request that touches Mac Swift and fails on a hit the ratchet file does not hold.

The ratchet (RATCHET, beside this file) lists today's hits, one per line: rule, path, line, code. A hit matches an
entry by rule, path and its code text (whitespace collapsed), as a multiset; the line number is for the reader and
`update` rewrites it. A hit whose file moved matches a left-over entry of the same rule and text. Per rule the
ratchet may not grow over the base's (`check --base-rev REV`), so the list only shrinks: fix a hit, then run
`update`. An entry nothing matches any more is stale: `check` names it, `update` drops it.

The runtime half is the large-session benchmark (cmux#76385, `feat-cmux-next-large-session-stress`), which counts
the work per action at 30 / 1,500 / 15,000 workspaces; a static rule cannot see a walk in a function another file
calls.

  python3 -I scripts/cmux-next/main-thread-ratchet.py check [--base-rev HEAD^1] [--rev HEAD]
  python3 -I scripts/cmux-next/main-thread-ratchet.py update [--rev HEAD]   # after a fix (commit first)
  python3 -I scripts/cmux-next/main-thread-ratchet.py inventory [--rev HEAD] # hits by rule and file, markdown
"""
from __future__ import annotations

import argparse
import collections
import functools
import importlib.util
import re
import subprocess
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
RATCHET_NAME = "main-thread-ratchet.tsv"
RATCHET_PATH = f"scripts/cmux-next/{RATCHET_NAME}"
# The rules this ratchet holds: guardrails.py's session-scale classes (2026-12-03) and the observation-scope walk.
RULES = (
    "quiet-write",
    "observable-generic",
    "per-call-formatter",
    "hot-path-ffi",
    "store-scan",
    "item-shared-read",
    "nested-tracking",
    "main-hop-per-item",
    "observation-scope",
)
HEADER = """\
# Main-thread ratchet: today's hits of guardrails.py's session-scale rules (main-thread-ratchet.py; rows only go
# down). Columns: rule, path, line, code. A hit matches a row by rule, path and code; the line is for the reader.
# Fixed one? `python3 -I scripts/cmux-next/main-thread-ratchet.py update` after committing drops its row. Never add
# a row by hand: a new hit takes the fix the check prints, or an inline `// <rule>-allow: <why>` a reviewer accepts.
"""


@functools.lru_cache(maxsize=None)
def load_guardrails():
    spec = importlib.util.spec_from_file_location("cmux_next_guardrails_for_ratchet", HERE / "guardrails.py")
    module = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = module
    spec.loader.exec_module(module)
    return module


def key_text(text: str) -> str:
    """The code a row is matched by: whitespace collapsed, so re-indenting a line is not a new hit."""
    return re.sub(r"\s+", " ", text).strip()


class Row:
    __slots__ = ("rule", "path", "line", "code")

    def __init__(self, rule: str, path: str, line: int, code: str):
        self.rule, self.path, self.line, self.code = rule, path, line, key_text(code)

    def tsv(self) -> str:
        return f"{self.rule}\t{self.path}\t{self.line}\t{self.code}"


def parse(text: str) -> list[Row]:
    rows = []
    for number, line in enumerate(text.splitlines(), 1):
        if not line.strip() or line.startswith("#"):
            continue
        parts = line.split("\t", 3)
        if len(parts) != 4 or not parts[2].isdigit():
            raise SystemExit(f"main-thread-ratchet: {RATCHET_PATH}:{number}: want rule<TAB>path<TAB>line<TAB>code")
        rows.append(Row(parts[0], parts[1], int(parts[2]), parts[3]))
    return rows


def render(rows: list[Row]) -> str:
    order = {rule: i for i, rule in enumerate(RULES)}
    rows = sorted(rows, key=lambda r: (order.get(r.rule, len(order)), r.rule, r.path, r.line, r.code))
    return HEADER + "".join(row.tsv() + "\n" for row in rows)


def git(repo: Path, *args: str, check: bool = True) -> subprocess.CompletedProcess:
    return subprocess.run(["git", "-C", str(repo), *args], text=True, capture_output=True, check=check)


def hits(repo: Path, rev: str) -> list[Row]:
    guardrails = load_guardrails()
    found = guardrails.tree_hits(repo, rev, list(RULES))
    return [Row(rule, hit.path, hit.number, hit.text) for rule in RULES for hit in found.get(rule, [])]


def match(found: list[Row], ratchet: list[Row]) -> tuple[list[Row], list[Row]]:
    """(hits no row holds, rows no hit uses). Exact rule+path+code first, then rule+code for a moved file."""
    left = collections.defaultdict(list)
    for row in ratchet:
        left[(row.rule, row.path, row.code)].append(row)
    unmatched = []
    for hit in found:
        bucket = left.get((hit.rule, hit.path, hit.code))
        if bucket:
            bucket.pop()
        else:
            unmatched.append(hit)
    spare = collections.defaultdict(list)
    for (rule, _path, code), rows in left.items():
        spare[(rule, code)].extend(rows)
    new = []
    for hit in unmatched:
        bucket = spare.get((hit.rule, hit.code))
        if bucket:
            bucket.pop()
        else:
            new.append(hit)
    stale = [row for rows in spare.values() for row in rows]
    return new, stale


def rule_text(rule_id: str) -> dict[str, str]:
    guardrails = load_guardrails()
    for rule in guardrails.RULES:
        if rule.id == rule_id:
            return {"title": rule.title, "why": rule.why, "fix": rule.fix, "escape": rule.escape or ""}
    return {"title": rule_id, "why": "", "fix": "", "escape": ""}


def annotation(value: str) -> str:
    return value.replace("%", "%25").replace("\r", "%0D").replace("\n", "%0A")


def read_ratchet(repo: Path, rev: str | None) -> list[Row] | None:
    """The ratchet's rows in the working tree (REV None) or at REV; None when it has none."""
    if rev is None:
        path = repo / RATCHET_PATH
        return parse(path.read_text()) if path.exists() else None
    shown = git(repo, "show", f"{rev}:{RATCHET_PATH}", check=False)
    return parse(shown.stdout) if shown.returncode == 0 else None


def check(repo: Path, rev: str, base_rev: str | None, out=sys.stdout) -> int:
    ratchet = read_ratchet(repo, None)
    if ratchet is None:
        print(f"red: {RATCHET_PATH}: missing (run `main-thread-ratchet.py update`)", file=out)
        return 1
    found = hits(repo, rev)
    new, stale = match(found, ratchet)
    failed = False
    texts: dict[str, dict[str, str]] = {}
    for hit in new:
        text = texts.setdefault(hit.rule, rule_text(hit.rule))
        failed = True
        print(f"red: {hit.rule}: {hit.path}: {hit.code}", file=out)
        print(f"  {hit.path}:{hit.line}: {hit.code[:200]}", file=out)
        print(f"  {hit.rule}: {text['title']}", file=out)
        print(f"  why: {text['why']}", file=out)
        print(f"  do instead: {text['fix']}", file=out)
        if text["escape"]:
            print(f"  only if it truly is not per item: {text['escape']} (a reviewer reads the reason)", file=out)
        print(f"::error file={hit.path},line={hit.line},title=main-thread ratchet: {hit.rule}::"
              f"{annotation(text['title'] + '. Do instead: ' + text['fix'])}", file=out)
    if base_rev:
        base = read_ratchet(repo, base_rev)
        if base is not None:
            had = collections.Counter(row.rule for row in base)
            has = collections.Counter(row.rule for row in ratchet)
            for rule in sorted(set(has) | set(had)):
                if has[rule] > had[rule]:
                    failed = True
                    print(f"red: {RATCHET_PATH}: {rule} grew from {had[rule]} to {has[rule]} rows over the base; "
                          "the ratchet only shrinks: fix the new hit (the check names the fix) instead of listing it",
                          file=out)
    for row in stale:
        print(f"::notice title=main-thread ratchet: stale row::{row.rule} {row.path}:{row.line} no longer hits; "
              f"run `python3 -I scripts/cmux-next/main-thread-ratchet.py update` to drop it", file=out)
    counts = collections.Counter(hit.rule for hit in found)
    summary = ", ".join(f"{rule} {counts[rule]}" for rule in RULES)
    print(f"main-thread-ratchet: {len(found)} hit(s) at {rev} ({summary}); {len(ratchet)} row(s), "
          f"{len(new)} new, {len(stale)} stale", file=out)
    if failed:
        print("main-thread-ratchet: main-thread work for a change must be proportional to what changed, never to the "
              "size of the session (plans/cmux-next/main-thread-scheduling.md 1.4)", file=out)
    return 1 if failed else 0


def update(repo: Path, rev: str) -> int:
    found = hits(repo, rev)
    old = read_ratchet(repo, None) or []
    target = repo / RATCHET_PATH
    target.parent.mkdir(parents=True, exist_ok=True)
    target.write_text(render(found))
    had = collections.Counter(row.rule for row in old)
    has = collections.Counter(row.rule for row in found)
    grew = [rule for rule in RULES if has[rule] > had[rule]] if old else []
    print(f"main-thread-ratchet: wrote {len(found)} row(s) to {RATCHET_PATH} (was {len(old)})")
    for rule in grew:
        print(f"main-thread-ratchet: warning: {rule} grew from {had[rule]} to {has[rule]}; CI refuses growth "
              "over the base")
    return 0


def inventory(repo: Path, rev: str) -> int:
    found = hits(repo, rev)
    by_rule = collections.defaultdict(lambda: collections.Counter())
    for hit in found:
        by_rule[hit.rule][hit.path] += 1
    for rule in RULES:
        files = by_rule.get(rule, collections.Counter())
        print(f"### `{rule}`: {sum(files.values())} hit(s) in {len(files)} file(s)\n")
        for path, count in sorted(files.items(), key=lambda item: (-item[1], item[0])):
            print(f"- `{path.replace('Packages/macOS/CmuxNext/Sources/', '')}`: {count}")
        print()
    return 0


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("command", choices=("check", "update", "inventory"))
    parser.add_argument("--repo")
    parser.add_argument("--rev", default="HEAD", help="the revision whose tree is scanned (default HEAD)")
    parser.add_argument("--base-rev", help="check: the ratchet may not grow per rule over this revision's")
    args = parser.parse_args(argv)
    repo = Path(args.repo or git(Path.cwd(), "rev-parse", "--show-toplevel").stdout.strip())
    if args.command == "check":
        return check(repo, args.rev, args.base_rev)
    if args.command == "update":
        return update(repo, args.rev)
    return inventory(repo, args.rev)


if __name__ == "__main__":
    sys.exit(main())
