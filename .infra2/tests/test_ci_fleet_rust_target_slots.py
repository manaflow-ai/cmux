#!/usr/bin/env python3
"""A fleet Rust target dir is a free slot, not a sibling runner's locked one.

On 2026-11-29 two reload builds on one host shared the stable acpmux target
dir: one sat 17.5 min in "Blocking waiting for file lock on artifact
directory" behind the other's build of another commit, rebuilt what that build
replaced, and its job hit the 60 min timeout. fleet_rust_free_slot gives a job
the first slot whose Cargo locks are free and that no other job just picked.
"""
from __future__ import annotations

from concurrent.futures import ThreadPoolExecutor
import fcntl
import json
import os
import subprocess
import tempfile
import time
import unittest
from pathlib import Path
from threading import Barrier

ROOT = Path(__file__).resolve().parents[1]
HELPER = ROOT / "scripts/ci/fleet-rust-cache.sh"


def pick(base: Path, job: str = "run1", **env: str) -> str:
    full = {k: v for k, v in os.environ.items() if not k.startswith(("GITHUB_", "CMUX_FLEET_RUST", "FLEET_RUST")) and k != "RUNNER_NAME"}
    full.update({"GITHUB_RUN_ID": job, "GITHUB_RUN_ATTEMPT": "1", "GITHUB_JOB": "build"}, **env)
    out = subprocess.run(
        ["bash", "-euo", "pipefail", "-c", f'source "{HELPER}"; fleet_rust_free_slot "$1"', "_", str(base)],
        env=full, capture_output=True, text=True, check=True, stdin=subprocess.DEVNULL
    )
    assert out.stderr == "", out.stderr
    return out.stdout.strip()


