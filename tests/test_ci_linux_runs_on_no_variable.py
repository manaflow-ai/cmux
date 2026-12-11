#!/usr/bin/env python3
"""No Linux `runs-on` reads a repository variable (goal linux-pickers-gone).

A variable in `runs-on` lets one edit move every job that reads it, credentialed ones included, onto
a pool the PR never named. The goal's counter is cmuxterm-hq
tools/fleet-reconcilers/now_linux_pickers.py (NOW's linux_pickers); this mirrors its rules so a PR
sees the count before NOW does:

- the fork branch (`github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' ||`) is set aside;
- the overflow switch tail `|| vars.CI_OVERFLOW_LINUX || 'cmux-linux' }}` (a Rust-compiling job first reads
  `vars.CI_OVERFLOW_LINUX && vars.CI_OVERFLOW_LINUX_L ||`, `_XL` for musl builds: the size-matched label) is the one sanctioned
  variable (docs/design/ci-v2.md "Blacksmith is a switch, not a route"), optionally led by the Namespace
  switch `|| vars.CI_GATE_LINUX || vars.CI_OVERFLOW_LINUX || 'cmux-linux' }}` (a second hosted
  overflow provider, the same kind of switch: unset, the job runs where it did; tests/test_ci_namespace_overflow_read.py);
- `fromJSON(inputs.X)` reads a workflow input, `fromJSON(needs.J.outputs.X)` a job's output and `fromJSON('[...]')`
  a literal list, none of them a variable;
- a value naming only macOS labels is not Linux. For the Nightly decision job, NEXT selects a literal
  Linux label before Classic and RC can read the Mac reservation;
- `runs-on: ${{ matrix.KEY }}` is read once per value KEY takes in the job's `strategy:`.

tests/runs-on-reads-variable.d/WORKFLOW.count holds the number of such lines WORKFLOW still has on this branch,
with `#` lines saying why. The count must match exactly: a new line fails, and a count that drops must drop in that
file too. On 2026-11-29 a squash from a stale base (#66565) put four repair-job variables back and nothing failed;
this test fails on that.

One file per workflow, not one dict here (RFD 0212, one file per entry): the dict was a conflict magnet. cmux#77565,
#77506 and #79871 each conflicted on it at 8412b51ec0f9, and a merge kept `"helm-chart.yml": 1` twice. Two PRs
now conflict here only when they change the same workflow's count.
"""

from __future__ import annotations

import re
import sys
import unittest
from collections import Counter
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))
# A re-run rung (owned_linux_spill.rung(): `github.run_attempt == 1 && 'OWNED' || 'nscloud-...'`, #77009) names two
# literals and reads no variable. Read a runs-on as attempt 1 sees it (unrung), as the gate, secret-JIT, write-token
# and Namespace-literal guards do, so the overflow switch ahead of a rung keeps its sanctioned tail.
from owned_linux_spill import unrung  # noqa: E402
WORKFLOWS = ROOT / ".github" / "workflows"

