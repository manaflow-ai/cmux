#!/usr/bin/env python3
"""Keep agent instruction files current, impersonal and small.

Every Claude, Codex, Cursor and Gemini session loads the auto-loaded instruction files
(CLAUDE.md, AGENTS.md, GEMINI.md at any depth, .cursor/rules/*) and every skill's frontmatter
description. Agents also read the pages those files link to before they work. This check refuses
the patterns that made those pages stale or costly (2026-12-06):

- per-person preambles at the start of a line ("Leo's side, updated 2026-10-03.") in any tracked
  Markdown page, and "if you find something that isn't listed, add a line" directives that make
  every session read and write a page;
- dated "updated YYYY-MM-DD" headers in the first lines of an instruction page (git has the date;
  a dated header reads as current long after it is not);
- an auto-loaded file over its byte budget, or a skill description over 1024 characters (the
  Agent Skills limit);
- a relative Markdown link in an auto-loaded file that points at no file.

A file over budget today is listed in scripts/ci/agent-instructions-budget.json with its current
size: it may shrink, never grow. `--update-baseline` rewrites that list after a file shrinks.
"""
from __future__ import annotations

import argparse
import json
import os
import re
import subprocess
import sys
from pathlib import Path

ROOT_BUDGET = 8192  # bytes for the root AGENTS.md (CLAUDE.md is a symlink to it)
NESTED_BUDGET = 8192  # bytes for any other auto-loaded instruction file
DESCRIPTION_BUDGET = 1024  # characters, the Agent Skills frontmatter limit
HEADER_LINES = 12

EXCLUDED_PREFIXES = (
    "legacy-skills/",
    "docs/rfd/",
    "docs/private/",
    "archive/",
    "research/",
)
AUTO_LOADED_NAMES = {"CLAUDE.md", "AGENTS.md", "GEMINI.md"}

PERSON_PREAMBLE = re.compile(r"^\s*(?:[>*_-]\s*)*[A-Z][\w-]+(?:'|’)s (?:side|notes|page|corner)\b[,.:]")
GROW_DIRECTIVE = re.compile(
    r"(?i)if you (?:find|see|notice) (?:something|anything)[^.]*(?:isn't|is not|not) (?:listed|here)[^.]*\badd\b"
)
DATED_HEADER = re.compile(r"(?i)\b(?:last[ _-]?)?updated:?\s*(?:on\s+)?\d{4}-\d{2}-\d{2}")
MD_LINK = re.compile(r"\]\(([^)\s#]+)(?:#[^)]*)?\)")


def tracked_files(root: Path) -> list[str]:
    out = subprocess.run(["git", "-C", str(root), "ls-files", "-z"], check=True, capture_output=True).stdout
    return [p for p in out.decode().split("\0") if p]


def excluded(path: str) -> bool:
    return path.startswith(EXCLUDED_PREFIXES) or "/fixtures/" in path or "/testdata/" in path


def read(root: Path, path: str) -> str | None:
    full = root / path
    if full.is_symlink() or not full.is_file():
        return None
    return full.read_text(errors="replace")


def is_auto_loaded(path: str) -> bool:
    name = path.rsplit("/", 1)[-1]
    return name in AUTO_LOADED_NAMES or path.startswith(".cursor/rules/") or path == ".github/copilot-instructions.md"


def frontmatter(text: str) -> str:
    m = re.match(r"---\n(.*?)\n---", text, re.S)
    return m.group(1) if m else ""


def description_length(text: str) -> int:
    fm = frontmatter(text)
    m = re.search(r"^description:\s*(.*?)(?=^\w[\w-]*:|\Z)", fm, re.S | re.M)
    if not m:
        return 0
    value = " ".join(m.group(1).split()).strip()
    if value[:1] in "\"'" and value[-1:] == value[:1]:
        value = value[1:-1]
    return len(value)


def linked_pages(root: Path, path: str, text: str) -> set[str]:
    pages = set()
    base = Path(path).parent
    for target in MD_LINK.findall(text):
        if "://" in target or target.startswith(("mailto:", "/")) or not target.endswith(".md"):
            continue
        rel = os.path.normpath(base / target)
        if not rel.startswith(".."):
            pages.add(rel)
    return pages


