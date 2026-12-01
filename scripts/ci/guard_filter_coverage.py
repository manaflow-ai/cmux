#!/usr/bin/env python3
"""Every file a cmux-next guard step reads is one the route that runs it on a pull request takes.

hosted#1651: cmux#60636 moved the cmux-machine-channel-point.sh call into scripts/ci/linux-release-sign.sh (which
tests/test_cmux_tui_feat_publish_order.py reads), and cmux#60912 capped a gh wait that tests/test_gh_budget_wait.py
reads. Both PRs showed "cmux-next guards / release-notary guards at the tip" SKIPPED and merged green, then the push
went red: the routes deciding whether a pull request runs a guard were globs kept by hand, and the guards' reads
had moved past them.

scripts/ci/guard_read_paths.py says what each ci-guards.yml step reads (reads(step)). This checks those reads
against every route that runs the step on a pull request:

- pr-pipeline.yml's steps (ci/steps.toml, under --pr-scope): guard-steps-reached for every step, nightly-guards
  for a release-notary one (ROUTES);
- cmux-next-guards.yml's release-notary job, which runs when detect_linux_guard_changes.release_notary_input
  takes a changed path (a release-notary step only).

A read no route takes is a gap: a pull request can change it with the guard skipped. A glob read is taken when the
glob itself and every tracked file it matches are.

Today's gaps are a ratchet, ci/guard-filter-gaps.txt (one `step<TAB>read` a line, written by --write):
tests/test_guard_filter_coverage.py fails on a gap the file does not list (a new read or a narrowed route: route
it, or list it on purpose with --write) and on a listed gap that has closed (shrink the file with --write). Its
fixture replays the cmux#60636 miss.

    scripts/ci/guard_filter_coverage.py            print new and closed gaps; exit 1 on any
    scripts/ci/guard_filter_coverage.py --write    rewrite ci/guard-filter-gaps.txt
"""
from __future__ import annotations

import re
import subprocess
import sys
from collections.abc import Callable, Iterable
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(Path(__file__).resolve().parent))

import ci_steps  # noqa: E402

RELEASE_NOTARY = "release-notary"
# The ci/steps.toml steps that run a ci-guards.yml step on a pull request, by its group ("*": every group).
ROUTES: dict[str, tuple[str, ...]] = {
    "*": ("guard-steps-reached",),
    RELEASE_NOTARY: ("nightly-guards",),
}
GLOB_CHARS = re.compile(r"[*?\[]")

# A route: whether a pull request changing this one path runs the guard.
Route = Callable[[str], bool]


def step_route(step: ci_steps.Step) -> Route:
    """ci_steps.routed(step, [path], pr_scope=True), with the step's globs compiled once into one pattern:
    guard-steps-reached's inputs are thousands of reads (ci/guard-reads.txt), and routed() compiles each glob on
    every call. tests/test_guard_filter_coverage.py checks the two agree on every tracked path."""
    narrow = step.pr_scope and not step.nightly and not step.land_gate
    if not step.inputs:
        return lambda path: True
    globs = [g for g in step.inputs if not narrow or ci_steps.named_input(g)]
    combined = re.compile("|".join(f"(?:{ci_steps.glob_pattern(g).pattern})" for g in globs) or "(?!)")
    ignored = [(g.startswith("!"), ci_steps.glob_pattern(g.lstrip("!"))) for g in reversed(step.ignore)]

    def route(path: str) -> bool:
        if (not narrow and path in ci_steps.PIPELINE_PATHS) or ci_steps.step_file(path) == step.name:
            return True
        if not combined.match(path):
            return False
        return next((back for back, i in ignored if i.match(path)), True)

    return route


def release_notary_job_route() -> Route:
    import detect_linux_guard_changes  # noqa: PLC0415

    return detect_linux_guard_changes.release_notary_input


def routes_for(group: str, table: ci_steps.Table, routes: dict[str, tuple[str, ...]] = ROUTES,
               with_job: bool = True) -> dict[str, Route]:
    """{route name: route} for a ci-guards.yml group. A step the table lacks is no route (its reads are gaps)."""
    out = {name: step_route(table.steps[name])
           for name in (*routes.get("*", ()), *routes.get(group, ())) if name in table.steps}
    if with_job and group == RELEASE_NOTARY:
        out["cmux-next-guards.yml release-notary"] = release_notary_job_route()
    return out


def tracked(root: Path = ROOT) -> list[str]:
    out = subprocess.run(["git", "-C", str(root), "ls-files", "-z"], capture_output=True, check=True).stdout
    return [p for p in out.decode("utf-8", "surrogateescape").split("\0") if p]


def expand(read: str, files: Iterable[str]) -> list[str]:
    """The paths a read stands for: itself, and for a glob every tracked file it matches."""
    if not GLOB_CHARS.search(read):
        return [read]
    pattern = ci_steps.glob_pattern(read)
    return [read, *(path for path in files if pattern.match(path))]


def gaps(reads: Iterable[str], routes: dict[str, Route], files: Iterable[str],
         cache: dict | None = None) -> list[str]:
    """The reads with a path no route takes. CACHE, shared by callers with the same ROUTES, keeps each read's
    verdict (all_gaps: one per ci-guards.yml group, so a read many steps share is judged once)."""
    files = files if isinstance(files, list) else list(files)
    cache = {} if cache is None else cache

    def escapes(read: str) -> bool:
        if read not in cache:
            cache[read] = any(not any(route(path) for route in routes.values()) for path in expand(read, files))
        return cache[read]

    return sorted(read for read in set(reads) if escapes(read))


def all_gaps(root: Path = ROOT) -> list[tuple[str, str]]:
    """(step, read) for every gap in ROOT's ci-guards.yml steps."""
    import guard_read_paths  # noqa: PLC0415

    table = ci_steps.load()
    files = tracked(root)
    out: list[tuple[str, str]] = []
    by_group: dict[str, tuple[dict[str, Route], dict]] = {}
    for name, (group, _step) in guard_read_paths._steps(root).items():
        routes, cache = by_group.setdefault(group or "", (routes_for(group or "", table), {}))
        out += [(name, read) for read in gaps(guard_read_paths.reads(name, root), routes, files, cache)]
    return sorted(out)


GAPS = "ci/guard-filter-gaps.txt"
HEADER = """\
# Generated by scripts/ci/guard_filter_coverage.py --write: each ci-guards.yml step's reads
# (scripts/ci/guard_read_paths.py) that no pull-request route takes (ci/steps.toml guard-steps-reached and
# nightly-guards, cmux-next-guards.yml's release-notary job). A pull request can change one with the guard skipped
# (hosted#1651). tests/test_guard_filter_coverage.py fails on a gap not listed here and on a closed one.
"""


def render(found: list[tuple[str, str]]) -> str:
    return HEADER + "".join(f"{step}\t{read}\n" for step, read in sorted(found))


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
        print(f"new gap: {step!r} reads {read}, and no pull-request route runs it on a change there")
    for step, read in closed:
        print(f"closed: {step!r} {read} is routed now; drop it with --write")
    if new or closed:
        print("route a new gap (scripts/ci/guard_read_paths.py --write, or the route's ci/steps.toml inputs), "
              f"or run {Path(__file__).name} --write")
        return 1
    print(f"{len(found)} listed gaps, none new")
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
