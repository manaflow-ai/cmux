#!/usr/bin/env python3
"""Fail when a workflow job's `runs-on` names a literal Linux runner label outside a fork-only branch.

Leo, 2026-11-19: "why are there even 20,000? What are the 20,000 [jobs] doing?" At 20:12Z
28,318 cmux jobs were queued, and 1,822 of the 2,284 jobs queued since 19:40Z targeted labels
no runner served, because their workflows hardcoded `blacksmith-*-ubuntu-*` / `ubuntu-*` labels.
Same-repository Linux jobs ask for cmux-linux with the size and traits they require.

Allowed: a literal inside an `||` alternative whose `&&` chain is fork-only, at that level or an
enclosing one: `github.repository_owner != 'manaflow-ai'` (a fork repository, which has no
variables) or `head.repo.full_name != github.repository` / `head.repo.fork` (a fork pull request,
which gets no variables either). Everything else is a hit, apart from the exact legacy exceptions below.

Reads `runs-on` as a string, a list, or a mapping's labels, with `${{ matrix.KEY }}` expanded to
each value the matrix gives it (tests/workflow_jobs.py).

Usage: check_runs_on_pools.py [WORKFLOW_DIR_OR_FILE ...]   (default: .github/workflows)
       --count prints hits per file and always exits 0.
"""

from __future__ import annotations

import re
import sys
from collections import Counter
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
if str(ROOT / "tests") not in sys.path:
    sys.path.append(str(ROOT / "tests"))
if str(Path(__file__).resolve().parent) not in sys.path:
    sys.path.insert(0, str(Path(__file__).resolve().parent))
import gh_expressions  # noqa: E402  (finds each ${{ }}: a regex cuts at a }} in a string)

LINUX_LABEL = re.compile(r"^(?:blacksmith-[\w.-]*ubuntu[\w.-]*|ubuntu-[\w.-]+)$")
STRING = re.compile(r"'(?:[^']|'')*'")
EXPRESSION = gh_expressions.EXPRESSION
FORK_ONLY = re.compile(
    r"repository_owner\s*!=\s*'manaflow-ai'"
    r"|github\.repository\s*!=\s*'manaflow-ai/cmux'"
    r"|head\.repo\.full_name\s*!=\s*github\.repository"
    r"|github\.repository\s*!=\s*github\.event\.pull_request\.head\.repo\.full_name"
    r"|(?<!!)github\.event\.pull_request\.head\.repo\.fork(?!\s*(?:==\s*false|!=\s*true))"
)

# Only the exact existing fallback is grandfathered. Editing language-boundaries.yml needs approval.
EXCEPTIONS = {
    ("language-boundaries.yml", "language-boundaries", "blacksmith-4vcpu-ubuntu-2404"),
}
# The size and failover guards still use these marks. They cannot authorize a new vendor label.
EPHEMERAL_MARK = re.compile(r"#.*\b(?:ephemeral-required|owned-pool-unfit|frozen-label):")
HOSTED_MARK = re.compile(r"#.*\bgithub-hosted-required:")
# `# ephemeral-required: why` alone (not owned-pool-unfit / frozen-label) admits a GitHub-hosted one-job label: #68244
# retired the Blacksmith one-job labels, and #69303 put root / fresh-host jobs on hosted macos-15 / macos-26 /
# ubuntu-24.04 (.github/live-runner-labels.txt). The one mark every hosted-label guard reads
# (check_no_hosted_runs_on.py, tests/test_ci_no_github_hosted_macos.py ONE_JOB_MAC).
ONE_JOB_MARK = re.compile(r"\s#\s+ephemeral-required:\s*\S")
HOSTED_ONE_JOB = re.compile(r"^(?:ubuntu|macos)-[\w.-]+$")
JOB_HEADER = re.compile(r"^  ([A-Za-z_][\w-]*):\s*(?:#.*)?$")
RUNS_ON_LINE = re.compile(r"^    runs-on:")


def marked_jobs(text: str, mark: re.Pattern[str]) -> set[str]:
    """Job ids whose `runs-on:` line carries MARK's comment."""
    found, job = set(), ""
    for line in text.splitlines():
        if header := JOB_HEADER.match(line):
            job = header.group(1)
        elif job and RUNS_ON_LINE.match(line) and mark.search(line):
            found.add(job)
    return found


COMPARISON = re.compile(r"(?:==|!=)\s*$")
COMPARED = re.compile(r"^\s*(?:==|!=)")


def is_comparison_operand(body: str, start: int, end: int) -> bool:
    """`vars.X == 'ubuntu-24.04'` compares against a label; it does not pick one."""
    return bool(COMPARISON.search(_blank_strings(body[:start])) or COMPARED.match(body[end:]))


def _blank_strings(text: str) -> str:
    return STRING.sub(lambda m: "'" + " " * (len(m.group()) - 2) + "'", text)