MAC = re.compile(r"macos|mini|xcode|ios|glaeda-nightly|windows|cmux-mac", re.I)
LINUX = re.compile(r"linux|ubuntu|cmux-gcp|cmux-need|blacksmith-\d+vcpu-ubuntu", re.I)
# fromJSON(github.X ...) reads the event (ci-cloud-overflow-probe.yml), not a variable either.
VAR = re.compile(r"vars\.|fromjson\((?!\s*(?:inputs\.|github\.|needs\.|'))", re.I)
OVERFLOW_SWITCH = re.compile(
    r"(?:\|\||\${{)\s*(?:vars\.CI_GATE_LINUX\s*\|\|\s*)?"
    # A job in the L or XL size class first takes the size-matched overflow label while the switch is on.
    # The pull_request-only form takes the size-matched label the same way (pr-pipeline.yml, cmux#78288).
    r"(?:(?:github\.event_name\s*==\s*'pull_request'\s*&&\s*)?vars\.CI_OVERFLOW_LINUX\s*&&\s*vars\.CI_OVERFLOW_LINUX_X?L\s*\|\|\s*)?"
    # A job whose environment is empty on pull_request reads the switch there only (its protected-environment runs stay owned).
    # A pull_request-only CI_LINUX_SPLIT read keeps the overflow read after it pull_request-only too: ungated, a push run of
    # a protected-environment job would follow the switch (cmux-next.yml generated-files-base-red after cmux#79936).
    r"(?:github\.event_name\s*==\s*'pull_request'\s*&&\s*(?!fromJSON\(vars\.CI_LINUX_SPLIT\s*\|\|\s*'\{\}'\)\['[^']*'\]\s*\|\|\s*vars\.CI_OVERFLOW_LINUX))?"
    # A secret-free job on the pr-control, gate JIT, or Docker-requiring pool label overflows the same way
    # (tests/test_ci_overflow_holds_no_secret.py); overflow VMs carry Docker while cmux-has-netem keeps the owned
    # fallback off container/lane-host runners without Docker.
    # A gate job's fleet fallback may be the gate label on attempt 1 and Namespace on a re-run (owned_linux_spill.rung):
    # Leo, 2026-12-08, "I think it's fine to go to blacksmith or namespace at the least".
    # The owned control-job label (cmux-lane-host-linux) leaves the owned pool on a re-run: rescue's ATTEMPT_ROUTED
    # re-runs an attempt-1 job held past 120 s onto CI_GATE_LINUX (cmux#78052).
    r"(?:github\.run_attempt\s*>\s*1\s*&&\s*\(vars\.CI_GATE_LINUX\s*\|\|\s*fromJSON\(vars\.RUNNER_POOLS\)\.linux_4\)\s*\|\|\s*'cmux-lane-host-linux'|"
    # The busiest switched jobs read their per-job CI_LINUX_SPLIT label first (cmux#79936), then the switch tail
    # `|| vars.CI_OVERFLOW_LINUX || 'cmux-linux' }}`: exactly that form, keyed 'WORKFLOW/JOB', and nothing looser.
    r"fromJSON\(vars\.CI_LINUX_SPLIT\s*\|\|\s*'\{\}'\)\['[\w.-]+/[\w.-]+'\]\s*\|\|\s*(?:github\.event_name\s*==\s*'pull_request'\s*&&\s*)?vars\.CI_OVERFLOW_LINUX\s*\|\|\s*'cmux-linux'|"
    r"vars\.CI_OVERFLOW_LINUX\s*\|\|\s*(?:'(?:cmux-linux|cmux-has-docker|cmux-need-gate(?:-control)?)'|"
    r"github\.run_attempt\s*==\s*1\s*&&\s*'cmux-need-gate'\s*\|\|\s*'nscloud-ubuntu-[\w.-]+'|"
    r"fromJSON\('\[(?:\"cmux-(?:linux|fleet-linux-x64)\",\"cmux-has-(?:netem|docker)\"|\"cmux-has-(?:netem|docker)\",\"cmux-(?:linux|fleet-linux-x64)\")\]'\))"
    r")\s*}}\s*(?:\s#.*)?$"
    # A job asking a size-word set (RFD 0185 5.12: [cmux-linux, cmux-<size>]) reads its class pool while the switch is
    # on (RUNNER_POOLS.overflow_linux_<size>, the same size), else keeps the owned set: cmux-tui-spec.yml acpmux-sim.
    r"|(?:\|\||\${{)\s*vars\.CI_OVERFLOW_LINUX\s*&&\s*fromJSON\(vars\.RUNNER_POOLS\s*\|\|\s*'\{\}'\)\.overflow_linux_(s|m|l|xl|2xl)"
    r"\s*\|\|\s*fromJSON\('\[\"cmux-linux\",\"cmux-\1\"\]'\)\s*}}\s*(?:\s#.*)?$"
    # A credential-free lane-host job re-runs on the vendor gate (#78052): attempt 1 asks the owned lane hosts, a later
    # attempt the gate switch, else the 4-core overflow pool. The same kind of switch: unset, it runs where it did.
    r"|\|\|\s*github\.run_attempt\s*>\s*1\s*&&\s*\(vars\.CI_GATE_LINUX\s*\|\|\s*fromJSON\(vars\.RUNNER_POOLS\)\.linux_4\)"
    r"\s*\|\|\s*'cmux-lane-host-linux'\s*}}\s*(?:\s#.*)?$")
