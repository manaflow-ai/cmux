#!/usr/bin/env python3
"""admit-nightly-next-source stops waiting on another run's reservation once its commit is in the appcasts.

RFD 0021 (What a NEXT nightly waits on, Option 4: bounded queues). The signer reservation is per source, so a run
that waits on it is waiting on another run that builds the same commit. Run 48146752548 (2026-12-08) waited 72 min
under the 6 h bound and then found its commit already published. This runs the step's own script with stand-ins:
an acquire that never returns and an appcast check that says published on its Nth call.

Run: python3 tests/test_nightly_admission_stops_when_published.py (about 5 s, no network).
"""

from __future__ import annotations

import functools
import multiprocessing
import os
import pathlib
import shutil
import subprocess
import sys
import tempfile
import threading
import time
import unittest

import yaml

ROOT = pathlib.Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github/workflows/nightly.yml"
SCRIPT = ".github/scripts/nightly/admit-nightly-next-source.sh"


_YAML_SAFE_LOADER = getattr(yaml, "CSafeLoader", yaml.SafeLoader)


@functools.lru_cache(maxsize=1)
def _workflow_jobs() -> dict:
    return yaml.load(WORKFLOW.read_text(encoding="utf-8"), Loader=_YAML_SAFE_LOADER)["jobs"]


def admit_step() -> dict:
    jobs = _workflow_jobs()
    return next(s for s in jobs["admit-nightly-next-source"]["steps"] if s.get("id") == "acquire")


def _usable_cpus() -> int:
    try:
        return len(os.sched_getaffinity(0))
    except (AttributeError, OSError):
        return os.cpu_count() or 1


_FORK_RESULTS: dict[tuple[str, str], tuple[str, str] | None] = {}
_FORK_CLASSES: dict[str, type[unittest.TestCase]] = {}


def _fork_case(fn):
    @functools.wraps(fn)
    def wrapper(self):
        if getattr(self, "_running_in_pool", False):
            return fn(self)
        key = (type(self).__name__, fn.__name__)
        if key not in _FORK_RESULTS:
            return fn(self)
        outcome = _FORK_RESULTS[key]
        if outcome is not None:
            kind, detail = outcome
            if kind == "skip":
                self.skipTest(detail)
            self.fail(detail)

    wrapper._is_fork_case = True
    return wrapper


def _run_fork_case(item):
    cls_name, method_name = item
    cls = _FORK_CLASSES[cls_name]
    inst = cls(methodName=method_name)
    inst._running_in_pool = True
    res = unittest.TestResult()
    inst.run(res)
    if res.skipped:
        return item, ("skip", res.skipped[0][1])
    problems = [f"{test}\n{tb}" for test, tb in (*res.failures, *res.errors)]
    if problems:
        return item, ("fail", "\n".join(problems))
    return item, None


def _run_cases_in_fork_pool(*classes: type[unittest.TestCase]) -> None:
    if sys.platform == "win32" or threading.active_count() != 1:
        return
    if getattr(sys.modules.get(__name__), "_run_fork_case", None) is not _run_fork_case:
        return
    items = []
    for cls in classes:
        _FORK_CLASSES[cls.__name__] = cls
        for name, val in vars(cls).items():
            if getattr(val, "_is_fork_case", False) and (cls.__name__, name) not in _FORK_RESULTS:
                items.append((cls.__name__, name))
    if len(items) < 2:
        return
    workers = min(len(items), _usable_cpus())
    if workers < 2:
        return
    try:
        ctx = multiprocessing.get_context("fork")
    except ValueError:
        return
    try:
        pool = ctx.Pool(processes=workers)
    except (OSError, ValueError):
        return
    try:
        results = pool.map(_run_fork_case, items)
        pool.close()
        pool.join()
    except BaseException:
        pool.terminate()
        pool.join()
        raise
    for key, outcome in results:
        _FORK_RESULTS[key] = outcome



