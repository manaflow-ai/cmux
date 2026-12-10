#!/usr/bin/env python3
"""Fails a change that adds code inside, or new calls into, a superseded path (docs/superseded.toml).

Leo, 2026-12-04: "we've already done tons of r&d on that stuff. we can't be having old nonsense use old
nonsense paths". Move to Cloud still ran the 10-11 transfer path (a whole-folder scan and copy before the
machine) while AutoCloud's 11-24 runtime (projected folders, fast start, spare claim) existed, and nothing
said so. The registry names each old path, what replaced it and since when; this check reads the change's
added lines and, for each one that lands in an old path or calls into one, prints the replacement to use.

A change that has to touch an old path anyway (a fix while the move to the new one lands, a deletion's
last step) names the entry: a line `superseded-ok: ID <why>` anywhere in the change's added lines (a
comment beside the code is enough), in a commit message of the pull request, or in its description
(the BODY environment variable, when the calling step has one). Removed lines never count: deleting an
old path always passes.

    superseded_paths.py [--root DIR] [--base REV] [--head REV] [--registry PATH]
    superseded_paths.py --validate      # the registry's own shape, and that each `new` path exists

With no --base it reads HEAD^1..HEAD when HEAD is a merge commit (CI runs on the pull request's merge
commit) and checks nothing on a one-parent commit (the push tier's landed tip). Standard library only.
"""

from __future__ import annotations

import argparse
import fnmatch
import os
import re
import subprocess
import sys
import tomllib
from dataclasses import dataclass, field
from pathlib import Path

REGISTRY = "docs/superseded.toml"
CHECKER = "scripts/ci/superseded_paths.py"
TESTS = "tests/test_superseded_paths.py"
ACK = re.compile(r"superseded-ok:\s*([A-Za-z0-9][A-Za-z0-9._-]*)")
REQUIRED = ("id", "since", "old", "new", "new_paths", "why")
# A call site is code, not prose: a line that is only a comment or doc comment names the path, it does not
# use it. Lines inside an old path count whatever they are (new comments there are new investment too).
COMMENT = re.compile(r"^\s*(//|#|\*|/\*|--|<!--)")
# Tests that pin an old path's behavior while it is removed are not new uses of it.
TEST_FILE = re.compile(
    r"(^|/)([Tt]ests?/|(tests?|[^/]*_tests?)\.(rs|py|swift|ts)$|[^/]*Tests?\.swift$|[^/]*\.test\.ts$)"
)


@dataclass
class Entry:
    id: str
    since: str
    old: str
    new: str
    new_paths: list[str]
    why: str
    paths: list[str] = field(default_factory=list)
    symbols: list[re.Pattern[str]] = field(default_factory=list)
    exempt: list[str] = field(default_factory=list)
    leo: str = ""

    def owns(self, path: str) -> bool:
        return any(fnmatch.fnmatchcase(path, glob) for glob in self.paths)

    def exempts(self, path: str) -> bool:
        return any(fnmatch.fnmatchcase(path, glob) for glob in self.exempt)


@dataclass
class Hit:
    entry: Entry
    path: str
    line: int
    text: str
    kind: str  # "inside" or "call"


def load(registry: Path) -> list[Entry]:
    raw = tomllib.loads(registry.read_text(encoding="utf-8"))
    entries = []
    seen = set()
    for index, item in enumerate(raw.get("entry", [])):
        missing = [key for key in REQUIRED if not item.get(key)]
        if missing:
            raise ValueError(f"{registry}: entry {index + 1} lacks {', '.join(missing)}")
        if item["id"] in seen:
            raise ValueError(f"{registry}: id {item['id']} is listed twice")
        seen.add(item["id"])
        if not re.fullmatch(r"\d{4}-\d{2}-\d{2}", item["since"]):
            raise ValueError(f"{registry}: {item['id']}: since {item['since']!r} is not YYYY-MM-DD")
        if not item.get("paths") and not item.get("symbols"):
            raise ValueError(f"{registry}: {item['id']}: names neither paths nor symbols, so nothing is checked")
        try:
            symbols = [re.compile(pattern) for pattern in item.get("symbols", [])]
        except re.error as error:
            raise ValueError(f"{registry}: {item['id']}: bad symbol pattern: {error}") from error
        entries.append(
            Entry(
                id=item["id"],
                since=item["since"],
                old=item["old"].strip(),
                new=item["new"].strip(),
                new_paths=list(item["new_paths"]),
                why=item["why"].strip(),
                paths=list(item.get("paths", [])),
                symbols=symbols,
                exempt=list(item.get("exempt", [])),
                leo=item.get("leo", "").strip(),
            )
        )
    return entries


def git(root: Path, *args: str) -> str:
    return subprocess.run(
        ["git", "-C", str(root), *args], check=True, capture_output=True, text=True, errors="replace"
    ).stdout


def added_lines(diff: str) -> list[tuple[str, int, str]]:
    """(path, line number in the new file, text) of every added line of a unified diff with --unified=0."""
    out = []
    path = None
    number = 0
    for raw in diff.splitlines():
        if raw.startswith("+++ "):
            target = raw[4:]
            path = None if target == "/dev/null" else target[2:] if target.startswith("b/") else target
            continue
        if raw.startswith("@@"):
            match = re.match(r"@@ -\S+ \+(\d+)(?:,\d+)? @@", raw)
            number = int(match.group(1)) if match else 0
            continue
        if path is None or raw.startswith(("--- ", "diff ", "index ")):
            continue
        if raw.startswith("+"):
            out.append((path, number, raw[1:]))
            number += 1
    return out


