#!/usr/bin/env python3
"""Measure scripts run on macOS's /bin/bash 3.2, where `set -u` treats an empty array as unset: expanding one as
"${name[*]}" or "${name[@]}" aborts the script ("name[*]: unbound variable"). Linux's bash 4.4+ allows it, so a test
on a Linux runner never sees the abort (launch-premain.sh's root_check, 2026-11-18: every root command allowed left
`refused` empty and both row F settle=1 steps exited 1 before measuring).

This flags, in every scripts/measure/*.sh that sets -u, an array that starts empty (`name=()`) and is expanded bare.
It reads every .github/workflows/*.yml `run:` block that sets -u the same way: a Mac runner whose shell is /bin/bash
runs those blocks under 3.2 too (chat-move-nightly-readback.yml, run 46202356003: "args[@]: unbound variable" when a
push run passed no build; cloud-mvp-nightly-readback.yml, run 46166264543, the day before), and a job's runs-on can
move to a Mac later, so every block is checked.
Guard such an expansion with a default ("${name[*]:-}", "${name[*]-}"), the `+` form ("${name[@]+"${name[@]}"}"),
or a length check earlier on the same line (`((${#name[@]})) && cmd "${name[@]}"`).

    python3 scripts/measure/tests/empty-array-bash32.test.py
"""
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
REPO = ROOT.parents[1]
EMPTY = re.compile(r'(?:^|[\s;(])(?:local\s+[^\n]*?\b)?([A-Za-z_][A-Za-z0-9_]*)=\(\)')
BARE = re.compile(r'(?<![+-])"\$\{([A-Za-z_][A-Za-z0-9_]*)\[[*@]\]\}"')
GUARDED = re.compile(r'\$\{([A-Za-z_][A-Za-z0-9_]*)\[[*@]\]\+')
# `((${#name[@]})) && cmd "${name[@]}"`: the length check runs first and `&&` skips the expansion when the array is
# empty, so bash 3.2 never expands it (fold-hosts.sh, bin-cmux-compact-unwind.sh). Only a check on the same line,
# before the expansion, counts.
LENGTH_GUARD = re.compile(r'\(\(\s*\$\{#([A-Za-z_][A-Za-z0-9_]*)\[[*@]\]\}\s*\)\)\s*&&')
RUN_BLOCK = re.compile(r'^(\s*)(?:-\s+)?run:\s*[|>]')


def problems_in(text: str) -> list[tuple[int, str]]:
    """(line number in text, message) for each bare expansion of an array that starts empty, in a text that sets -u."""
    if not re.search(r'^\s*set\s+-[a-z]*u', text, re.M):
        return []
    empty = set(EMPTY.findall(text))
    out = []
    for number, line in enumerate(text.splitlines(), 1):
        if line.lstrip().startswith("#"):
            continue
        guarded = set(GUARDED.findall(line))
        length_checked = {m.group(1): m.end() for m in LENGTH_GUARD.finditer(line)}
        for match in BARE.finditer(line):
            name = match.group(1)
            if name in length_checked and match.start() >= length_checked[name]:
                continue
            if name in empty and name not in guarded:
                out.append((number, f"\"${{{name}[...]}}\" starts empty: {line.strip()}"))
    return out


def problems(path: Path) -> list[str]:
    return [f"{path.relative_to(REPO)}:{number}: {message}"
            for number, message in problems_in(path.read_text(errors="replace"))]


def run_blocks(path: Path):
    """Each block-scalar `run:` of a workflow, as (file line number of its first line, its lines)."""
    lines = path.read_text(errors="replace").splitlines()
    i = 0
    while i < len(lines):
        match = RUN_BLOCK.match(lines[i])
        if not match:
            i += 1
            continue
        indent = len(match.group(1))
        j = i + 1
        while j < len(lines) and (not lines[j].strip() or len(lines[j]) - len(lines[j].lstrip()) > indent):
            j += 1
        yield i + 2, lines[i + 1:j]
        i = j


def workflow_problems(path: Path) -> list[str]:
    return [f"{path.relative_to(REPO)}:{first + number - 1}: {message}"
            for first, block in run_blocks(path)
            for number, message in problems_in("\n".join(block))]


found = [p for path in sorted(ROOT.glob("*.sh")) for p in problems(path)]
found += [p for path in sorted((REPO / ".github" / "workflows").glob("*.yml")) for p in workflow_problems(path)]
for line in found:
    print(line)
print(f"{'FAIL' if found else 'ok'}: {len(found)} bare expansion(s) of an array that starts empty")
if __name__ == "__main__":  # checks run when run, never at import (tests/test_script_module_loads.py)
    sys.exit(1 if found else 0)
