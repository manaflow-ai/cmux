"""scripts/ci/nightly-steps/nightly-keep-prune.sh: the nightly's kept products are bounded by bytes, not only by age.

One builder held 13 kept runs (21.8 GiB), all under 24 h old, because age was the only bound and the nightly builds
about hourly.
"""
from __future__ import annotations

import os
import subprocess
import tempfile
import time
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/ci/nightly-steps/nightly-keep-prune.sh"
ONE_JOB = ROOT / "scripts/ci/nightly-steps/one-job.sh"
MIB = 1024 * 1024


def make_run(root: Path, name: str, mib: int, age_s: float) -> Path:
    run = root / name
    (run / "final-dmg").mkdir(parents=True)
    with open(run / "final-dmg" / "app.dmg", "wb") as f:
        f.write(os.urandom(1024) * (mib * 1024))  # real blocks: du counts them
    (run / "kept.txt").write_text(f"run={name}\n")
    t = time.time() - age_s
    os.utime(run, (t, t))
    return run


def prune(root: Path, **env: str) -> subprocess.CompletedProcess[str]:
    e = {k: v for k, v in os.environ.items() if not k.startswith("CMUX_NIGHTLY_KEEP")}
    e.update(env)
    return subprocess.run(["bash", str(SCRIPT), str(root)], env=e, text=True, capture_output=True, check=True)


class NightlyKeepPrune(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name) / "kept"
        self.root.mkdir()

    def tearDown(self) -> None:
        self.tmp.cleanup()

    def left(self) -> list[str]:
        return sorted(p.name for p in self.root.iterdir())

    def test_hourly_runs_under_a_day_are_held_to_the_byte_cap(self) -> None:
        for i in range(13):  # run-12 newest, an hour apart, 2 MiB each: 26 MiB, all under 24 h
            make_run(self.root, f"run-{i:02d}", 2, (12 - i) * 3600)
        prune(self.root, CMUX_NIGHTLY_KEEP_MAX_GB="0", CMUX_NIGHTLY_KEEP_RUNS="3")
        self.assertEqual(self.left(), ["run-10", "run-11", "run-12"])

    def test_young_runs_stay_while_under_the_cap(self) -> None:
        for i in range(6):
            make_run(self.root, f"run-{i:02d}", 1, (5 - i) * 3600)
        prune(self.root, CMUX_NIGHTLY_KEEP_MAX_GB="8", CMUX_NIGHTLY_KEEP_RUNS="3")
        self.assertEqual(len(self.left()), 6)

    def test_old_runs_past_the_newest_go_and_the_newest_always_stay(self) -> None:
        for i in range(5):
            make_run(self.root, f"run-{i:02d}", 1, (5 - i) * 86400)  # all older than a day
        prune(self.root, CMUX_NIGHTLY_KEEP_MAX_GB="8", CMUX_NIGHTLY_KEEP_RUNS="3")
        self.assertEqual(self.left(), ["run-02", "run-03", "run-04"])

    def test_read_only_products_are_removed(self) -> None:
        for i in range(4):
            run = make_run(self.root, f"run-{i:02d}", 1, (4 - i) * 86400)
            (run / "final-dmg").chmod(0o555)
        prune(self.root, CMUX_NIGHTLY_KEEP_RUNS="3")
        self.assertEqual(self.left(), ["run-01", "run-02", "run-03"])

    def test_missing_root_is_fine(self) -> None:
        prune(Path(self.tmp.name) / "absent")

    def test_one_job_wipe_calls_it(self) -> None:
        text = ONE_JOB.read_text()
        self.assertIn('nightly-keep-prune.sh" "$keep_root"', text)
        self.assertNotIn("-mmin +1440", text, "the prune lives in nightly-keep-prune.sh, bounded by bytes")


if __name__ == "__main__":
    unittest.main()
