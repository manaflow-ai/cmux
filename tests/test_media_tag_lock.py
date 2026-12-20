#!/usr/bin/env python3
"""scripts/ci/media_tag_lock.py: a tour holds its tag after `hold` returns, a second
tour of that tag waits until the holder's job ends, and other tags never wait.

`claim` gives each concurrent tour on a Mac a slot of its own (tag ci-media-slot<N>),
so a Mac keeps K warm DerivedData pairs however many pull requests it tours.

Each hold here is tied with --worker-pid to a stand-in for the job's Runner.Worker
(a sleep the test kills), so a holder lets go exactly when the test says, whether
or not a real Runner.Worker runs above the test and however loaded the machine is."""

from __future__ import annotations

from concurrent.futures import ThreadPoolExecutor
import fcntl
import os
import shutil
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(Path(__file__).resolve().parent))
import workflow_jobs  # noqa: E402

SCRIPT = ROOT / "scripts/ci/media_tag_lock.py"
WORKFLOW = ROOT / ".github/workflows/cmux-next-media.yml"


def _usable_cpus() -> int:
    ci_dir = str(ROOT / "scripts" / "ci")
    if ci_dir not in sys.path:
        sys.path.insert(0, ci_dir)
    try:
        import ci_process_tree  # by name: one module object per file (tests/test_script_module_loads.py)
        return ci_process_tree.usable_cpus()
    except (ImportError, AttributeError):
        return os.cpu_count() or 4


class MediaTagLockTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        base_dir = Path(tempfile.mkdtemp(prefix="tag-lock-suite."))
        cls.addClassCleanup(shutil.rmtree, base_dir, True)
        base_env = dict(os.environ, PYTHONDONTWRITEBYTECODE="1")

        def spawn_worker(workers_list: list[subprocess.Popen[bytes]]) -> subprocess.Popen[bytes]:
            started = subprocess.Popen(["sleep", "600"], stdin=subprocess.DEVNULL)
            workers_list.append(started)
            return started

        def end_worker(worker: subprocess.Popen[bytes]) -> None:
            worker.kill()
            worker.wait()

        def is_free(locks: Path, tag: str) -> bool:
            path = locks / f"{tag}.lock"
            if not path.exists():
                return True
            fd = os.open(path, os.O_RDWR)
            try:
                fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
                return True
            except BlockingIOError:
                return False
            finally:
                os.close(fd)

        def wait_free(locks: Path, tag: str) -> bool:
            deadline = time.monotonic() + 60
            while not is_free(locks, tag):
                if time.monotonic() >= deadline:
                    return False
                time.sleep(0.2)
            return True

        def run_hold(locks: Path, tag: str, wait: float, pid: int) -> subprocess.CompletedProcess[str]:
            return subprocess.run(
                [sys.executable, str(SCRIPT), "hold", "--tag", tag, "--lock-dir", str(locks),
                 "--wait", str(wait), "--max-hold", "600", "--worker-pid", str(pid)],
                capture_output=True, text=True, timeout=60, stdin=subprocess.DEVNULL, env=base_env,
            )

        def run_claim(locks: Path, slots: int, pid: int) -> tuple[subprocess.CompletedProcess[str], dict[str, str]]:
            env_file = locks / f"github_env.{time.monotonic_ns()}"
            env_file.touch()
            done = subprocess.run(
                [sys.executable, str(SCRIPT), "claim", "--slots", str(slots), "--lock-dir", str(locks),
                 "--github-env", str(env_file), "--max-hold", "600", "--worker-pid", str(pid)],
                capture_output=True, text=True, timeout=60, stdin=subprocess.DEVNULL, env=base_env,
            )
            parsed = dict(line.split("=", 1) for line in env_file.read_text().splitlines()) if done.returncode == 0 else {}
            return done, parsed

        def run_case(name: str):
            locks = base_dir / name
            locks.mkdir()
            workers_list: list[subprocess.Popen[bytes]] = []
            try:
                job = spawn_worker(workers_list)
                if name == "stays_held":
                    first = run_hold(locks, "ci-media-pr-1", 1, job.pid)
                    second = run_hold(locks, "ci-media-pr-1", 1, job.pid)
                    return name, (first, second)
                if name == "other_tag":
                    first = run_hold(locks, "ci-media-pr-1", 1, job.pid)
                    other = run_hold(locks, "ci-media-pr-2", 0, job.pid)
                    return name, (first, other)
                if name == "waiting_tour":
                    first_job = spawn_worker(workers_list)
                    first = run_hold(locks, "ci-media-feat-cmux-next", 1, first_job.pid)
                    later = subprocess.Popen(
                        [sys.executable, str(SCRIPT), "hold", "--tag", "ci-media-feat-cmux-next",
                         "--lock-dir", str(locks), "--wait", "120", "--max-hold", "600",
                         "--worker-pid", str(job.pid)],
                        stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True,
                        stdin=subprocess.DEVNULL, env=base_env,
                    )
                    try:
                        first_line = later.stdout.readline()
                        end_worker(first_job)
                        output, _ = later.communicate(timeout=90)
                    finally:
                        later.kill()
                        later.wait()
                    return name, (first, first_line, later.returncode, output)
                if name == "no_worker":
                    done = subprocess.run(
                        [sys.executable, str(SCRIPT), "hold", "--tag", "ci-media-pr-1", "--lock-dir",
                         str(locks), "--wait", "0", "--max-hold", "1", "--worker-pid", "0"],
                        capture_output=True, text=True, timeout=60, stdin=subprocess.DEVNULL, env=base_env,
                    )
                    freed = wait_free(locks, "ci-media-pr-1")
                    return name, (done, freed)
                if name == "claim_holds":
                    c_done, claimed = run_claim(locks, 2, job.pid)
                    held = run_hold(locks, "ci-media-slot0", 0, job.pid)
                    return name, (c_done, claimed, held)
                if name == "concurrent_slots":
                    started = time.monotonic()
                    results = [run_claim(locks, 2, job.pid) for _ in range(3)]
                    return name, (results, time.monotonic() - started)
                if name == "racing_claims":
                    files = [locks / f"race.{n}" for n in range(6)]
                    for path in files:
                        path.touch()
                    racers = [subprocess.Popen(
                        [sys.executable, str(SCRIPT), "claim", "--slots", "2", "--lock-dir", str(locks),
                         "--github-env", str(path), "--max-hold", "600", "--worker-pid", str(job.pid)],
                        stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True,
                        stdin=subprocess.DEVNULL, env=base_env,
                    ) for path in files]
                    outs = []
                    for racer in racers:
                        output, _ = racer.communicate(timeout=60)
                        outs.append((racer.returncode, output))
                    slots = [dict(line.split("=", 1) for line in path.read_text().splitlines())["TOUR_SLOT"]
                             for path in files]
                    return name, (outs, slots)
                if name == "freed_slot":
                    first_job = spawn_worker(workers_list)
                    c0_done, c0 = run_claim(locks, 2, first_job.pid)
                    c1_done, c1 = run_claim(locks, 2, job.pid)
                    end_worker(first_job)
                    freed = wait_free(locks, "ci-media-slot0")
                    c2_done, c2 = run_claim(locks, 2, job.pid)
                    slot1_free = is_free(locks, "ci-media-slot1")
                    return name, (c0_done, c0, c1_done, c1, freed, c2_done, c2, slot1_free)
                raise AssertionError(f"unknown case {name}")
            finally:
                for w in workers_list:
                    end_worker(w)

        order = ("stays_held", "waiting_tour", "no_worker", "freed_slot",
                 "racing_claims", "concurrent_slots", "claim_holds", "other_tag")
        workers = min(4, max(2, _usable_cpus()))
        with ThreadPoolExecutor(max_workers=workers) as pool:
            cls._cases = dict(pool.map(run_case, order))

    def setUp(self) -> None:
        self.temp = tempfile.TemporaryDirectory(prefix="tag-lock.")
        self.locks = Path(self.temp.name)
        self.workers: list[subprocess.Popen[bytes]] = []
        self.job = self.worker()

    def tearDown(self) -> None:
        for worker in self.workers:
            self.end(worker)
        self.temp.cleanup()

    def worker(self) -> subprocess.Popen[bytes]:
        """A stand-in for a job's Runner.Worker: a hold tied to it lasts until end() kills it."""
        started = subprocess.Popen(["sleep", "600"])
        self.workers.append(started)
        return started

    @staticmethod
    def end(worker: subprocess.Popen[bytes]) -> None:
        worker.kill()
        worker.wait()

    def hold_args(self, tag: str, wait: float, worker: subprocess.Popen[bytes] | None) -> list[str]:
        return [sys.executable, str(SCRIPT), "hold", "--tag", tag, "--lock-dir", str(self.locks),
                "--wait", str(wait), "--max-hold", "600", "--worker-pid", str((worker or self.job).pid)]

    def hold(self, tag: str, wait: float,
             worker: subprocess.Popen[bytes] | None = None) -> subprocess.CompletedProcess[str]:
        return subprocess.run(self.hold_args(tag, wait, worker), capture_output=True, text=True, timeout=60)

    def until_free(self, tag: str, why: str) -> None:
        deadline = time.monotonic() + 60
        while not self.free(tag):
            self.assertLess(time.monotonic(), deadline, why)
            time.sleep(0.2)

    def test_the_tag_stays_held_after_hold_returns(self) -> None:
        first, second = self._cases["stays_held"]
        self.assertEqual(first.returncode, 0, first.stdout + first.stderr)
        self.assertEqual(second.returncode, 1, second.stdout)
        self.assertIn("still held", second.stdout)

    def test_another_tag_never_waits(self) -> None:
        first, other = self._cases["other_tag"]
        self.assertEqual(first.returncode, 0)
        self.assertEqual(other.returncode, 0, other.stdout)

    def test_a_waiting_tour_gets_the_tag_when_the_holder_lets_go(self) -> None:
        first, first_line, rc, output = self._cases["waiting_tour"]
        self.assertEqual(first.returncode, 0)
        self.assertIn("waiting for", first_line)
        self.assertEqual(rc, 0, output)
        self.assertIn("holding", output)

    def test_without_a_worker_a_hold_ends_after_max_hold(self) -> None:
        # A lost job never keeps a tag: with no worker to watch the holder lets go after --max-hold.
        done, freed = self._cases["no_worker"]
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        self.assertIn("held for at most 1s", done.stdout)
        self.assertTrue(freed, "a hold with no worker outlived --max-hold")

    def test_a_worker_pid_is_a_process_id(self) -> None:
        done = subprocess.run([sys.executable, str(SCRIPT), "claim", "--lock-dir", str(self.locks),
                               "--worker-pid", "-1"], capture_output=True, text=True, timeout=60,
                              stdin=subprocess.DEVNULL)
        self.assertEqual(done.returncode, 2, done.stdout + done.stderr)

    def free(self, tag: str) -> bool:
        """Whether no process holds tag's lock; the probe lets go at once."""
        path = self.locks / f"{tag}.lock"
        if not path.exists():
            return True
        fd = os.open(path, os.O_RDWR)
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            return True
        except BlockingIOError:
            return False
        finally:
            os.close(fd)

    def claim_args(self, slots: int, env_file: Path, worker: subprocess.Popen[bytes] | None) -> list[str]:
        return [sys.executable, str(SCRIPT), "claim", "--slots", str(slots), "--lock-dir", str(self.locks),
                "--github-env", str(env_file), "--max-hold", "600", "--worker-pid", str((worker or self.job).pid)]

    def claim(self, slots: int, worker: subprocess.Popen[bytes] | None = None) -> dict[str, str]:
        """Run `claim` and return what it wrote to GITHUB_ENV (empty when it failed)."""
        env_file = self.locks / f"github_env.{time.monotonic_ns()}"
        env_file.touch()
        done = subprocess.run(self.claim_args(slots, env_file, worker), capture_output=True, text=True, timeout=60)
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        return dict(line.split("=", 1) for line in env_file.read_text().splitlines())

    def test_a_claim_holds_a_slot_whose_tag_names_its_derived_data(self) -> None:
        # The tour builds cmux-<TOUR_TAG>-base and -head: one warm pair per slot on the Mac,
        # whichever pull request it tours.
        c_done, claimed, held = self._cases["claim_holds"]
        self.assertEqual(c_done.returncode, 0, c_done.stdout + c_done.stderr)
        self.assertEqual(claimed, {"TOUR_SLOT": "0", "TOUR_TAG": "ci-media-slot0"})
        # The slot is the tag lock that `hold` and the DerivedData prune take, so neither gets it now.
        self.assertEqual(held.returncode, 1, held.stdout)

    def test_concurrent_tours_take_distinct_slots_and_never_wait(self) -> None:
        results, elapsed = self._cases["concurrent_slots"]
        for done, _ in results:
            self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        tags = [claimed["TOUR_TAG"] for _, claimed in results]
        # Past K the tour takes an overflow slot (cold, pruned once idle) instead of waiting
        # for a slot while it holds the runner.
        self.assertEqual(tags, ["ci-media-slot0", "ci-media-slot1", "ci-media-slot2"])
        self.assertLess(elapsed, 20)

    def test_racing_claims_never_share_a_slot(self) -> None:
        outs, slots = self._cases["racing_claims"]
        for rc, output in outs:
            self.assertEqual(rc, 0, output)
        self.assertEqual(sorted(slots, key=int), [str(n) for n in range(6)])

    def test_a_freed_slot_is_the_next_tour_s_warm_slot(self) -> None:
        c0_done, c0, c1_done, c1, freed, c2_done, c2, slot1_free = self._cases["freed_slot"]
        self.assertEqual(c0_done.returncode, 0, c0_done.stdout + c0_done.stderr)
        self.assertEqual(c0["TOUR_SLOT"], "0")
        self.assertEqual(c1_done.returncode, 0, c1_done.stdout + c1_done.stderr)
        self.assertEqual(c1["TOUR_SLOT"], "1")
        self.assertTrue(freed, "slot 0's holder never let go after its job ended")
        self.assertEqual(c2_done.returncode, 0, c2_done.stdout + c2_done.stderr)
        self.assertEqual(c2["TOUR_SLOT"], "0")
        # Slot 1's job is still running, so its slot stays taken.
        self.assertFalse(slot1_free)

    def test_the_workflow_tours_in_a_claimed_slot(self) -> None:
        workflow = workflow_jobs.document(WORKFLOW)
        tour = workflow["jobs"]["tour"]
        env = workflow_jobs.effective_env(workflow, tour)
        self.assertNotIn("TOUR_TAG", env, "the tag comes from the slot, not from the pull request")
        self.assertIn("CMUX_MEDIA_TOUR_SLOTS", env)
        runs = "\n".join(step.get("run", "") for step in tour["steps"])
        self.assertRegex(runs, r'media_tag_lock\.py"? claim --slots "\$CMUX_MEDIA_TOUR_SLOTS" --github-env "\$GITHUB_ENV"')
        self.assertNotIn(" hold --tag", runs, "a tour never waits for a tag")

    def test_a_tag_that_is_not_a_name_is_refused(self) -> None:
        self.assertEqual(self.hold("../x", wait=0).returncode, 2)


if __name__ == "__main__":
    unittest.main()
