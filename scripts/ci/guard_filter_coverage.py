#!/usr/bin/env python3
"""Every file a cmux-next guard step reads is one its pull-request filter routes, or a known gap.

hosted#1651: cmux#60636 moved the cmux-machine-channel-point.sh call into scripts/ci/linux-release-sign.sh (which
tests/test_cmux_tui_feat_publish_order.py reads), and cmux#60912 capped scripts/gh-budget-wait.sh at 120 s (which
tests/test_gh_budget_wait.py reads). Both PRs showed "release-notary guards at the tip" SKIPPED and merged green,
then the push went red. A guard's skip filter is hand-kept (ci/steps.toml `inputs`), and its tests' reads are
derived (scripts/ci/guard_step_inputs.py), so the filter drifts from the reads.

This puts the two side by side. A ci-guards.yml step's reads are guard_step_inputs.inputs_of: the files it runs and
names, the folders it walks, the globs it declares, the Python modules it imports. Its filters are the
pr-pipeline.yml steps (ci/steps.toml) that run it on a pull request: FILTERS, by ci-guards.yml group. A read that
no filter routes is a gap: a pull request can change it with the guard skipped.

Today's gaps are ci/guard-filter-gaps.txt, one `step<TAB>read` a line, written by `--write`. Most sit in product
folders (Packages/, cmux-tui/crates/, webviews/src/), which the push and the hourly full tier cover; routing them on
every pull request costs runner time (#59722). tests/test_guard_filter_coverage.py fails on a gap the file does not
list (a new guard read or a filter narrowed: close it in ci/steps.toml, or list it on purpose with --write) and on a
listed gap that has closed (shrink the file with --write). A step whose reads guard_step_inputs cannot bound
("always: ...") runs on the push, not on a filter, and has no entry.

    scripts/ci/guard_filter_coverage.py            print the gaps not in the file and the closed ones; exit 1 on any
    scripts/ci/guard_filter_coverage.py --write    rewrite ci/guard-filter-gaps.txt
"""
from __future__ import annotations

import bisect
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(Path(__file__).resolve().parent))

import ci_steps  # noqa: E402
import guard_step_inputs  # noqa: E402

GAPS = "ci/guard-filter-gaps.txt"

# The pr-pipeline.yml steps that run a ci-guards.yml step on a pull request, by its ci-guards.yml group ("*": every
# group). guard-steps-reached runs every step guard_step_inputs finds the diff reaching; nightly-guards runs the
# release-notary steps; shell-guards-reading-changes (cmux#70777) the shell guards, when the table has it.
FILTERS: dict[str, tuple[str, ...]] = {
    "*": ("guard-steps-reached", "shell-guards-reading-changes"),
    "release-notary": ("nightly-guards",),
}


def guard_steps(root: Path = ROOT) -> list[tuple[tuple, frozenset[str]]]:
    """((name, run, working_directory, env items), its ci-guards.yml groups) for every ci-guards.yml step."""
    import run_ci_guards  # noqa: PLC0415

    workflow = run_ci_guards.load_yaml(root / ".github/workflows/ci-guards.yml")
    steps: dict[str, tuple] = {}
    groups: dict[str, set[str]] = {}
    for unit in run_ci_guards.plan(workflow, "BASE_SHA", "HEAD"):
        for step in unit.steps:
            steps.setdefault(step.name, (step.name, step.run, step.working_directory, tuple(sorted(step.env.items()))))
            groups.setdefault(step.name, set()).add(unit.group or "")
    return [(step, frozenset(groups[name])) for name, step in steps.items()]


def filters_for(table: ci_steps.Table, groups: frozenset[str],
                filters: dict[str, tuple[str, ...]] = FILTERS) -> list[ci_steps.Step]:
    names = list(filters.get("*", ()))
    for group in sorted(groups):
        names += filters.get(group, ())
    return [table.steps[name] for name in dict.fromkeys(names) if name in table.steps]