FORK_GUARD = re.compile(r"github\.repository_owner\s*!=\s*'manaflow-ai'\s*&&\s*'([^']*)'\s*\|\|")
NIGHTLY_MAC_RESERVATION = re.compile(
    r"(?:&[\w-]+\s+)?\${{\s*github\.ref\s*==\s*'refs/heads/nightly-next'\s*&&\s*'cmux-need-xl'\s*\|\|\s*"
    r"vars\.CI_NIGHTLY_ONLY_RUNNER\s*\|\|\s*'glaeda-nightly-only-m4pro'\s*}}",
    re.I,
)
RUNS_ON = re.compile(r"^(\s*)runs-on:\s*(.*)$")
MATRIX_REF = re.compile(r"\bmatrix\.([A-Za-z_][\w-]*)")
WRAPPED = re.compile(r"^\$\{\{\s*(.*?)\s*}}$", re.S)

REMAINING_DIR = Path(__file__).resolve().parent / "runs-on-reads-variable.d"


def load_remaining(directory: Path = REMAINING_DIR) -> dict[str, int]:
    """WORKFLOW -> count, from each WORKFLOW.count: `#` lines are the why, the one other line the count."""
    out: dict[str, int] = {}
    for path in sorted(directory.glob("*.count")):
        body = [line.strip() for line in path.read_text(encoding="utf-8").splitlines()]
        counts = [line for line in body if line and not line.startswith("#")]
        if len(counts) != 1 or not counts[0].isdigit():
            raise ValueError(f"{path}: want `#` lines and one count, got {counts!r}")
        out[path.name.removesuffix(".count")] = int(counts[0])
    return out


# file -> Linux runs-on values that still read a variable on this branch (tests/runs-on-reads-variable.d).
REMAINING: dict[str, int] = load_remaining()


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
    if NIGHTLY_MAC_RESERVATION.fullmatch(rest):
        # The branch catches every NEXT attempt. The runner label policy confines the variable to the Mac reservation.
        return False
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
            if VAR.search(OVERFLOW_SWITCH.sub("", unrung(value))) and is_linux(value):
                found[path.name] += 1
    return found


