#!/usr/bin/env python3
"""scripts/ci/run-checks-concurrently.sh runs the cmux-next checks job's script tests a few at a time.

The step ran 72 scripts one after another for 203 s of the job's 6 min, two of
them 55 s and 42 s (job 118379816214). Run concurrently, the step takes about as
long as its slowest script; every script still runs, its output still prints
whole and in order, and any failure fails the step by name.
"""
from __future__ import annotations

import os
import re
import shutil
import subprocess
import tempfile
import time
import unittest
import multiprocessing
import threading
from pathlib import Path

import sys

import yaml

sys.path.insert(0, str(Path(__file__).resolve().parent))
from cmux_next_step_text import inline_steps  # noqa: E402
import busy_host  # noqa: E402

ROOT = Path(__file__).resolve().parents[1]
RUNNER = ROOT / "scripts/ci/run-checks-concurrently.sh"
WORKFLOW = ROOT / ".github/workflows/cmux-next.yml"
_YAML_LOADER = getattr(yaml, "CSafeLoader", yaml.SafeLoader)
_WORKFLOW_DOC_CACHE: tuple[tuple[str, int, int], dict] | None = None


def _workflow_doc() -> dict:
    global _WORKFLOW_DOC_CACHE
    st = WORKFLOW.stat()
    key = (str(WORKFLOW), st.st_mtime_ns, st.st_size)
    if _WORKFLOW_DOC_CACHE is None or _WORKFLOW_DOC_CACHE[0] != key:
        _WORKFLOW_DOC_CACHE = (key, yaml.load(inline_steps(WORKFLOW.read_text(encoding="utf-8")), Loader=_YAML_LOADER))
    return _WORKFLOW_DOC_CACHE[1]


def run(commands: str, *args: str, budget: str | None = None) -> subprocess.CompletedProcess:
    env = {key: value for key, value in os.environ.items() if key != "CMUX_CI_CPU_BUDGET"}
    if budget is not None:
        env["CMUX_CI_CPU_BUDGET"] = budget
    return busy_host.run(["bash", str(RUNNER), *args], input=commands, capture_output=True,
                         text=True, hang_guard=60, cwd=ROOT, env=env)