class Coverage:
    """A checkout's tracked files, and which reads a set of filter steps routes. Reads are kept as guard_step_inputs
    names them (a file, `folder/**`, a declared glob, `<module>.py`), so a gap is one line, not every file under it."""

    def __init__(self, tree: guard_step_inputs.Tree):
        self.tree = tree
        self.files = sorted(tree.files)
        self._routed: dict[tuple[tuple[str, ...], str], bool] = {}

    def under(self, folder: str) -> list[str]:
        start = bisect.bisect_left(self.files, folder + "/")
        end = bisect.bisect_left(self.files, folder + "/\U0010ffff")
        return self.files[start:end]

    def matching(self, pattern: str) -> list[str]:
        regex = guard_step_inputs.glob_regex(pattern)
        return [path for path in self.files if regex.fullmatch(path)]

    def reads(self, inputs: guard_step_inputs.Inputs) -> dict[str, list[str]]:
        """{read as named: the tracked paths it stands for}. A named file with no tracked path stands for itself: a
        pull request that adds it is a change the guard reads."""
        out: dict[str, list[str]] = {}
        for path in inputs.files | inputs.data:
            out[path] = [path]
        for folder in inputs.folders:
            out[folder + "/**"] = self.under(folder) or [folder + "/x"]
        for pattern in inputs.patterns:
            out[pattern] = self.matching(pattern)
        for module in inputs.modules:
            out[module + ".py"] = self.tree.by_stem.get(module, []) or [module + ".py"]
        return out

    def gaps(self, inputs: guard_step_inputs.Inputs, filters: list[ci_steps.Step]) -> list[str]:
        """The reads (as named) with a path no filter routes."""
        if inputs.whole:
            return []
        keys = tuple(step.name for step in filters)
        return sorted(read for read, paths in self.reads(inputs).items()
                      if any(not self.routed(keys, path, filters) for path in paths))

    def routed(self, keys: tuple[str, ...], path: str, filters: list[ci_steps.Step]) -> bool:
        key = (keys, path)
        if key not in self._routed:
            self._routed[key] = any(ci_steps.routed(step, [path], pr_scope=True) for step in filters)
        return self._routed[key]

def all_gaps(root: Path = ROOT, table: ci_steps.Table | None = None,
             filters: dict[str, tuple[str, ...]] = FILTERS) -> list[tuple[str, str]]:
    """(step, read) for every gap in ROOT's ci-guards.yml steps."""
    table = table or ci_steps.load()
    coverage = Coverage(guard_step_inputs.Tree(root))
    out: list[tuple[str, str]] = []
    for step, groups in guard_steps(root):
        inputs = guard_step_inputs.inputs_of(coverage.tree, step)
        out += [(step[0], read) for read in coverage.gaps(inputs, filters_for(table, groups, filters))]
    return sorted(out)


HEADER = """\
# Generated by scripts/ci/guard_filter_coverage.py --write: each ci-guards.yml step's reads (as
# scripts/ci/guard_step_inputs.py names them) that no pull-request filter routes (ci/steps.toml:
# guard-steps-reached, nightly-guards, shell-guards-reading-changes). A pull request can change one with the guard
# skipped (hosted#1651). tests/test_guard_filter_coverage.py fails on a gap not listed here and on a closed one.
"""


def render(gaps: list[tuple[str, str]]) -> str:
    return HEADER + "".join(f"{step}\t{read}\n" for step, read in gaps)


def listed(root: Path = ROOT) -> list[tuple[str, str]]:
    path = root / GAPS
    if not path.exists():
        return []
    out = []
    for line in path.read_text(encoding="utf-8").splitlines():
        if line and not line.startswith("#"):
            step, read = line.split("\t", 1)
            out.append((step, read))
    return out


def diff(found: list[tuple[str, str]], known: list[tuple[str, str]]) -> tuple[list, list]:
    """(new gaps, closed gaps)."""
    return sorted(set(found) - set(known)), sorted(set(known) - set(found))


def main(argv: list[str]) -> int:
    found = all_gaps()
    if "--write" in argv:
        (ROOT / GAPS).write_text(render(found), encoding="utf-8")
        print(f"{GAPS}: {len(found)} gaps in {len({s for s, _ in found})} steps")
        return 0
    new, closed = diff(found, listed())
    for step, read in new:
        print(f"new gap: {step!r} reads {read}, and no pull-request filter routes it")
    for step, read in closed:
        print(f"closed: {step!r} {read} is routed now; drop it with --write")
    if new or closed:
        print(f"close a new gap in ci/steps.toml's filter inputs, or run {Path(__file__).name} --write")
        return 1
    print(f"{len(found)} known gaps, none new")
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