def header(text: str) -> list[tuple[int, str]]:
    lines = text.split("\n")
    start = 0
    if lines and lines[0] == "---":
        for i in range(1, len(lines)):
            if lines[i] == "---":
                start = i + 1
                break
    return [(i + 1, lines[i]) for i in range(start, min(len(lines), start + HEADER_LINES))]


def check(root: Path, baseline: dict[str, int]) -> tuple[list[str], dict[str, int]]:
    problems: list[str] = []
    sizes: dict[str, int] = {}
    files = [p for p in tracked_files(root) if not excluded(p)]
    tracked = set(files)
    auto = [p for p in files if is_auto_loaded(p)]
    skills = [p for p in files if p.startswith("skills/") and p.endswith("/SKILL.md")]

    instruction_pages = set(auto) | set(skills)
    for path in auto:
        text = read(root, path)
        if text is not None and "/" not in path:
            instruction_pages |= {p for p in linked_pages(root, path, text) if p in tracked}

    for path in files:
        if not path.endswith((".md", ".mdc")):
            continue
        text = read(root, path)
        if text is None:
            continue
        for n, line in enumerate(text.split("\n"), 1):
            if PERSON_PREAMBLE.search(line):
                problems.append(f"{path}:{n}: per-person preamble; state the rule for everyone, without an owner or date")
            if GROW_DIRECTIVE.search(line):
                problems.append(f"{path}:{n}: 'add a line when something is missing' directive; agents should not read and grow a page every task")

    for path in sorted(instruction_pages):
        text = read(root, path)
        if text is None:
            continue
        for n, line in header(text):
            if DATED_HEADER.search(line):
                problems.append(f"{path}:{n}: dated 'updated YYYY-MM-DD' header in an instruction page; git log has the date")

    for path in auto:
        text = read(root, path)
        if text is None:
            continue
        size = len(text.encode())
        budget = ROOT_BUDGET if "/" not in path else NESTED_BUDGET
        if size > budget:
            sizes[path] = size
            allowed = baseline.get(path)
            if allowed is None:
                problems.append(f"{path}: {size} bytes, over the {budget}-byte budget for an auto-loaded instruction file")
            elif size > allowed:
                problems.append(f"{path}: {size} bytes, grew past its recorded {allowed} bytes (budget {budget}); it may only shrink")
        for target in MD_LINK.findall(text):
            if re.match(r"^[a-z][a-z0-9+.-]*:", target) or target.startswith(("/", "<")):
                continue  # URLs and tool schemes such as Cursor's mdc:
            rel = os.path.normpath(Path(path).parent / target)
            if not rel.startswith("..") and not (root / rel).exists():
                problems.append(f"{path}: link to {target} points at no file")

    for path in skills:
        text = read(root, path)
        if text is None:
            continue
        length = description_length(text)
        if length > DESCRIPTION_BUDGET:
            problems.append(f"{path}: description is {length} characters, over the {DESCRIPTION_BUDGET} limit (it loads in every session)")

    return problems, sizes


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--root", default=str(Path(__file__).resolve().parents[2]))
    parser.add_argument("--baseline", default="scripts/ci/agent-instructions-budget.json")
    parser.add_argument("--update-baseline", action="store_true", help="record today's over-budget sizes (never raises one)")
    args = parser.parse_args()
    root = Path(args.root)
    baseline_path = root / args.baseline
    baseline = json.loads(baseline_path.read_text()) if baseline_path.is_file() else {}
    problems, sizes = check(root, baseline)
    if args.update_baseline:
        kept = {p: min(s, baseline.get(p, s)) for p, s in sorted(sizes.items())}
        baseline_path.write_text(json.dumps(kept, indent=2) + "\n")
        print(f"wrote {baseline_path} ({len(kept)} files over budget)")
        problems = [p for p in problems if "over the" not in p or "description" in p]
    for p in problems:
        print(f"FAIL: {p}", file=sys.stderr)
    if problems:
        print(f"{len(problems)} problem(s). See scripts/ci/agent_instructions.py for why each rule exists.", file=sys.stderr)
        return 1
    print("OK: agent instruction files are impersonal, undated and within budget.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