class RunChecksConcurrently(unittest.TestCase):
    def test_runs_commands_at_the_same_time(self):
        with busy_host.StallWatch() as watch:
            result = run("sleep 0.3\nsleep 0.3\nsleep 0.3\nsleep 0.3\n", "--jobs", "4")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertLess(watch.running(), 3.5)

    def test_a_long_command_does_not_hold_the_other_slots(self):
        # The pool waited on its oldest command before starting the next: behind a 250 s check the other three
        # slots of a 4-wide pool sat idle, and job 150670283691's 2474 s of checks ran past its 1457 s deadline
        # (four checks "timed out at the pool deadline after 1s"). A slot frees when any command ends.
        #
        # Proved by order, not by elapsed seconds: the long command cannot end until all six short commands
        # queued behind it have ended. In a 2-wide pool they can only run in the second slot while the long one
        # holds the first. A pool that waits on its oldest command never starts the second short command, so the
        # long one gives up and fails. A 9 s wall-clock bound here read 9.23 s on a loaded runner with the code
        # fine (cmux#84923, job 153133210027); a slow host now only makes this test take longer.
        shorts = 6
        with tempfile.TemporaryDirectory() as tmp:
            events = Path(tmp, "events")
            done = Path(tmp, "done")
            done.mkdir()
            # Its give-up bound is a hang bound for the broken pool only: 600 polls, at least 60 s of waiting.
            long = (f'n=0; while [ "$(ls {done} | wc -l)" -lt {shorts} ]; do n=$((n+1)); '
                    f'if [ "$n" -ge 600 ]; then echo "long gave up: the short commands never ran beside it"; '
                    f'exit 1; fi; sleep 0.1; done; echo long-end >> {events}')
            short = [f"echo short-end >> {events}; touch {done}/{i}" for i in range(shorts)]
            env = {key: value for key, value in os.environ.items() if key != "CMUX_CI_CPU_BUDGET"}
            result = busy_host.run(["bash", str(RUNNER), "--jobs", "2"], input="\n".join([long, *short]) + "\n",
                                   capture_output=True, text=True, hang_guard=90, cwd=ROOT, env=env)
            order = events.read_text(encoding="utf-8").split() if events.exists() else []
        # A pool that holds the other slots fails here: the long command printed "long gave up" and exited 1.
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        # Every short command ended while the long one still held its slot.
        self.assertEqual(order, ["short-end"] * shorts + ["long-end"], result.stdout)

    def test_command_files_are_read_without_spawning_cat(self):
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            fake_bin = tmp_path / "bin"
            fake_bin.mkdir()
            marker = tmp_path / "cat-command-files"
            wrapper = fake_bin / "cat"
            wrapper.write_text(
                """#!/bin/sh
for arg in "$@"; do
  case "$arg" in
    *.cmd) printf '%s\\n' "$arg" >> "$CAT_MARKER"; exit 99 ;;
  esac
done
exec "$REAL_CAT" "$@"
""",
                encoding="utf-8",
            )
            wrapper.chmod(0o755)
            env = os.environ.copy()
            env["CAT_MARKER"] = str(marker)
            env["REAL_CAT"] = shutil.which("cat") or "/bin/cat"
            env["PATH"] = f"{fake_bin}{os.pathsep}{env['PATH']}"
            result = subprocess.run(
                ["bash", str(RUNNER), "--jobs", "1"],
                input="printf ok\\n",
                text=True,
                capture_output=True,
                env=env,
                check=False,
                cwd=ROOT,
            )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("printf ok", result.stdout)
        self.assertFalse(marker.exists(), marker.read_text(encoding="utf-8") if marker.exists() else "")

    def test_pool_does_not_depend_on_xargs_for_worker_dispatch(self):
        with tempfile.TemporaryDirectory() as tmp:
            fake_bin = Path(tmp) / "bin"
            fake_bin.mkdir()
            wrapper = fake_bin / "xargs"
            wrapper.write_text("#!/bin/sh\\nexit 99\\n", encoding="utf-8")
            wrapper.chmod(0o755)
            env = os.environ.copy()
            env["PATH"] = f"{fake_bin}{os.pathsep}{env['PATH']}"
            result = subprocess.run(
                ["bash", str(RUNNER), "--jobs", "1"],
                input="printf ok\\n",
                text=True,
                capture_output=True,
                env=env,
                check=False,
                cwd=ROOT,
            )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("printf ok", result.stdout)

    def test_prints_each_output_whole_in_input_order(self):
        result = run("sleep 0.25; echo first\necho second\n", "--jobs", "2")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertLess(result.stdout.index("first"), result.stdout.index("second"))
        self.assertIn("::group::sleep 0.25; echo first: ok", result.stdout)

    def test_a_failure_fails_by_name_and_the_rest_still_run(self):
        result = run("echo before\nexit 3\necho after\n", "--jobs", "1")
        self.assertEqual(result.returncode, 1)
        self.assertIn("after", result.stdout)
        self.assertIn("::error title=check failed::exit 3", result.stdout)
        self.assertIn("2 passed, 1 failed", result.stdout)

    def test_a_passing_commands_error_lines_print_inert_and_a_failing_ones_stay_live(self):
        # cmux#45463: a passing script test printed a fixture `::error::` line; the runner made it a live
        # `##[error]`, so the Script tests step read as errored and merge_hold quoted that fixture as the red
        # (hq docs/handbook/red-quoted-from-a-passing-step.md). A passing command's error lines print as text
        # between ::stop-commands:: and its resume token; a failing command's stay live, and warnings stay live.
        result = run("printf '::error::fixture says no\\n::warning::kept live\\nfine\\n'\n"
                     "printf '::error::real red\\n'; exit 4\n", "--jobs", "1")
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        lines = result.stdout.splitlines()
        live = None
        for line in lines:
            if live is None and line.startswith("::stop-commands::"):
                live = "::" + line[len("::stop-commands::"):] + "::"
                continue
            if live is not None and line == live:
                live = None
                continue
            if live is None:
                self.assertNotEqual(line, "::error::fixture says no", result.stdout)
        self.assertIsNone(live, "a stop-commands block was never resumed:\n" + result.stdout)
        self.assertIn("::error::fixture says no", lines)
        self.assertIn("::warning::kept live", lines)
        index = lines.index("::error::fixture says no")
        self.assertTrue(lines[index - 1].startswith("::stop-commands::check-pool-inert-"), result.stdout)
        self.assertEqual(lines[index + 1], "::" + lines[index - 1][len("::stop-commands::"):] + "::")
        # The failing command's own line is live in its group and again in the summary at the end.
        real = [i for i, line in enumerate(lines) if line == "::error::real red"]
        self.assertEqual(len(real), 2, result.stdout)
        for i in real:
            self.assertFalse(lines[i - 1].startswith("::stop-commands::"), result.stdout)

    def test_the_job_cpu_share_caps_the_pool(self):
        # A mini's runner hook grants a job its cores (CMUX_CI_CPU_BUDGET). The checks job asked for one check per
        # core of the whole 14-core mini while it held 5 (job 131984422217: prepush gate 693 s there, 238 s on a
        # 16 vCPU Linux runner), so the pool runs no wider than the grant.
        result = run("echo a\necho b\necho c\n", "--jobs", "14", budget="2")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("3 checks, 2 at a time", result.stdout)
        self.assertIn("CMUX_CI_CPU_BUDGET=2 caps the pool at 2 (was 14)", result.stdout)
        # A narrower --jobs, an unset or a malformed budget keep --jobs
        self.assertIn("3 checks, 1 at a time", run("echo a\necho b\necho c\n", "--jobs", "1", budget="4").stdout)
        self.assertIn("3 checks, 3 at a time", run("echo a\necho b\necho c\n", "--jobs", "3").stdout)
        self.assertIn("3 checks, 3 at a time", run("echo a\necho b\necho c\n", "--jobs", "3", budget="x").stdout)

    def test_the_checks_job_starts_the_prepush_gate_first(self):
        # The prepush gate suite is the pool's longest command (238 s on Linux, 693 s on a mini): started first, a
        # pool as narrow as the job's share does not leave it for last.
        document = _workflow_doc()
        start = next(s for s in document["jobs"]["checks"]["steps"]
                     if "run-checks-concurrently.sh --start" in str(s.get("run", "")))
        listed = re.search(r"< (scripts/ci/\S+)\s*$", start["run"], re.M)
        self.assertIsNotNone(listed, "the start reads its check list from a file under scripts/ci/")
        commands = [line.strip() for line in (ROOT / listed.group(1)).read_text(encoding="utf-8").splitlines()
                    if line.strip() and not line.strip().startswith(("[", "#"))]
        # Its four parts (tests/unittest_shard.py; tests/test_unittest_shard.py) start first, each once.
        parts = [f"python3 tests/test_cmux_next_prepush_gate.py --shard {i}/4" for i in range(1, 5)]
        self.assertEqual(commands[:4], parts)
        self.assertEqual([c for c in commands if "test_cmux_next_prepush_gate.py" in c], parts)

    def test_a_command_that_deletes_the_workspace_repository_fails_by_name(self):
        # Runs 45871176600 and 45884200942: a test ran a workflow step body with the job's environment, its
        # `rm -rf "$GITHUB_WORKSPACE/.git"` deleted the checkout's repository mid-pool, and ~20 checks failed with
        # "not a git repository" and nothing named the deleter. A command the repository was there for and is
        # gone after fails and says so; one that leaves it is untouched, and one that starts without it is not blamed.
        with tempfile.TemporaryDirectory() as workspace:
            (Path(workspace) / ".git").mkdir()
            env = {key: value for key, value in os.environ.items() if key != "CMUX_CI_CPU_BUDGET"}
            env["GITHUB_WORKSPACE"] = workspace
            result = busy_host.run(["bash", str(RUNNER), "--jobs", "1"], input='true\nrm -rf "$GITHUB_WORKSPACE/.git"\ntrue\n',
                                    capture_output=True, text=True, hang_guard=60, cwd=ROOT, env=env)
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn('::error title=check failed::rm -rf "$GITHUB_WORKSPACE/.git"', result.stdout)
        self.assertIn(".git was deleted while this command ran", result.stdout)
        self.assertIn("2 passed, 1 failed", result.stdout)

    def test_skips_blank_lines_and_comments(self):
        result = run("\n  # a note\n  echo only\n")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("1 checks", result.stdout)

    def test_refuses_empty_input(self):
        self.assertEqual(run("# nothing\n").returncode, 2)

    def test_the_checks_job_runs_its_script_tests_through_it(self):
        document = _workflow_doc()
        checks = document["jobs"]["checks"]["steps"]
        step = next(step for step in checks if step.get("id") == "script-tests")
        self.assertIn('scripts/ci/run-checks-concurrently.sh --wait "$RUNNER_TEMP/background-checks" script-tests',
                      step["run"])
        # The background start lists them under the step's id, before that step.
        start = next(s for s in checks if "run-checks-concurrently.sh --start" in str(s.get("run", "")))
        self.assertLess(checks.index(start), checks.index(step))
        self.assertIn("""scripts/ci/run-checks-concurrently.sh --start "$RUNNER_TEMP/background-checks" """,
                      start["run"])
        list_file = re.search(r"< (scripts/ci/\S+)\s*$", start["run"], re.M)
        self.assertIsNotNone(list_file, "the start reads its check list from a file under scripts/ci/")
        listed = (ROOT / list_file.group(1)).read_text(encoding="utf-8").split("[script-tests]", 1)[1]
        # The waits these two assert run on a virtual clock, so the wide pool cannot slow them into a failure.
        for script in ("pin-cmux-tui-run-check.test.sh", "pin-cmux-tui-probe.test.sh"):
            self.assertIn(f"bash scripts/cmux-next/tests/{script}", listed.split("[", 1)[0])
            source = (ROOT / "scripts/cmux-next/tests" / script).read_text(encoding="utf-8")
            self.assertIn('fake_clock_install "$TMP/clock"', source)