class FleetRustTargetSlots(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.base = Path(self.tmp.name) / "acpmux" / "tc" / "aarch64-apple-darwin"

    def tearDown(self) -> None:
        self.tmp.cleanup()

    def mark(self, dir_: Path, job: str, age_s: int = 0) -> None:
        dir_.mkdir(parents=True, exist_ok=True)
        (dir_ / ".fleet-picked").write_text(f"{int(time.time()) - age_s} {job}-1-build\n")

    def test_uncontended_host_keeps_todays_dir(self) -> None:
        self.assertEqual(pick(self.base), str(self.base))
        self.assertTrue((self.base / ".fleet-picked").read_text().endswith(" run1-1-build\n"))

    def test_a_sibling_just_picked_the_dir_so_take_the_next_slot(self) -> None:
        self.mark(self.base, "run0")
        self.assertEqual(pick(self.base), f"{self.base}-slot1")

    def test_a_repeat_call_from_the_same_job_gets_its_slot_back(self) -> None:
        self.mark(self.base, "run1")
        self.assertEqual(pick(self.base), str(self.base))

    def test_an_old_pick_frees_the_dir(self) -> None:
        self.mark(self.base, "run0", age_s=901)
        self.assertEqual(pick(self.base), str(self.base))

    def test_a_running_cargo_lock_skips_the_dir(self) -> None:
        lock = self.base / "aarch64-apple-darwin" / "release" / ".cargo-lock"
        lock.parent.mkdir(parents=True)
        lock.touch()
        fd = os.open(lock, os.O_RDWR)
        try:
            fcntl.flock(fd, fcntl.LOCK_EX)
            self.assertEqual(pick(self.base), f"{self.base}-slot1")
        finally:
            os.close(fd)
        self.assertEqual(pick(self.base, job="run2"), str(self.base))

    def test_every_slot_busy_falls_back_to_a_picked_unlocked_slot(self) -> None:
        self.mark(self.base, "run0")
        self.mark(Path(f"{self.base}-slot1"), "run9")
        self.assertEqual(pick(self.base, CMUX_FLEET_RUST_TARGET_SLOTS="2"), str(self.base))

    def test_one_slot_is_todays_behavior(self) -> None:
        self.mark(self.base, "run0")
        self.assertEqual(pick(self.base, CMUX_FLEET_RUST_TARGET_SLOTS="1"), str(self.base))

    def test_matrix_siblings_have_distinct_slots_and_repeat_stays_warm(self) -> None:
        self.assertEqual(pick(self.base, RUNNER_NAME="runner-a"), str(self.base))
        self.assertEqual(pick(self.base, RUNNER_NAME="runner-b"), f"{self.base}-slot1")
        self.assertEqual(pick(self.base, RUNNER_NAME="runner-b"), f"{self.base}-slot1")

    def test_concurrent_picks_claim_distinct_available_slots(self) -> None:
        n = 6
        barrier = Barrier(n)

        def choose(i: int) -> str:
            barrier.wait()
            return pick(self.base, job=f"run{i}", CMUX_FLEET_RUST_TARGET_SLOTS=str(n))

        with ThreadPoolExecutor(max_workers=n) as executor:
            results = list(executor.map(choose, range(n)))
        self.assertEqual(set(results), {str(self.base), *(f"{self.base}-slot{i}" for i in range(1, n))})

    def test_deep_profile_lock_is_still_detected(self) -> None:
        lock = self.base / "a" / "b" / "c" / ".cargo-lock"
        lock.parent.mkdir(parents=True)
        lock.touch()
        with lock.open("r+") as f:
            fcntl.flock(f, fcntl.LOCK_EX)
            self.assertEqual(pick(self.base), f"{self.base}-slot1")


class RustCheckArtifactOwnership(unittest.TestCase):
    """Run the actual prune_target function in a bounded fixture, without compiling Rust."""

    def test_prune_inventory_only_owns_the_default_checkout_target(self) -> None:
        script = (ROOT / "scripts/ci/cmux-tui-rust-check.sh").read_text(encoding="utf-8")
        _, start, tail = script.partition("\nprune_target() {")
        body, end, _ = tail.partition("\ncrate_table() {")
        self.assertTrue(start and end, "the production prune function must be present")
        for scenario in ("private", "caller-owned", "managed", "linked"):
            with self.subTest(scenario=scenario), tempfile.TemporaryDirectory() as temp:
                work = Path(temp).resolve()
                root = work / "checkout"
                default = root / ".build/cmux-tui-rust-target"
                target = work / "external" if scenario in ("caller-owned", "managed") else default
                deps = target / "debug/deps"
                if scenario == "linked":
                    physical = work / "external/deps"
                    physical.mkdir(parents=True)
                    deps.parent.mkdir(parents=True)
                    deps.symlink_to(physical, target_is_directory=True)
                else:
                    deps.mkdir(parents=True)
                sentinel = deps / "sibling.rcgu.o"
                sentinel.write_text("another build's object", encoding="utf-8")
                inventory = work / "artifacts.jsonl"
                names = [f"libpkg-{i:08x}.rlib" for i in range(101)]
                for name in names:
                    (deps / name).touch()
                inventory.write_text(
                    "\n".join(json.dumps({"reason": "compiler-artifact", "filenames": [str(deps / name)]})
                              for name in names) + "\n",
                    encoding="utf-8",
                )
                calls = work / "calls"
                env = {
                    **os.environ,
                    "root": str(root),
                    "mode": "test",
                    "fleet_target_helper": "resolver" if scenario == "managed" else "",
                    "CMUX_RUST_CHECK_KEEP_TARGET_DIR": "1" if scenario == "caller-owned" else "0",
                    "CARGO_TARGET_DIR": str(target),
                    "TEST_INVENTORY": str(inventory),
                    "TEST_CALLS": str(calls),
                    "TMPDIR": str(work),
                }
                command = (
                    'set -euo pipefail\n'
                    'test_scope=(--workspace)\n'
                    'cargo() { printf "%s\\n" "$*" >>"$TEST_CALLS"; cat "$TEST_INVENTORY"; }\n'
                    + start + body + '\nprune_target\n'
                )
                result = subprocess.run(["bash", "-c", command], cwd=work, env=env,
                                        capture_output=True, text=True, timeout=15)
                self.assertEqual(result.returncode, 0, result.stderr)
                if scenario == "private":
                    self.assertIn("--no-run", calls.read_text(encoding="utf-8"))
                    self.assertFalse(sentinel.exists(), result.stdout)
                    self.assertTrue(all((deps / name).exists() for name in names))
                else:
                    self.assertFalse(calls.exists(), result.stdout)
                    self.assertEqual(sentinel.read_text(encoding="utf-8"), "another build's object")
                    self.assertIn("prune: skipped", result.stdout)


if __name__ == "__main__":
    unittest.main()