class AdmissionStopsWhenPublished(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        _workflow_jobs()
        _run_cases_in_fork_pool(cls)

    def setUp(self) -> None:
        if not getattr(self, "_running_in_pool", False) and (type(self).__name__, self._testMethodName) in _FORK_RESULTS:
            return
        self.tmp = pathlib.Path(tempfile.mkdtemp())
        ci = self.tmp / "scripts/ci"
        ci.mkdir(parents=True)
        (self.tmp / SCRIPT).parent.mkdir(parents=True)
        shutil.copy(ROOT / SCRIPT, self.tmp / SCRIPT)
        (ci / "timeout.sh").write_text('#!/bin/bash\nshift\nexec "$@"\n')
        # acquire: never returns unless ACQUIRE_RETURNS says so; release: records that it ran.
        (ci / "nightly_next_signer_admission.py").write_text(
            "import os, sys, time\n"
            "log = os.environ['LOG']\n"
            "open(log, 'a').write(sys.argv[1] + '\\n')\n"
            "if sys.argv[1] == 'acquire' and not os.environ.get('ACQUIRE_RETURNS'):\n"
            "    time.sleep(600)\n")
        # same_sha: published on call PUBLISHED_ON (1-based), never when it is 0.
        (ci / "nightly_next_same_sha.py").write_text(
            "import os, sys\n"
            "count = os.environ['COUNT']\n"
            "n = int(open(count).read() or 0) + 1 if os.path.exists(count) else 1\n"
            "open(count, 'w').write(str(n))\n"
            "on = int(os.environ['PUBLISHED_ON'])\n"
            "sys.exit(0 if on and n >= on else 1)\n")
        self.out = self.tmp / "out"
        self.log = self.tmp / "log"

    def tearDown(self) -> None:
        if hasattr(self, "tmp"):
            shutil.rmtree(self.tmp, ignore_errors=True)

    def run_step(self, published_on: int, **env: str) -> tuple[subprocess.CompletedProcess, float]:
        step = admit_step()
        full = {**os.environ, **{k: str(v) for k, v in step["env"].items() if "secrets." not in str(v) and "needs." not in str(v)},
                "BUILD_SHA": "a" * 40, "FORCE_BUILD": "false", "GITHUB_OUTPUT": str(self.out), "GITHUB_RUN_ATTEMPT": "1",
                "LOG": str(self.log), "COUNT": str(self.tmp / "count"), "PUBLISHED_ON": str(published_on),
                "ADMIT_PUBLISHED_EVERY_S": "1", **env}
        began = time.monotonic()
        out = subprocess.run(["bash", "-c", step["run"]], cwd=self.tmp, env=full, capture_output=True, text=True, timeout=60)
        return out, time.monotonic() - began

    @_fork_case
    def test_the_wait_stops_once_the_holder_publishes_this_commit(self) -> None:
        out, took = self.run_step(published_on=3)
        self.assertEqual(out.returncode, 0, out.stdout + out.stderr)
        self.assertIn("published=true", self.out.read_text())
        self.assertLess(took, 30, "it stopped at the appcast check, not at the acquire's own bound")
        self.assertEqual(self.log.read_text().split(), ["acquire", "release"])

    @_fork_case
    def test_an_already_published_commit_never_waits(self) -> None:
        out, _ = self.run_step(published_on=1)
        self.assertEqual(out.returncode, 0, out.stdout + out.stderr)
        self.assertIn("published=true", self.out.read_text())
        self.assertNotIn("acquire", self.log.read_text().split())

    @_fork_case
    def test_an_acquired_unpublished_source_builds(self) -> None:
        out, _ = self.run_step(published_on=0, ACQUIRE_RETURNS="1")
        self.assertEqual(out.returncode, 0, out.stdout + out.stderr)
        self.assertEqual(self.out.read_text().strip(), "attempt=1")

    @_fork_case
    def test_a_forced_build_never_skips(self) -> None:
        out, _ = self.run_step(published_on=1, ACQUIRE_RETURNS="1", FORCE_BUILD="true")
        self.assertEqual(out.returncode, 0, out.stdout + out.stderr)
        self.assertEqual(self.out.read_text().strip(), "attempt=1")

    @_fork_case
    def test_the_signer_adopts_before_the_source_checkout(self) -> None:
        # Run 48646178232 failed with an empty source checkout and prepared publication tooling.
        jobs = _workflow_jobs()
        steps = jobs["nightly-next-one"]["steps"]
        adopt = next(step for step in steps if step.get("id") == "adopt-source")
        warm_checkout = next(step for step in steps if step.get("name") == "Checkout build ref (warm nightly-next builder)")
        self.assertLess(steps.index(adopt), steps.index(warm_checkout))
        with tempfile.TemporaryDirectory() as empty_workspace:
            workspace = pathlib.Path(empty_workspace)
            tooling = workspace / ".publish-tooling/scripts"
            helper = pathlib.Path("ci/nightly-steps/inline-25-adopt-the-nightly-build-source.sh")
            (tooling / helper).parent.mkdir(parents=True)
            shutil.copyfile(ROOT / "scripts" / helper, tooling / helper)
            (tooling / "ci/nightly_next_signer_admission.py").write_text(
                'import sys\nassert sys.argv[1:] == ["adopt", "--job-id", "42"]\nprint("adopted")\n')
            env = {**os.environ, "PUBLISH_TOOLING": str(tooling), "ADMITTED_ATTEMPT": "1",
                   "GITHUB_RUN_ATTEMPT": "1", "SIGNER_JOB_ID": "42"}
            run = subprocess.run(["bash", "-ec", adopt["run"]], cwd=workspace, env=env,
                                 capture_output=True, text=True, timeout=10)
            self.assertEqual(run.returncode, 0, run.stderr)
            self.assertEqual(run.stdout.strip(), "adopted")

    @_fork_case
    def test_the_step_cites_rfd_0021_and_keeps_the_6_h_bound(self) -> None:
        self.assertEqual(admit_step()["run"].strip(), f"bash {SCRIPT}")
        self.assertIn("acquire --wait-seconds 21600 --public-owner-status", (ROOT / SCRIPT).read_text(encoding="utf-8"))
        self.assertIn("RFD 0021", (ROOT / SCRIPT).read_text(encoding="utf-8"))


if __name__ == "__main__":
    unittest.main()