class APoolDeadlineEndsInAVerdict(unittest.TestCase):
    """cmux#42669's checks job (job 132210422131, a fleet mini's runner 3) was cancelled at its 35 min cap inside
    "Tier routing": that step waited 8 min for its 7 background commands, which had run since 22:38:10, and the cap
    cancelled it at 23:05:55 with no line naming the command still running. A command past the pool's deadline
    stops, fails by name and says why, so the job reaches its verdict step before the cap."""

    def test_a_command_past_the_deadline_stops_and_fails_by_name(self):
        # Running time, not wall time (tests/busy_host.py): cmux#83455's run 49337719580 read 59.4 s here on an
        # overloaded runner with no verdict printed, since this bound came first. The verdict lines come first now,
        # and the bound (between the 2 s deadline and the 40 s sleep) counts only the time this test could run.
        with busy_host.StallWatch() as watch:
            result = run("sleep 40\necho fast\n", "--jobs", "2", "--deadline-at", str(int(time.time()) + 2))
        said = f"{watch.elapsed():.1f}s wall, {watch.stalled:.1f}s stalled\n{result.stdout}{result.stderr}"
        self.assertEqual(result.returncode, 1, said)
        self.assertIn("::group::echo fast: ok", result.stdout)
        self.assertIn("::error title=check failed::sleep 40", result.stdout)
        self.assertRegex(result.stdout, r"sleep 40: timed out at the pool deadline after \d+s")
        self.assertLess(watch.running(), 20, "the deadline did not stop the slow command: " + said)

    def test_a_command_still_queued_at_the_deadline_never_starts_and_fails_by_name(self):
        # It used to get a 1 s run, killed mid-test ("timed out at the pool deadline after 1s"), which read as the
        # test's own hang. It does not run at all, fails by name, and says the pool's width and backlog.
        result = run("sleep 40\necho late-ran\n", "--jobs", "1", "--deadline-at", str(int(time.time()) + 2))
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertRegex(result.stdout, r"::group::echo late-ran: not started by the pool deadline, \d+s")
        self.assertIn("::error title=check failed::echo late-ran", result.stdout)
        self.assertIn("still queued at 1 at a time", result.stdout)
        self.assertNotIn("\nlate-ran\n", result.stdout)

    def test_a_background_wait_ends_at_the_deadline_and_names_what_ran(self):
        with tempfile.TemporaryDirectory() as tmp:
            pool = Path(tmp, "pool")
            started = busy_host.run(
                # 5 s, not 2: on a loaded runner the start step took 1 s of a 2 s deadline, so the wait ended before
                # its first 1 s heartbeat and the still-running line never printed (job 146015851974). The code's
                # verdict was there; the window was too short to see the heartbeat.
                ["bash", str(RUNNER), "--start", str(pool), "--jobs", "2", "--deadline-at", str(int(time.time()) + 3)],
                input="[slow]\nsleep 40\n[quick]\necho quick\n", capture_output=True, text=True, hang_guard=30, cwd=ROOT)
            self.assertEqual(started.returncode, 0, started.stdout + started.stderr)
            with busy_host.StallWatch() as watch:
                waited = busy_host.run(["bash", str(RUNNER), "--wait", str(pool), "slow"], capture_output=True,
                                       text=True, hang_guard=60, cwd=ROOT, env={**os.environ, "CHECK_POOL_HEARTBEAT": "1"})
            self.assertLess(watch.running(), 20, "the wait outlived the pool deadline")
            self.assertEqual(waited.returncode, 1, waited.stdout + waited.stderr)
            # While it waits, it names the command still running (a cap cancel then shows which one).
            self.assertRegex(waited.stdout, r"slow: still running after \d+s: sleep 40")
            self.assertRegex(waited.stdout, r"sleep 40: timed out at the pool deadline after \d+s")
            quick = busy_host.run(["bash", str(RUNNER), "--wait", str(pool), "quick"], capture_output=True,
                                   text=True, hang_guard=30, cwd=ROOT)
            self.assertEqual(quick.returncode, 0, quick.stdout + quick.stderr)

    def test_no_deadline_keeps_a_command_running(self):
        result = run("sleep 0.5; echo late\n", "--jobs", "1")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("late", result.stdout)

    def test_the_checks_job_sets_a_deadline_inside_its_cap(self):
        document = _workflow_doc()
        job = document["jobs"]["checks"]
        start = next(s for s in job["steps"] if "run-checks-concurrently.sh --start" in str(s.get("run", "")))
        self.assertIn('--deadline-at "$deadline"', start["run"])
        # The step reads the job's own cap, never a copy of it that can drift.
        self.assertEqual(start["env"]["JOB_TIMEOUT_MINUTES"], job["timeout-minutes"])
        # The job clock starts when the runner writes the event file (Set up job), before the runner hook's wait.
        self.assertIn('"$GITHUB_EVENT_PATH"', start["run"])
        self.assertIn("POOL_TAIL_SECONDS", start["run"])


