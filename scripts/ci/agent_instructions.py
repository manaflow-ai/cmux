#!/usr/bin/env python3
"""Keep agent instruction files current, impersonal and small.

Every Claude, Codex, Cursor and Gemini session loads the auto-loaded instruction files (CLAUDE.md,
AGENTS.md, GEMINI.md at any depth, .cursor/rules/*) and every skill's frontmatter description, and
agents read plans/ pages as briefs. This check refuses the patterns that made those pages stale or
costly (2026-12-06, "Leo's side, updated 2026-10-03 ... read STATUS.md first ... If you find something
that isn't listed, add a line."):

- a per-person preamble at the start of a line ("Leo's side, ...") or an "if you find something that
  isn't listed, add a line" directive, which makes every session read and grow a page;
- a dated "updated YYYY-MM-DD" header in the first lines of an instruction file (git has the date;
  a dated header reads as current long after it is not);
- an auto-loaded file over its byte budget, or a skill description over 1024 characters (the Agent
  Skills limit);
- a relative link in an auto-loaded file that points at no file.

It reads only the files whose change routes it (SCOPE below), so a pull request is judged on files a
pull request of that kind can change. A file over budget today is listed in BASELINE with its size: it
may shrink, never grow. `--update-baseline` lowers those sizes after a file shrinks; it never adds a
file (a new over-budget file is trimmed, not recorded). For a focused audit of other documentation,
`--check-links PATH [PATH ...]` checks relative inline link targets on the named pages without
running the instruction rules or expanding their automatic CI scope.
"""
from __future__ import annotations

import argparse
import json
import os
import re
import subprocess
import sys
from pathlib import Path
from urllib.parse import unquote

ROOT_BUDGET = 8192  # bytes for the root instruction file
NESTED_BUDGET = 8192  # bytes for any other auto-loaded instruction file
DESCRIPTION_BUDGET = 1024  # characters, the Agent Skills frontmatter limit
HEADER_LINES = 12
BASELINE = "scripts/ci/agent-instructions-budget.json"
SCRIPT_NAME = "scripts/ci/agent_instructions.py"

AUTO_LOADED_NAMES = {"CLAUDE.md", "AGENTS.md", "GEMINI.md"}
# Pages the preamble rule reads besides the instruction files: briefs and plans agents are sent to.
BRIEF_PREFIXES = ("plans/",)
EXCLUDED_PREFIXES = ("legacy-skills/", "archive/")

PERSON_PREAMBLE = re.compile(
    r"^\s*(?:[#>*_-]+\s*)*[A-Z][\w-]+(?:'|’)s (?:side|notes|page|corner)\b[*_]*[,.:]"
)
GROW_DIRECTIVE = re.compile(
    r"(?i)if you (?:find|see|notice) (?:something|anything)[^.]*(?:isn't|is not|not) (?:listed|here)[^.]*\badd\b"
)
DATED_HEADER = re.compile(r"(?i)\b(?:last[ _-]?)?updated:?\s*(?:on\s+)?\d{4}-\d{2}-\d{2}")
MD_LINK = re.compile(r"\]\(\s*<?([^)\s#>]+)>?(?:#[^)\s]*)?(?:\s+\"[^\"]*\")?\s*\)")
CODE = re.compile(r"```.*?```|~~~.*?~~~|`[^`\n]*`", re.S)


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


def is_skill(path: str) -> bool:
    return path.startswith("skills/") and path.endswith("/SKILL.md")


def is_brief(path: str) -> bool:
    return path.startswith(BRIEF_PREFIXES) and path.endswith(".md")


def description_length(text: str) -> int:
    m = re.match(r"---\n(.*?)\n---", text, re.S)
    if not m:
        return 0
    d = re.search(r"^description:[ \t]*(.*?)(?=^[\w-]+:|\Z)", m.group(1), re.S | re.M)
    if not d:
        return 0
    value = re.sub(r"^[|>][-+]?\s*", "", d.group(1).strip())  # YAML block scalar indicator
    value = " ".join(value.split())
    if value[:1] in "\"'" and value[-1:] == value[:1]:
        value = value[1:-1]
    return len(value)


def header(text: str) -> list[tuple[int, str]]:
    lines = text.split("\n")
    start = 0
    if lines and lines[0] == "---":
        start = next((i + 1 for i in range(1, len(lines)) if lines[i] == "---"), 0)
    return [(i + 1, lines[i]) for i in range(start, min(len(lines), start + HEADER_LINES))]


