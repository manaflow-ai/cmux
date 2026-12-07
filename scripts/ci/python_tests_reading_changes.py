#!/usr/bin/env python3
"""Run the Python tests that read a file this change edits: python_tests_reading_changes.py [--paths-file F] [--list]

A pull request that edits a file a Python test reads (a workflow's matrix, docs/privacy.md's generated table) but
not the test, and routes no step that runs the test, merges green and reds the base: #66350 (ci-web.yml's shard
matrix, tests/test_ci_step_table.py) and #66095 (docs/privacy.md, tests/test_egress_gate.py). ci/steps.toml `inputs`
are kept by hand and drift from what the tests read; this step derives the map instead, where it is used: the map
(INPUTS, the step's `inputs_from`) is built from the tree by ci_steps.load (derived_inputs), never committed. A
committed copy drifted on every base merge and refused the pull request until someone ran --write by hand (Leo,
2026-10-21: "don't commit generatable files"; cmuxterm-hq RFD 0048). scripts/ci/focused_tests.py
selects, for each changed path, the tests that name it, import it, or read it (a path or an enumerated folder they
spell, through the tests/ helpers they import: test_reads()), and this runs the selected linux-guard ones.
Detector: tests/test_python_tests_reading_changes.py fails when a test reading a file is not selected for it.

The change comes from $CI_PATHS_FILE (ci/run sets it), --paths-file, or the merge commit's diff against its first
parent. Nothing selected is a pass.
"""
from __future__ import annotations

import argparse
import os
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))
import focused_tests  # noqa: E402

LANE = "linux-guard"
# The step's `inputs_from`: every path a linux-guard test reads. Built, gitignored; ci_steps.BUILT_INPUTS names the
# function that builds it. --write writes it for a look; nothing reads the file.
INPUTS = "ci/test-reads.txt"


def derived_inputs(root: Path = ROOT) -> list[str]:
    """The globs the step routes on: a file a linux-guard test reads, `dir/**` for a small folder it enumerates."""
    corpus = focused_tests.python_tests(root)
    registry = focused_tests.lanes(root)
    # Only the module index, from git's listing: no scripts/ file is read, so a route job's sparse checkout
    # (ci_steps.BUILT_INPUTS_SPARSE) derives the same list as a full one.
    reads = focused_tests.test_reads(root, corpus, focused_tests.python_modules(root))
    paths = set().union(*(found for test, found in reads.items() if registry.get(test, ("",))[0] == LANE))
    files = set(focused_tests.tracked(root, "."))
    return sorted(f"{p}/**" if ((p not in files) if files else (root / p).is_dir()) else p for p in paths)


def render(root: Path = ROOT) -> str:
    return ("# Built by scripts/ci/python_tests_reading_changes.py --write, for a look (gitignored): every file (and\n"
            "# small folder, as dir/**) a linux-guard Python test reads. ci_steps.load builds the same list for\n"
            "# python-tests-reading-changes' `inputs_from`; nothing reads this file.\n"
            + "".join(f"{g}\n" for g in derived_inputs(root)))


def changed(paths_file: str | None) -> list[str]:
    if paths_file and Path(paths_file).is_file():
        return sorted({line.strip() for line in Path(paths_file).read_text().splitlines() if line.strip()})
    return focused_tests.changed_files(ROOT, "HEAD^1", "HEAD")


def select(files: list[str], root: Path = ROOT) -> list[dict]:
    plan = focused_tests.plan(root, files)
    return [t for t in plan["python"] if t["lane"] == LANE]


# On a feat-cmux-next push, ci/run routes by the paths changed since the last green tip, and while the base is red
# that is days of merges: run 47606704451 (2026-12-06) selected about 800 tests, ran past the step's 900 s with 4
# reported, and left the base with no verdict on any of them. A pull request that touches .github/workflows then
# fails python-tests-reading-changes on tests red on the base (cmux#75381: test_ci_change_areas,
# test_ci_api_call_log_bootstrap, test_ci_checkout_lean, test_ci_cargo_delta_matched_entry), and base_red_excuse
# finds no base red to compare with, because the base run never reached them. Past CAP tests a push runs the tests
# its own merge reaches instead (HEAD^1..HEAD, what that pull request's own step ran; a merge that touches one
# workflow selects about 185), so each merge's readers get a base verdict and the merge that breaks one goes red on
# the base, under its own commit.
CAP = 250


def base_push_files(event: str, files: list[str], tests: list[dict], own: list[str],
                    cap: int = CAP) -> list[str] | None:
    """The paths a push run should select from instead of FILES, or None to keep them: a push whose FILES select more
    than CAP tests takes its own merge's paths OWN."""
    if event == "pull_request" or len(tests) <= cap or not own:
        return None
    return own


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--paths-file", default=os.environ.get("CI_PATHS_FILE"))
    parser.add_argument("--write", action="store_true", help=f"write {INPUTS} (gitignored) for a look")
    parser.add_argument("--list", action="store_true", help="print the selection, run nothing")
    args = parser.parse_args(argv)
    if args.write:
        (ROOT / INPUTS).write_text(render(), encoding="utf-8")
        return 0
    files = changed(args.paths_file)
    tests = select(files)
    event = os.environ.get("GITHUB_EVENT_NAME", "pull_request")
    if event != "pull_request" and len(tests) > CAP:
        own = base_push_files(event, files, tests, focused_tests.changed_files(ROOT, "HEAD^1", "HEAD"))
        if own is not None:
            print(f"{len(files)} path(s) since the last green tip select {len(tests)} {LANE} tests, past the {CAP} "
                  f"a {event} run finishes in the step's time: selecting from this merge's own {len(own)} path(s)")
            files, tests = own, select(own)
    for t in tests:
        print(f"{t['path']}  <- {t['why']}")
    print(f"{len(files)} changed path(s) select {len(tests)} {LANE} test(s)")
    if args.list or not tests:
        return 0
    cmd = [sys.executable, str(ROOT / "scripts/ci/run_python_test_lane.py"), "--lane", LANE,
           "--jobs", str(max(1, min(8, os.cpu_count() or 1)))]
    for t in tests:
        cmd += ["--path", t["path"]]
    return subprocess.run(cmd, cwd=ROOT).returncode


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