class AffectedSkipsWhatTheChangeCannotReach(unittest.TestCase):
    """--affected BASE: a command whose inputs the change leaves as they were passes as skipped, unrun."""

    # Exits 2 (its usage) when run, so a pass proves it was skipped; tracked, so its inputs are known.
    UNREACHED = "bash scripts/ci/timeout.sh"

    def test_an_unreached_command_is_skipped_and_an_unreadable_one_runs(self):
        # HEAD...HEAD changes nothing: the tracked script is unreached; `echo` is no test invocation, so it runs.
        result = run(f"{self.UNREACHED}\necho ran\n", "--jobs", "2", "--affected", "HEAD")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn(f"skipped (inputs unchanged): {self.UNREACHED}", result.stdout)
        self.assertIn("ran", result.stdout)
        self.assertIn("1 passed, 0 failed, 1 skipped (inputs unchanged)", result.stdout)

    def test_no_base_or_an_unreadable_one_runs_everything(self):
        for base in ("", "no-such-revision-xyz"):
            with self.subTest(base=base):
                result = run(f"{self.UNREACHED}\n", "--jobs", "1", "--affected", base)
                self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
                self.assertIn(f"::error title=check failed::{self.UNREACHED}", result.stdout)

    def test_a_name_whose_commands_all_skipped_waits_green(self):
        with tempfile.TemporaryDirectory() as tmp:
            pool = os.path.join(tmp, "pool")
            started = run(f"[a]\n{self.UNREACHED}\n[b]\necho b\n", "--start", pool, "--jobs", "2", "--affected", "HEAD")
            self.assertEqual(started.returncode, 0, started.stdout + started.stderr)
            self.assertIn("1 of 2 commands started", started.stdout)
            for name in ("a", "b"):
                waited = busy_host.run(["bash", str(RUNNER), "--wait", pool, name], capture_output=True, text=True,
                                        hang_guard=60, cwd=ROOT)
                self.assertEqual(waited.returncode, 0, waited.stdout + waited.stderr)


