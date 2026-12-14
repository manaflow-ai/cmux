"""scripts/ci/nightly-steps/nightly-keep-prune.sh: the nightly's kept products are bounded by bytes, not only by age.

A builder kept every run of the last day because age was the only bound and the nightly builds
about hourly.
"""
from __future__ import annotations

import importlib.util
import os
import subprocess
import tempfile
import time
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/ci/nightly-steps/nightly-keep-prune.sh"
ONE_JOB = ROOT / "scripts/ci/nightly-steps/one-job.sh"
BUILDER_PRODUCTS = ROOT / "scripts/ci/builder_products.py"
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
    return subprocess.run(["bash", str(SCRIPT), str(root)], env=e, text=True, capture_output=True, check=True,
                          stdin=subprocess.DEVNULL, timeout=300)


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
        # cmux-infra 87d938f80 (Leo, 2026-12-12) moved the wipe's retention to builder_products.py: a 24 h grace
        # per kept.txt receipt, the newest three per kind kept, oldest-first reclaim while the volume is low.
        text = ONE_JOB.read_text()
        self.assertIn('builder_products.py" nightly', text)
        self.assertNotIn("-mmin +1440", text, "the prune lives in builder_products.py, not an age-only find")


def load_builder_products():
    spec = importlib.util.spec_from_file_location("builder_products", BUILDER_PRODUCTS)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class BuilderProductsRetention(unittest.TestCase):
    """The retention one-job.sh's wipe runs: what it keeps and what it reclaims."""

    def setUp(self) -> None:
        self.bp = load_builder_products()
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name) / "kept"
        self.root.mkdir(mode=0o700)
        self.env = {k: os.environ.pop(k) for k in list(os.environ) if k.startswith("CMUX_NIGHTLY_KEEP")}

    def tearDown(self) -> None:
        os.environ.update(self.env)
        self.tmp.cleanup()

    def kept(self, run: int, job: str, age_h: float) -> str:
        name = f"{run}-1-{job}"
        entry = self.root / name
        (entry / "final-dmg").mkdir(parents=True)
        (entry / "final-dmg" / "app.dmg").write_bytes(b"x")
        stamp = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(time.time() - age_h * 3600))
        (entry / "kept.txt").write_text(f"run={run} attempt=1 job={job} build_sha={'a' * 40} build={run} kept={stamp}\n")
        return name

    def left(self) -> list[str]:
        return sorted(p.name for p in self.root.iterdir() if not p.name.startswith("."))

    def test_expired_products_past_the_newest_three_go(self) -> None:
        names = [self.kept(i, "nightly-next-one", (6 - i) * 24) for i in range(1, 6)]
        self.bp.reap(self.root)
        self.assertEqual(self.left(), sorted(names[-3:]))

    def test_products_in_their_grace_period_stay(self) -> None:
        names = [self.kept(i, "nightly-next-one", 6 - i) for i in range(1, 6)]
        self.bp.reap(self.root)
        self.assertEqual(self.left(), sorted(names))

    def test_dev_and_nightly_each_keep_their_newest_three(self) -> None:
        nightly = [self.kept(i, "nightly-next-one", 100 - i) for i in range(1, 5)]
        dev = [self.kept(10 + i, "dev-release-fleet", 100 - i) for i in range(1, 5)]
        self.bp.reap(self.root)
        self.assertEqual(self.left(), sorted(nightly[-3:] + dev[-3:]))

    def test_pressure_reclaims_oldest_first_only_until_healthy(self) -> None:
        names = [self.kept(i, "nightly-next-one", (6 - i) * 24) for i in range(1, 6)]
        still_low = self.bp.reap(self.root, lambda: len(self.left()) > 3)
        self.assertFalse(still_low)
        self.assertEqual(self.left(), sorted(names[2:]))

    def test_a_product_without_its_exact_receipt_is_never_reclaimed(self) -> None:
        stray = self.root / "7-1-nightly-next-one"
        (stray / "final-dmg").mkdir(parents=True)
        (stray / "kept.txt").write_text("run=8 attempt=1 job=nightly-next-one build_sha=" + "a" * 40
                                        + " build=8 kept=2026-01-01T00:00:00Z\n")
        self.bp.reap(self.root, lambda: True)
        self.assertIn("7-1-nightly-next-one", self.left())


if __name__ == "__main__":
    unittest.main()
