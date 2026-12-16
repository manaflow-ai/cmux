#!/usr/bin/env python3
"""Every registered test resolves to a runner in the router's model of where tests run.

The helper walk (ci_helper_areas in detect_ci_change_areas.py) places a test by where it runs: the
jobs of ci.yml's workflows and the step table's steps (load_macos_job_test_references), or its
registry lane. Three base reds in a row (2026-12-12: an unregistered test a guard test imports, a
hand-run script's list, a ci/steps.toml step) came from one gap: a test the model could not place made
every helper it names every area. This checks the model over the whole tree at once: each entry of
tests/test-execution.toml and tests/test-execution.d/*.toml is in a lane no Mac job runs, is named by a
job or step the model reads, or is in a lane some workflow or step runs (run_python_test_lane.py
--lane LANE). A new lane nothing runs, or a model that loses a runner, fails here instead of
routing every helper to every area.
"""
import pathlib
import re
import subprocess
import sys
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[1]
if str(ROOT) not in sys.path:
    sys.path.insert(0, str(ROOT))
import detect_ci_change_areas as module  # noqa: E402

# The repository this scripts/ci copy sits in: <repo>/scripts/ci/tests/this file.
REPO = pathlib.Path(__file__).resolve().parents[3]
_LANE_RUN_RE = re.compile(r"run_python_test_lane\.py[^\n]*")
_LANE_ARG_RE = re.compile(r"--lane[ =]+[\"']?([A-Za-z0-9_-]+)")


def _tracked(*pathspecs: str) -> list[str]:
    result = subprocess.run(
        ["git", "-C", str(REPO), "ls-files", "--", *pathspecs], capture_output=True, text=True, check=True
    )
    return result.stdout.splitlines()


def lanes_some_runner_runs(root: pathlib.Path) -> set[str]:
    """The lanes a workflow or a step of the step table hands to run_python_test_lane.py."""
    lanes: set[str] = set()
    for relative in _tracked(".github/workflows", "ci/steps.toml", "ci/steps.d"):
        try:
            text = (root / relative).read_text(encoding="utf-8", errors="replace")
        except OSError:
            continue
        for command in _LANE_RUN_RE.findall(module._without_comments(text)):
            lanes.update(_LANE_ARG_RE.findall(command))
    return lanes


def unresolved_registered_tests(root: pathlib.Path) -> list[str]:
    references = module.load_macos_job_test_references(root)
    if references is None:
        return ["the router could not read where tests run (load_macos_job_test_references is None)"]
    _, everywhere = references
    entries = module._test_registry_entries(module._test_registry_text(root))
    run_lanes = lanes_some_runner_runs(root)
    unresolved = []
    for entry in entries:
        path, lane = entry.get("path"), entry.get("lane")
        if lane in module._TEST_REGISTRY_INERT_LANES or path in everywhere or lane in run_lanes:
            continue
        unresolved.append(f"{path} (lane {lane!r})")
    return sorted(set(unresolved))


class RegisteredTestsResolveToARunner(unittest.TestCase):
    def setUp(self):
        if not (REPO / "tests").is_dir() or not (REPO / ".github" / "workflows").is_dir():
            self.skipTest("not inside the product checkout")

    def test_every_registered_test_resolves_to_a_runner(self):
        unresolved = unresolved_registered_tests(REPO)
        self.assertEqual(
            unresolved, [],
            "These registered tests run nowhere the CI change-area router can see, so every helper they "
            "name routes to every area. Run them from a workflow or ci/steps.toml step, or put them in a "
            "lane run_python_test_lane.py runs:\n  " + "\n  ".join(unresolved),
        )

    def test_the_mac_shell_lanes_resolve_to_ci_macos(self):
        # The lanes ci-macos.yml runs today; losing them from the model would hide every Mac lane test.
        self.assertTrue({"macos-shell", "macos-cli-no-socket"} <= lanes_some_runner_runs(REPO),
                        lanes_some_runner_runs(REPO))


if __name__ == "__main__":
    unittest.main()