def _available_cpus():
    try:
        cpus = len(os.sched_getaffinity(0))
    except (AttributeError, OSError):
        cpus = os.cpu_count() or 1
    try:
        raw = Path("/sys/fs/cgroup/cpu.max").read_text(encoding="utf-8").strip().split()
        if len(raw) == 2 and raw[0] != "max":
            quota, period = int(raw[0]), int(raw[1])
            if quota > 0 and period > 0:
                cpus = min(cpus, max(1, (quota + period - 1) // period))
    except (OSError, ValueError):
        try:
            quota = int(Path("/sys/fs/cgroup/cpu/cpu.cfs_quota_us").read_text(encoding="utf-8").strip())
            period = int(Path("/sys/fs/cgroup/cpu/cpu.cfs_period_us").read_text(encoding="utf-8").strip())
            if quota > 0 and period > 0:
                cpus = min(cpus, max(1, (quota + period - 1) // period))
        except (OSError, ValueError):
            pass
    return max(1, cpus)


def _run_one_parallel_test(item):
    cls_name, method_name = item
    cls = globals()[cls_name]
    suite = unittest.TestSuite([cls(method_name)])
    result = unittest.TestResult()
    suite.run(result)
    return (
        result.testsRun,
        [(str(t), err) for t, err in result.failures],
        [(str(t), err) for t, err in result.errors],
        len(result.skipped),
        len(result.expectedFailures),
        len(result.unexpectedSuccesses),
    )


def _run_parallel_main(priority_classes=(), serial_methods=()):
    t0 = time.monotonic()
    loader = unittest.defaultTestLoader
    all_work = []
    seen = set()
    for obj in list(globals().values()):
        if (
            isinstance(obj, type)
            and issubclass(obj, unittest.TestCase)
            and obj is not unittest.TestCase
            and obj.__module__ == __name__
            and globals().get(obj.__name__) is obj
            and obj not in seen
        ):
            seen.add(obj)
            for method in loader.getTestCaseNames(obj):
                all_work.append((obj.__name__, method))
    serial_set = set(serial_methods)
    unknown = serial_set - set(all_work)
    if unknown:
        raise ValueError(f"unknown serial_methods: {sorted(unknown)}")
    work = [item for item in all_work if item not in serial_set]
    serial_work = sorted(item for item in all_work if item in serial_set)
    prio = set(priority_classes)
    work.sort(key=lambda item: (0 if item[0] in prio else 1, item[0], item[1]))
    workers = min(len(work), min(_available_cpus(), 8))
    if workers < 2:
        unittest.main()
        return 0

    total_run = 0
    all_failures = []
    all_errors = []
    total_skipped = 0
    total_xfail = 0
    total_xpass = 0

    ctx = multiprocessing.get_context("fork")
    pool = ctx.Pool(processes=workers)
    try:
        for ran, fails, errs, sk, xf, xp in pool.imap_unordered(_run_one_parallel_test, work, chunksize=1):
            total_run += ran
            all_failures.extend(fails)
            all_errors.extend(errs)
            total_skipped += sk
            total_xfail += xf
            total_xpass += xp
    except BaseException:
        pool.terminate()
        pool.join()  # bounded: fork workers run finite test methods
        raise
    else:
        pool.close()
        pool.join()  # bounded: fork workers run finite test methods

    for item in serial_work:
        ran, fails, errs, sk, xf, xp = _run_one_parallel_test(item)
        total_run += ran
        all_failures.extend(fails)
        all_errors.extend(errs)
        total_skipped += sk
        total_xfail += xf
        total_xpass += xp

    elapsed = time.monotonic() - t0
    out = sys.stderr
    for desc, err in sorted(all_errors, key=lambda kv: kv[0]):
        out.write("=" * 70 + "\n")
        out.write(f"ERROR: {desc}\n")
        out.write("-" * 70 + "\n")
        out.write(err)
        if not err.endswith("\n"):
            out.write("\n")
    for desc, err in sorted(all_failures, key=lambda kv: kv[0]):
        out.write("=" * 70 + "\n")
        out.write(f"FAIL: {desc}\n")
        out.write("-" * 70 + "\n")
        out.write(err)
        if not err.endswith("\n"):
            out.write("\n")
    out.write("-" * 70 + "\n")
    out.write(f"Ran {total_run} test{'' if total_run == 1 else 's'} in {elapsed:.3f}s\n\n")
    infos = []
    ok = not all_failures and not all_errors and not total_xpass
    out.write("OK" if ok else "FAILED")
    if all_failures:
        infos.append(f"failures={len(all_failures)}")
    if all_errors:
        infos.append(f"errors={len(all_errors)}")
    if total_skipped:
        infos.append(f"skipped={total_skipped}")
    if total_xfail:
        infos.append(f"expected failures={total_xfail}")
    if total_xpass:
        infos.append(f"unexpected successes={total_xpass}")
    if infos:
        out.write(f" ({', '.join(infos)})")
    out.write("\n")
    out.flush()
    return 0 if ok else 1


if __name__ == "__main__":
    if (
        unittest.main is unittest.TestProgram
        and set(sys.argv[1:]).issubset({"-v", "--verbose"})
        and os.environ.get("TEST_RUN_CHECKS_CONCURRENTLY_SERIAL") != "1"
        and _available_cpus() > 1
        and threading.active_count() == 1
        and not multiprocessing.current_process().daemon
        and "fork" in multiprocessing.get_all_start_methods()
    ):
        sys.exit(_run_parallel_main(('APoolDeadlineEndsInAVerdict',), (('RunChecksConcurrently', 'test_runs_commands_at_the_same_time'),)))
    unittest.main()
