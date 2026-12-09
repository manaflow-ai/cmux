#!/usr/bin/env python3
"""No Linux `runs-on` reads a repository variable (goal linux-pickers-gone).

A variable in `runs-on` lets one edit move every job that reads it, credentialed ones included, onto
a pool the PR never named. The goal's counter is cmuxterm-hq
tools/fleet-reconcilers/now_linux_pickers.py (NOW's linux_pickers); this mirrors its rules so a PR
sees the count before NOW does:

- the fork branch (`github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' ||`) is set aside;
- the overflow switch tail `|| vars.CI_OVERFLOW_LINUX || 'cmux-linux' }}` is the one sanctioned
  variable (docs/design/ci-v2.md "Blacksmith is a switch, not a route");
- `fromJSON(inputs.X)` reads a workflow input, not a variable;
- a value naming only macOS labels is not Linux;
- `runs-on: ${{ matrix.KEY }}` is read once per value KEY takes in the job's `strategy:`.

REMAINING lists the files that still have such lines on main and how many. It only shrinks: a new
line fails, and a count that drops must drop here too. On 2026-11-29 a squash from a stale base
(#66565) put four repair-job variables back and nothing failed; this test fails on that.
"""

from __future__ import annotations

import re
import unittest
from collections import Counter
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
WORKFLOWS = ROOT / ".github" / "workflows"

MAC = re.compile(r"macos|mini|xcode|ios|glaeda-nightly|windows|cmux-mac", re.I)
LINUX = re.compile(r"linux|ubuntu|cmux-gcp|blacksmith-\d+vcpu-ubuntu", re.I)
# fromJSON(github.X ...) reads the event (ci-cloud-overflow-probe.yml), not a variable either.
# fromJSON('[...]') is a literal label list and fromJSON(needs.J.outputs.X) a job's output: neither is a variable.
VAR = re.compile(r"vars\.|fromjson\((?!\s*(?:inputs\.|github\.|needs\.|'))", re.I)
# The overflow switch may end in the pool label or a literal list naming it (a Docker job's
# fromJSON('["cmux-fleet-linux-x64","cmux-has-netem"]'), billing.yml, ci-web.yml, cloud-vm-guest-install.yml).
# A measured job takes its size class's overflow pool while the switch is on (.github/runner-vocabulary.json; Leo,
# 2026-12-08: "do we have normalized labels etc that jobs expect or at least have good sizing for each"): the pool's
# members are derived shapes (tests/test_ci_runner_vocabulary.py); the switch still decides on or off.
OVERFLOW_SWITCH = re.compile(r"\|\|\s*(?:vars\.CI_OVERFLOW_LINUX\s*&&\s*(?:\(\s*vars\.CI_GATE_LINUX\s*\|\|\s*)?fromJSON\(vars\.RUNNER_POOLS\)\.overflow_linux_[a-z0-9]+(?:\s*\))?"
                             r"\s*\|\|\s*)?vars\.CI_OVERFLOW_LINUX\s*\|\|\s*(?:'cmux-linux'|'cmux-fleet-linux-x64'|fromJSON\('\[[^\]']*\"(?:cmux-linux|cmux-fleet-linux-x64)\"[^\]']*\]'\))\s*}}\s*$", re.I)
FORK_GUARD = re.compile(r"github\.repository_owner\s*!=\s*'manaflow-ai'\s*&&\s*'([^']*)'\s*\|\|")
RUNS_ON = re.compile(r"^(\s*)runs-on:\s*(.*)$")
MATRIX_REF = re.compile(r"\bmatrix\.([A-Za-z_][\w-]*)")
WRAPPED = re.compile(r"^\$\{\{\s*(.*?)\s*}}$", re.S)

# file -> Linux runs-on values that still read a variable on main. Only shrinks.
REMAINING: dict[str, int] = {}


def _indent(line: str) -> int:
    return len(line) - len(line.lstrip())


def _scalar(lines: list[str], i: int, value: str, indent: int) -> str:
    """VALUE at line I joined with its deeper-indented continuation lines."""
    more = []
    for nxt in lines[i + 1:]:
        if nxt.strip() and _indent(nxt) <= indent:
            break
        more.append(nxt.split(" #", 1)[0].strip())
    return " ".join([value, *(x for x in more if x and not x.startswith("#"))]).strip()


def matrix_values(lines: list[str], i: int, key: str) -> list[str]:
    """The values KEY takes in the `strategy:` of the job whose `runs-on:` is line I: each `KEY: v` or `- KEY: v`
    (an include entry) and each item of a `KEY:` list (`[a, b]` or a block of `- v`)."""
    job = i
    while job > 0 and _indent(lines[job]) >= _indent(lines[i]):
        job -= 1
    body = _indent(lines[i])
    end = i + 1
    while end < len(lines) and (not lines[end].strip() or _indent(lines[end]) >= body):
        end += 1
    start = next((k for k in range(job + 1, end) if _indent(lines[k]) == body
                  and lines[k].strip().startswith("strategy:")), None)
    if start is None:
        return []
    stop = next((k for k in range(start + 1, end) if lines[k].strip() and _indent(lines[k]) <= body), end)
    entry = re.compile(r"^(\s*)(?:-\s+)?" + re.escape(key) + r":\s*(.*)$")
    out = []
    for k in range(start + 1, stop):
        m = entry.match(lines[k])
        if not m or lines[k].lstrip().startswith("#"):
            continue
        indent = _indent(lines[k]) + (2 if lines[k].lstrip().startswith("- ") else 0)
        value = _scalar(lines, k, m.group(2).split(" #", 1)[0].strip(), indent)
        if value.startswith("[") and value.endswith("]") and "${{" not in value:
            out += [v.strip().strip("'\"") for v in value[1:-1].split(",") if v.strip()]
        elif value:
            out.append(value.strip("'\""))
        else:
            for nxt in lines[k + 1:stop]:
                if not nxt.strip():
                    continue
                if _indent(nxt) <= _indent(lines[k]) or not nxt.lstrip().startswith("- "):
                    break
                out.append(nxt.lstrip()[2:].split(" #", 1)[0].strip().strip("'\""))
    return out