def find_hits(entries: list[Entry], lines: list[tuple[str, int, str]]) -> list[Hit]:
    hits = []
    for path, number, text in lines:
        if path in (REGISTRY, CHECKER, TESTS):
            continue
        for entry in entries:
            if entry.exempts(path):
                continue
            if entry.owns(path):
                if not TEST_FILE.search(path) and text.strip():
                    hits.append(Hit(entry, path, number, text, "inside"))
                continue
            if COMMENT.match(text) or TEST_FILE.search(path):
                continue
            if any(symbol.search(text) for symbol in entry.symbols):
                hits.append(Hit(entry, path, number, text, "call"))
    return hits


def acknowledged(lines: list[tuple[str, int, str]], messages: str, body: str) -> set[str]:
    named = set()
    for _, _, text in lines:
        named.update(ACK.findall(text))
    named.update(ACK.findall(messages))
    named.update(ACK.findall(body))
    return named


def report(hits: list[Hit], named: set[str]) -> int:
    failing = [hit for hit in hits if hit.entry.id not in named]
    passed = sorted({hit.entry.id for hit in hits if hit.entry.id in named})
    for entry_id in passed:
        print(f"superseded-paths: {entry_id}: touched and named (superseded-ok), so it passes")
    if not failing:
        print(f"superseded-paths: ok ({len(hits)} touch(es) of superseded paths, all named)" if hits else "superseded-paths: ok")
        return 0
    by_entry: dict[str, list[Hit]] = {}
    for hit in failing:
        by_entry.setdefault(hit.entry.id, []).append(hit)
    for entry_id, entry_hits in by_entry.items():
        entry = entry_hits[0].entry
        print(f"::error::superseded path {entry_id}: this change adds code to an old path; use the replacement")
        print(f"\n{entry_id} (superseded {entry.since})")
        print(f"  old: {entry.old}")
        print(f"  use: {entry.new}")
        for path in entry.new_paths:
            print(f"       {path}")
        print(f"  why: {entry.why}")
        if entry.leo:
            print(f"  Leo: {entry.leo}")
        for hit in entry_hits[:20]:
            what = "new code inside" if hit.kind == "inside" else "new call into"
            print(f"  {hit.path}:{hit.line}: {what}: {hit.text.strip()[:160]}")
        if len(entry_hits) > 20:
            print(f"  ... and {len(entry_hits) - 20} more lines")
        print(
            f"  If this change must touch it anyway (a fix while the move lands, a removal's last step), add a line\n"
            f"  `superseded-ok: {entry_id} <why>` beside the code, in a commit message or in the PR description."
        )
    return 1


def validate(root: Path, entries: list[Entry]) -> int:
    status = 0
    for entry in entries:
        for path in entry.new_paths:
            if not (root / path).exists():
                print(f"::error::{REGISTRY}: {entry.id}: its replacement {path} does not exist; name where it lives now")
                status = 1
        for glob in entry.paths:
            if not any(root.glob(glob)):
                print(f"superseded-paths: {entry.id}: old path {glob} is gone (deleted: the entry can be retired)")
    if status == 0:
        print(f"superseded-paths: registry ok ({len(entries)} entries)")
    return status


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--root", default=".")
    parser.add_argument("--base", default=None, help="default: HEAD^1 when HEAD is a merge commit, else nothing to check")
    parser.add_argument("--head", default="HEAD")
    parser.add_argument("--registry", default=REGISTRY)
    parser.add_argument("--validate", action="store_true")
    args = parser.parse_args(argv)
    root = Path(args.root).resolve()
    try:
        entries = load(root / args.registry)
    except (OSError, ValueError, tomllib.TOMLDecodeError) as error:
        print(f"::error::superseded-paths: {error}")
        return 1
    if args.validate:
        return validate(root, entries)
    if args.base is None:
        # CI runs on a pull request's merge commit, whose second parent is its head. A commit with one parent is
        # the push tier's landed tip: its pull request was already judged with its description, which a squash
        # commit may not carry, so a second verdict here could only be a false red.
        if subprocess.run(["git", "-C", str(root), "rev-parse", "-q", "--verify", f"{args.head}^2"],
                          capture_output=True).returncode != 0:
            print("superseded-paths: not a pull request merge commit; its pull request was checked")
            return 0
        args.base = f"{args.head}^1"
    diff = git(root, "diff", "--no-color", "--no-renames", "--unified=0", args.base, args.head)
    lines = added_lines(diff)
    messages = ""
    # The pull request's own commits, when the merge commit's second parent is fetched; a shallow checkout
    # that lacks them still reads the diff and the description.
    try:
        messages = git(root, "log", "--format=%B", f"{args.base}..{args.head}^2")
    except subprocess.CalledProcessError:
        pass
    named = acknowledged(lines, messages, os.environ.get("BODY", ""))
    return report(find_hits(entries, lines), named)


if __name__ == "__main__":
    sys.exit(main())