def dead_links(root: Path, path: str, text: str) -> list[str]:
    out = []
    for target in MD_LINK.findall(CODE.sub("", text)):
        if re.match(r"^[a-z][a-z0-9+.-]*:", target) or target.startswith("/"):
            continue  # URLs and tool schemes such as Cursor's mdc:
        rel = os.path.normpath(Path(path).parent / unquote(target))
        if not rel.startswith("..") and not (root / rel).exists():
            out.append(target)
    return out


def check_link_pages(root: Path, paths: list[str]) -> list[str]:
    """Audit explicitly selected pages using the existing relative-link check."""
    problems: list[str] = []
    root = root.resolve()
    for raw in paths:
        path = Path(raw)
        if path.is_absolute() or ".." in path.parts:
            problems.append(f"{raw}: expected a repository-relative path")
            continue
        try:
            (root / path).resolve().relative_to(root)
            text = read(root, path.as_posix())
        except (ValueError, OSError, RuntimeError):
            text = None
        if text is None:
            problems.append(f"{raw}: cannot read a repository file")
            continue
        for target in dead_links(root, path.as_posix(), text):
            problems.append(f"{raw}: link to {target} points at no file")
    return problems


def check(root: Path, baseline: dict[str, int], briefs: bool = True) -> tuple[list[str], dict[str, int]]:
    problems: list[str] = []
    sizes: dict[str, int] = {}
    files = [p for p in tracked_files(root) if not excluded(p)]
    for path in files:
        auto, skill, brief = is_auto_loaded(path), is_skill(path), briefs and is_brief(path)
        if not (auto or skill or brief):
            continue
        text = read(root, path)
        if text is None:
            continue
        for n, line in enumerate(text.split("\n"), 1):
            if PERSON_PREAMBLE.search(line):
                problems.append(f"{path}:{n}: per-person preamble; state the rule for everyone, without an owner or date")
            if GROW_DIRECTIVE.search(line):
                problems.append(f"{path}:{n}: 'add a line when something is missing' directive; agents should not read and grow a page every task")
        if auto or skill:
            for n, line in header(text):
                if DATED_HEADER.search(line):
                    problems.append(f"{path}:{n}: dated 'updated YYYY-MM-DD' header; git log has the date")
        if skill and (length := description_length(text)) > DESCRIPTION_BUDGET:
            problems.append(f"{path}: description is {length} characters, over the {DESCRIPTION_BUDGET} limit (it loads in every session)")
        if not auto:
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
        for target in dead_links(root, path, text):
            problems.append(f"{path}: link to {target} points at no file")
    return problems, sizes


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--root", default=str(Path(__file__).resolve().parents[2]))
    parser.add_argument("--instructions-only", action="store_true",
                        help="skip the plans/ pages: for a pull request run that plans/ changes do not start")
    parser.add_argument("--update-baseline", action="store_true", help="lower recorded sizes to today's; never adds a file")
    parser.add_argument("--check-links", nargs="+", metavar="PATH",
                        help="check relative inline link targets on explicitly named repository pages only")
    args = parser.parse_args()
    root = Path(args.root)
    if args.check_links:
        if args.instructions_only or args.update_baseline:
            parser.error("--check-links cannot be combined with --instructions-only or --update-baseline")
        problems = check_link_pages(root, args.check_links)
        for problem in problems:
            print(f"FAIL: {problem}", file=sys.stderr)
        if problems:
            return 1
        print(f"OK: checked relative link targets on {len(args.check_links)} page(s).")
        return 0
    baseline_path = root / BASELINE
    baseline = json.loads(baseline_path.read_text()) if baseline_path.is_file() else {}
    problems, sizes = check(root, baseline, briefs=not args.instructions_only)
    if args.update_baseline:
        kept = {p: min(sizes[p], s) for p, s in sorted(baseline.items()) if p in sizes}
        baseline_path.write_text(json.dumps(kept, indent=2) + "\n")
        print(f"wrote {BASELINE} ({len(kept)} files over budget)")
    for p in problems:
        print(f"FAIL: {p}", file=sys.stderr)
    if problems:
        print(f"{len(problems)} problem(s). See {SCRIPT_NAME} for why each rule exists.", file=sys.stderr)
        return 1
    print("OK: agent instruction files are impersonal, undated and within budget.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