def expand_matrix(value: str, lines: list[str], i: int) -> list[str]:
    """VALUE once per matrix value its `matrix.KEY` takes; VALUE alone when it reads no matrix or KEY has none."""
    m = MATRIX_REF.search(value)
    if not m:
        return [value]
    picks = matrix_values(lines, i, m.group(1))
    if not picks:
        return [value]
    whole = WRAPPED.match(value)
    if whole and whole.group(1) == m.group(0):
        return picks
    out = []
    for pick in picks:
        inner = WRAPPED.match(pick)
        out.append(value.replace(m.group(0), f"({inner.group(1)})" if inner else repr(pick), 1))
    return out


def runs_on_values(text: str):
    """Each `runs-on:` value in a workflow's TEXT, joined into one line: a block value (`>-`, a list, a `group:` map)
    and a plain scalar continued on deeper-indented lines (`runs-on: ${{` then `vars.LINUX_RUNNER }}`) alike. A value
    reading `matrix.KEY` is yielded once per value KEY takes in its job's strategy (expand_matrix)."""
    lines = text.splitlines()
    for i, line in enumerate(lines):
        m = RUNS_ON.match(line)
        if not m or line.lstrip().startswith("#"):
            continue
        indent, value = len(m.group(1)), m.group(2).split(" #", 1)[0].strip()
        block = value in ("", ">", ">-", "|", "|-")
        more = []
        for nxt in lines[i + 1:]:
            deeper = len(nxt) - len(nxt.lstrip()) > indent
            # A block list may put its dashes at the key's own indent (`runs-on:` then `- ${{ vars.X }}`).
            if nxt.strip() and not deeper and not (block and nxt.lstrip().startswith("- ")
                                                   and len(nxt) - len(nxt.lstrip()) == indent):
                break
            more.append(nxt.split(" #", 1)[0].strip())
        more = [x for x in more if x and not x.startswith("#")]
        yield from expand_matrix(" ".join(more) if block else " ".join([value, *more]), lines, i)


def is_linux(value: str) -> bool:
    rest = FORK_GUARD.sub("", value)
    if LINUX.search(rest):
        return True
    if MAC.search(rest):
        return False
    fork = FORK_GUARD.search(value)
    return not (fork and MAC.search(fork.group(1)) and not LINUX.search(fork.group(1)))


def linux_variable_lines() -> Counter:
    found: Counter = Counter()
    for path in sorted(WORKFLOWS.glob("*.y*ml")):
        for value in runs_on_values(path.read_text(encoding="utf-8")):
            if VAR.search(OVERFLOW_SWITCH.sub("", value)) and is_linux(value):
                found[path.name] += 1
    return found


class LinuxRunsOnReadsNoVariable(unittest.TestCase):
    def test_no_new_linux_runs_on_reads_a_variable(self) -> None:
        grown = {name: count for name, count in linux_variable_lines().items() if count > REMAINING.get(name, 0)}
        self.assertEqual(grown, {}, "these Linux runs-on read a repository variable: name a label, or the "
                         "overflow switch tail `|| vars.CI_OVERFLOW_LINUX || 'cmux-linux' }}` (goal linux-pickers-gone)")

    def test_remaining_only_shrinks(self) -> None:
        found = linux_variable_lines()
        stale = {name: (count, found.get(name, 0)) for name, count in REMAINING.items() if found.get(name, 0) < count}
        self.assertEqual(stale, {}, "these files read fewer variables now: lower REMAINING to match")

    def test_the_rules_see_what_they_claim(self) -> None:
        fork = "${{ github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || "
        self.assertTrue(VAR.search(OVERFLOW_SWITCH.sub("", fork + "vars.LINUX_RUNNER || 'cmux-linux' }}")))
        self.assertFalse(VAR.search(OVERFLOW_SWITCH.sub("", fork + "vars.CI_OVERFLOW_LINUX || 'cmux-linux' }}")))
        self.assertFalse(is_linux(fork + "vars.MACOS_RUNNER_26 || 'cmux-mac' }}"))
        self.assertTrue(is_linux(fork + "vars.CI_TRUSTED_RUNNER || 'blacksmith-4vcpu-ubuntu-2404' }}"))
        # The scan reads real workflows: at REMAINING == {} it must still see Linux runs-on lines to judge.
        seen = sum(is_linux(v) for f in WORKFLOWS.glob("*.y*ml") for v in runs_on_values(f.read_text()))
        self.assertGreater(seen, 0)

    def test_a_matrix_runner_is_read_once_per_value(self) -> None:
        text = """jobs:
  build:
    strategy:
      matrix:
        include:
          - runner: ${{ vars.LINUX_RUNNER || 'cmux-linux' }}
          - runner: macos-15
          - runner: cmux-linux
    runs-on: ${{ matrix.runner }}
"""
        values = list(runs_on_values(text))
        self.assertEqual(values, ["${{ vars.LINUX_RUNNER || 'cmux-linux' }}", "macos-15", "cmux-linux"])
        self.assertEqual([bool(VAR.search(OVERFLOW_SWITCH.sub("", v))) and is_linux(v) for v in values],
                         [True, False, False])
        self.assertFalse(VAR.search("${{ fromJSON(github.event.inputs.labels) }}"))


if __name__ == "__main__":
    unittest.main()