class LinuxRunsOnReadsNoVariable(unittest.TestCase):
    def test_no_new_linux_runs_on_reads_a_variable(self) -> None:
        grown = {name: count for name, count in linux_variable_lines().items() if count > REMAINING.get(name, 0)}
        self.assertEqual(grown, {}, "these Linux runs-on read a repository variable: name a label, or the "
                         "overflow switch tail `|| vars.CI_OVERFLOW_LINUX || 'cmux-linux' }}` (goal linux-pickers-gone); "
                         "counts: tests/runs-on-reads-variable.d/WORKFLOW.count")

    def test_remaining_only_shrinks(self) -> None:
        found = linux_variable_lines()
        stale = {name: (count, found.get(name, 0)) for name, count in REMAINING.items() if found.get(name, 0) < count}
        self.assertEqual(stale, {}, "these files read fewer variables now: lower their count in "
                         "tests/runs-on-reads-variable.d/WORKFLOW.count to match (delete it at 0)")

    def test_each_count_file_names_a_workflow_and_a_line(self) -> None:
        workflows = {path.name for path in WORKFLOWS.glob("*.y*ml")}
        self.assertEqual(sorted(set(REMAINING) - workflows), [], "a count file for a workflow that is gone: delete it")
        self.assertEqual(sorted(name for name, count in REMAINING.items() if count == 0), [],
                         "a count of 0: delete the file")
        stray = sorted(p.name for p in REMAINING_DIR.iterdir() if not p.name.endswith(".count"))
        self.assertEqual(stray, [], "tests/runs-on-reads-variable.d holds only WORKFLOW.count files")

    def test_the_counts_live_one_file_per_workflow(self) -> None:
        # RFD 0212: a shared dict of counts conflicted on every concurrent runs-on PR (cmux#77565, #77506, #79871).
        source = Path(__file__).read_text(encoding="utf-8")
        self.assertIsNone(re.search(r"^\s+\"[\w.-]+\.ya?ml\":\s*\d+,", source, re.M),
                          "keep counts in tests/runs-on-reads-variable.d/WORKFLOW.count, not in this file")

    def test_the_rules_see_what_they_claim(self) -> None:
        fork = "${{ github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || "
        self.assertTrue(VAR.search(OVERFLOW_SWITCH.sub("", fork + "vars.LINUX_RUNNER || 'cmux-linux' }}")))
        size_set = "vars.CI_OVERFLOW_LINUX && fromJSON(vars.RUNNER_POOLS || '{}').overflow_linux_l || "
        self.assertFalse(VAR.search(OVERFLOW_SWITCH.sub("", fork + size_set + "fromJSON('[\"cmux-linux\",\"cmux-l\"]') }}")))
        self.assertTrue(VAR.search(OVERFLOW_SWITCH.sub("", fork + size_set + "fromJSON('[\"cmux-linux\",\"cmux-xl\"]') }}")))
        rerun = "github.run_attempt > 1 && (vars.CI_GATE_LINUX || fromJSON(vars.RUNNER_POOLS).linux_4) || "
        self.assertFalse(VAR.search(OVERFLOW_SWITCH.sub("", fork + rerun + "'cmux-lane-host-linux' }}")))
        self.assertTrue(VAR.search(OVERFLOW_SWITCH.sub("", fork + rerun + "'cmux-linux' }}")))
        self.assertFalse(VAR.search(OVERFLOW_SWITCH.sub("", fork + "vars.CI_OVERFLOW_LINUX || 'cmux-linux' }}")))
        self.assertFalse(VAR.search(OVERFLOW_SWITCH.sub("", fork + "vars.CI_OVERFLOW_LINUX || 'cmux-has-docker' }}")))
        self.assertFalse(VAR.search(OVERFLOW_SWITCH.sub("", fork + "github.run_attempt > 1 && (vars.CI_GATE_LINUX || fromJSON(vars.RUNNER_POOLS).linux_4) || 'cmux-lane-host-linux' }}")))
        self.assertFalse(VAR.search(OVERFLOW_SWITCH.sub(
            "", fork + """vars.CI_OVERFLOW_LINUX || fromJSON('["cmux-linux","cmux-has-netem"]') }}""")))
        self.assertFalse(VAR.search(OVERFLOW_SWITCH.sub(
            "", fork + """vars.CI_OVERFLOW_LINUX || fromJSON('["cmux-fleet-linux-x64","cmux-has-netem"]') }}""")))
        self.assertTrue(VAR.search(OVERFLOW_SWITCH.sub(
            "", fork + """vars.LINUX_RUNNER || fromJSON('["cmux-linux","cmux-has-netem"]') }}""")))
        self.assertFalse(VAR.search(OVERFLOW_SWITCH.sub(
            "", fork + "vars.CI_GATE_LINUX || vars.CI_OVERFLOW_LINUX || 'cmux-linux' }}")))
        # A pull_request-only job reads the size-matched label behind the same condition (pr-pipeline.yml, cmux#78288).
        self.assertFalse(VAR.search(OVERFLOW_SWITCH.sub("", fork + "github.event_name == 'pull_request' && "
                                    "vars.CI_OVERFLOW_LINUX && vars.CI_OVERFLOW_LINUX_L || github.event_name == "
                                    "'pull_request' && vars.CI_OVERFLOW_LINUX || 'cmux-linux' }}")))
        self.assertTrue(VAR.search(OVERFLOW_SWITCH.sub("", fork + "github.event_name == 'pull_request' && "
                                   "vars.LINUX_RUNNER && vars.CI_OVERFLOW_LINUX_L || vars.CI_OVERFLOW_LINUX || 'cmux-linux' }}")))
        # The Namespace switch alone, without the Blacksmith one behind it, is not the sanctioned tail.
        self.assertTrue(VAR.search(OVERFLOW_SWITCH.sub("", fork + "vars.CI_GATE_LINUX || 'cmux-linux' }}")))
        self.assertFalse(is_linux(fork + "vars.MACOS_RUNNER_26 || 'cmux-mac' }}"))
        self.assertTrue(is_linux(fork + "vars.CI_TRUSTED_RUNNER || 'blacksmith-4vcpu-ubuntu-2404' }}"))
        self.assertGreater(sum(linux_variable_lines().values()), 0)

    def test_nightly_decide_can_read_only_the_mac_reservation(self) -> None:
        route = ("${{ github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || "
                 "github.ref == 'refs/heads/nightly-next' && 'cmux-need-xl' || "
                 "vars.CI_NIGHTLY_ONLY_RUNNER || 'glaeda-nightly-only-m4pro' }}")
        self.assertFalse(is_linux(route))
        self.assertTrue(is_linux(route.replace("'cmux-need-xl'", "vars.LINUX_RUNNER || 'cmux-need-xl'")))
        self.assertTrue(is_linux(route.replace("vars.CI_NIGHTLY_ONLY_RUNNER", "vars.LINUX_RUNNER")))

    def test_a_re_run_rung_after_the_overflow_switch_reads_only_the_switch(self) -> None:
        fork = "${{ github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || "
        rung = "github.run_attempt == 1 && 'cmux-need-gate' || 'nscloud-ubuntu-24.04-amd64-2x4' }}"
        self.assertFalse(VAR.search(OVERFLOW_SWITCH.sub("", unrung(fork + "vars.CI_OVERFLOW_LINUX || " + rung))))
        # A variable anywhere else still counts, rung or not.
        self.assertTrue(VAR.search(OVERFLOW_SWITCH.sub("", unrung(fork + "vars.LINUX_RUNNER || " + rung))))
        self.assertTrue(VAR.search(OVERFLOW_SWITCH.sub("", unrung(
            fork + "github.run_attempt == 1 && vars.LINUX_RUNNER || 'nscloud-ubuntu-24.04-amd64-2x4' }}"))))

    def test_the_linux_split_reads_only_ahead_of_the_switch_tail(self) -> None:
        fork = "${{ github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || "
        split = "fromJSON(vars.CI_LINUX_SPLIT || '{}')['ci/tests'] || "
        self.assertFalse(VAR.search(OVERFLOW_SWITCH.sub("", fork + split + "vars.CI_OVERFLOW_LINUX || 'cmux-linux' }}")))
        # Any other tail, an unkeyed read, or a split without the switch still counts.
        self.assertTrue(VAR.search(OVERFLOW_SWITCH.sub("", fork + split + "'cmux-linux' }}")))
        self.assertTrue(VAR.search(OVERFLOW_SWITCH.sub("", fork + split + "vars.LINUX_RUNNER || 'cmux-linux' }}")))
        self.assertTrue(VAR.search(OVERFLOW_SWITCH.sub("", fork + "fromJSON(vars.CI_LINUX_SPLIT || '{}').tests || "
                                                       "vars.CI_OVERFLOW_LINUX || 'cmux-linux' }}")))
        # A pull_request-only split keeps the switch after it pull_request-only (cmux-next.yml generated-files-base-red).
        pr = "github.event_name == 'pull_request' && "
        self.assertFalse(VAR.search(OVERFLOW_SWITCH.sub("", fork + pr + split + pr + "vars.CI_OVERFLOW_LINUX || 'cmux-linux' }}")))
        self.assertTrue(VAR.search(OVERFLOW_SWITCH.sub("", fork + pr + split + "vars.CI_OVERFLOW_LINUX || 'cmux-linux' }}")))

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
