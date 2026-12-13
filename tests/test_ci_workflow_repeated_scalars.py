#!/usr/bin/env python3
"""A large workflow says a long value once: a repeat is a YAML alias, not a second copy.

GitHub refuses a workflow file over 512,000 bytes, and tests/test_ci_workflow_file_size.py keeps every file
32,000 bytes under that. On 2026-12-13 cmux-next.yml was 481,121 bytes, red on that guard, and 18,600 of
those bytes were single-line values (job `if:` gates, runner expressions, env values) pasted verbatim into two
to twelve jobs. RFD 0284 (ci-stable) keeps CI code out of this repository, so the fix that stays here is the
one YAML already has: the first use carries `&dup-KEY-N`, every later use is `*dup-KEY-N`. The parsed
workflow is identical (this file's --fix asserts yaml.safe_load before == after), so no job, check name,
trigger or gate changes.

This guard refuses a repeat in the workflows ALIASED lists, so the next copy-pasted gate costs an alias, not
another 1,500 bytes. `uses:`, `name:` and `run:` lines are left literal: pin updaters, check names and the
scripts/ci reader detectors read those lines as text.

Fix: python3 tests/test_ci_workflow_repeated_scalars.py --fix .github/workflows/FILE.yml
"""
from __future__ import annotations

import re
import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
WORKFLOWS = ROOT / ".github/workflows"
# The workflows that say each long value once. A file joins when the tests that read its raw text (not its parsed
# YAML) read it through the alias; nightly.yml, cmux-tui-artifacts.yml and ci-web.yml have many such tests.
ALIASED = ("cmux-next.yml",)
# A value at least this long is worth an alias (an alias costs about 20 bytes).
MIN = 60
LITERAL_KEYS = ("uses", "name", "run")
KEY = re.compile(r"^(\s*)(- )?([A-Za-z0-9_.-]+):( +)(.*)$")


def _indent(line: str) -> int:
    return len(line) - len(line.lstrip(" "))


def repeated_scalars(text: str, minimum: int = MIN) -> dict[str, list[int]]:
    """Single-line plain scalars repeated verbatim: value -> 0-based line indexes, in file order."""
    lines = text.split("\n")
    in_block = [False] * len(lines)
    block = None
    for i, line in enumerate(lines):
        if block is not None:
            if line.strip() == "" or _indent(line) > block:
                in_block[i] = True
                continue
            block = None
        m = KEY.match(line)
        if m and re.match(r"^[|>][-+0-9]*\s*(#.*)?$", m.group(5)):
            block = len(m.group(1)) + (2 if m.group(2) else 0)
    found: dict[str, list[int]] = {}
    for i, line in enumerate(lines):
        if in_block[i]:
            continue
        m = KEY.match(line)
        if not m:
            continue
        key, value = m.group(3), m.group(5)
        if key in LITERAL_KEYS or len(value) < minimum or value[0] in "|>*&!\"'[{":
            continue
        column = len(m.group(1)) + (2 if m.group(2) else 0)
        j = i + 1
        while j < len(lines) and lines[j].strip() == "":
            j += 1
        if j < len(lines) and _indent(lines[j]) > column and not lines[j].lstrip().startswith("#"):
            continue  # a plain scalar that continues on the next line
        found.setdefault(value, []).append(i)
    return {v: idx for v, idx in found.items() if len(idx) > 1}


def anchor_repeats(text: str, minimum: int = MIN) -> str:
    """The same workflow with every repeat aliased to its first use."""
    import yaml

    lines = text.split("\n")
    taken = set(re.findall(r"&([A-Za-z0-9_-]+)", text))
    n = 0
    for value, idx in sorted(repeated_scalars(text, minimum).items(), key=lambda kv: kv[1][0]):
        key = KEY.match(lines[idx[0]]).group(3).lower().replace("_", "-")
        while True:
            n += 1
            name = f"dup-{key}-{n}"
            if name not in taken:
                break
        for k, i in enumerate(idx):
            m = KEY.match(lines[i])
            head = m.group(1) + (m.group(2) or "") + m.group(3) + ":" + m.group(4)
            lines[i] = head + (f"&{name} {value}" if k == 0 else f"*{name}")
    out = "\n".join(lines)
    if yaml.safe_load(out) != yaml.safe_load(text):
        raise AssertionError("aliasing changed the parsed workflow")
    return out


class RepeatedScalarsTest(unittest.TestCase):
    def test_large_workflows_alias_their_repeats(self) -> None:
        problems = []
        for name in ALIASED:
            path = WORKFLOWS / name
            text = path.read_text()
            repeats = repeated_scalars(text)
            if not repeats:
                continue
            wasted = sum((len(idx) - 1) * len(v) for v, idx in repeats.items())
            worst = sorted(repeats.items(), key=lambda kv: -(len(kv[1]) - 1) * len(kv[0]))[:5]
            shown = "\n".join(f"    lines {', '.join(str(i + 1) for i in idx)}: {v[:100]}" for v, idx in worst)
            problems.append(
                f"{path.relative_to(ROOT)}: {len(repeats)} values repeated verbatim, {wasted:,} bytes "
                f"(the largest first):\n{shown}\n  fix: python3 {Path(__file__).relative_to(ROOT)} --fix "
                f"{path.relative_to(ROOT)}"
            )
        self.assertFalse(problems, "GUARD: a large workflow repeats a long value; alias it\n" + "\n".join(problems))

    def test_fix_aliases_and_keeps_the_parsed_workflow(self) -> None:
        gate = "${{ github.event_name != 'pull_request' || needs.path_route.outputs.native == 'true' }}"
        text = (
            "on: push\njobs:\n  a:\n    if: " + gate + "\n    runs-on: ubuntu-24.04\n    steps:\n"
            "      - run: echo a\n  b:\n    if: " + gate + "\n    runs-on: ubuntu-24.04\n    steps:\n"
            "      - name: " + "x" * 70 + "\n        run: echo b\n"
            "  c:\n    name: " + "x" * 70 + "\n    runs-on: ubuntu-24.04\n    steps: []\n"
        )
        self.assertEqual(list(repeated_scalars(text).values()), [[3, 8]])
        fixed = anchor_repeats(text)
        self.assertIn("if: &dup-if-1 " + gate, fixed)
        self.assertIn("if: *dup-if-1", fixed)
        self.assertEqual(fixed.count("x" * 70), 2)  # names stay literal
        self.assertEqual(repeated_scalars(fixed), {})

    def test_block_scalars_and_continued_values_are_left_alone(self) -> None:
        long = "a" * 70
        text = (
            "jobs:\n  a:\n    steps:\n      - run: |\n          key: " + long + "\n          key: " + long + "\n"
            "    env:\n      X: " + long + "\n        more\n      Y: " + long + "\n"
        )
        self.assertEqual(repeated_scalars(text), {})


if __name__ == "__main__":
    if len(sys.argv) > 2 and sys.argv[1] == "--fix":
        for name in sys.argv[2:]:
            p = Path(name)
            before = p.read_text()
            after = anchor_repeats(before)
            p.write_text(after)
            print(f"{name}: {len(before.encode()):,} -> {len(after.encode()):,} bytes")
        sys.exit(0)
    sys.exit(unittest.main())