def _depths(text: str) -> list[int]:
    """Paren depth at each character, strings blanked so a ( in a literal does not count."""
    plain, depth, out = _blank_strings(text), 0, []
    for ch in plain:
        if ch == ")":
            depth -= 1
        out.append(depth)
        if ch == "(":
            depth += 1
    return out


def _alternative(text: str, depths: list[int], pos: int, start: int, end: int, level: int) -> tuple[int, int]:
    """Bounds of the `||` alternative at `level` within [start, end) that holds `pos`."""
    plain = _blank_strings(text)
    cuts = [i for i in range(start, end - 1) if plain[i:i + 2] == "||" and depths[i] == level]
    lo, hi = start, end
    for cut in cuts:
        if cut < pos:
            lo = cut + 2
        elif hi == end:
            hi = cut
    return lo, hi


def literal_is_fork_only(expression: str, pos: int) -> bool:
    """Whether the string literal at `pos` sits in an alternative some enclosing level gates to forks."""
    depths = _depths(expression)
    plain = _blank_strings(expression)
    level = depths[pos]
    while True:
        # The group at `level` around pos: back to the unmatched (, forward to its ).
        start = 0
        for i in range(pos, -1, -1):
            if plain[i] == "(" and depths[i] == level - 1:
                start = i + 1
                break
        end = len(expression)
        for i in range(pos, len(expression)):
            if plain[i] == ")" and depths[i] == level - 1:
                end = i
                break
        lo, hi = _alternative(expression, depths, pos, start, end, level)
        own = "".join(ch if depths[lo + i] == level else " " for i, ch in enumerate(expression[lo:hi]))
        if FORK_ONLY.search(own):
            return True
        if level == 0:
            return False
        pos, level = start - 1, level - 1


def literal_labels(text: str) -> list[str]:
    """Literal Linux labels in one runs-on value that run outside a fork-only branch."""
    found = []
    spans = [(m.start(), m.end(), m.group(1)) for m in EXPRESSION.finditer(text)]
    outside, at = [], 0
    for start, end, body in spans:
        outside.append(text[at:start])
        at = end
        for m in STRING.finditer(body):
            value = m.group()[1:-1].replace("''", "'")
            if (LINUX_LABEL.match(value) and not is_comparison_operand(body, m.start(), m.end())
                    and not literal_is_fork_only(body, m.start())):
                found.append(value)
    outside.append(text[at:])
    for chunk in outside:
        found += [word for word in re.split(r"[\s,\[\]\"']+", chunk) if LINUX_LABEL.match(word)]
    return found


def job_hits(job: dict) -> list[str]:
    import workflow_jobs  # noqa: PLC0415  (needs PyYAML; tests/ on sys.path)

    hits: list[str] = []
    for item in workflow_jobs.runs_on_items(job):
        if not isinstance(item, str):
            continue
        cells = workflow_jobs.expand_matrix(job, item.strip()) or [item]
        for cell in cells:
            for label in literal_labels(cell):
                if label not in hits:
                    hits.append(label)
    return hits


def workflow_files(args: list[str]) -> list[Path]:
    paths = [Path(a) for a in args] or [ROOT / ".github" / "workflows"]
    files: list[Path] = []
    for path in paths:
        files += sorted([*path.glob("*.yml"), *path.glob("*.yaml")]) if path.is_dir() else [path]
    return files


def hits(files: list[Path]) -> list[tuple[str, str, list[str]]]:
    import yaml  # noqa: PLC0415

    found = []
    for path in files:
        text = path.read_text(encoding="utf-8")
        doc = yaml.load(text, Loader=yaml.BaseLoader) or {}
        jobs = doc.get("jobs") if isinstance(doc, dict) else None
        hosted = marked_jobs(text, HOSTED_MARK)
        one_job = marked_jobs(text, ONE_JOB_MARK)
        for job_id, job in (jobs or {}).items():
            if not isinstance(job, dict):
                continue
            labels = [label for label in job_hits(job)
                      if (path.name, job_id, label) not in EXCEPTIONS
                      and not (job_id in hosted and label.startswith("ubuntu-"))
                      # Existing one-job exception pending #80971. A comment alone cannot admit a vendor label.
                      and not (job_id in one_job and (path.name, job_id, label) ==
                               ("machine-vault-e2e.yml", "machine_join", "blacksmith-16vcpu-ubuntu-2404"))
                      and not (job_id in one_job and HOSTED_ONE_JOB.match(label))]
            if labels:
                found.append((path.name, job_id, labels))
    return found


def main(argv: list[str]) -> int:
    count = "--count" in argv
    args = [a for a in argv if a != "--count"]
    found = hits(workflow_files(args))
    if count:
        per_file = Counter(name for name, _, _ in found)
        for name, n in sorted(per_file.items()):
            print(f"{n:4d} {name}")
        print(f"{len(found):4d} jobs in {len(per_file)} files")
        return 0
    for name, job_id, labels in found:
        print(f"{name} {job_id}: runs-on names {', '.join(labels)} outside a fork-only branch. "
              "Use cmux-linux with the required size and traits for ordinary Linux jobs.")
    return 1 if found else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
