#!/usr/bin/env python3
"""A missed persistent target must recover after a dependency-cache fallback restore."""

from pathlib import Path
import os
import shutil
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]
TRIPLE = "x86_64-unknown-linux-musl"


class PoolReseed(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.repo = self.root / "repo"
        self.script = self.repo / "scripts/ci/machine-channel-warm-target.sh"
        self.script.parent.mkdir(parents=True)
        shutil.copyfile(ROOT / "scripts/ci/machine-channel-warm-target.sh", self.script)
        (self.repo / "cmux-tui").mkdir()
        # The test exercises restore/record/probe; source scanning and pruning have their own tests.
        (self.repo / "scripts/blacksmith-testbox-source-mtimes.py").write_text("")
        (self.repo / "scripts/blacksmith-testbox-target-prune.sh").write_text("exit 0\n")
        (self.script.parent / "timeout.sh").write_text('shift; exec "$@"\n')
        bin_dir = self.root / "bin"
        bin_dir.mkdir()
        for name, text in {"mountpoint": "exit 1\n", "git": "printf '%040d\\n' 1\n"}.items():
            command = bin_dir / name
            command.write_text("#!/bin/sh\n" + text)
            command.chmod(0o755)
        home = self.root / "home"
        self.env = {**os.environ, "HOME": str(home), "CARGO_HOME": str(home / ".cargo"),
                    "RUNNER_NAME": "cmux-runner-pool-reseed-1", "RUNNER_TEMP": str(self.root),
                    "MACHINE_CHANNEL_WARM_TOOLCHAIN": "new-stamp",
                    "MACHINE_CHANNEL_WARM_POOL_MIN_FREE_BYTES": "0",
                    "PATH": str(bin_dir) + os.pathsep + os.environ["PATH"]}
        self.disk = Path(self.run_warm("pool-dir", TRIPLE).strip())
        self.target = self.disk / "target"
        self.checkout = self.repo / "cmux-tui/target"

    def run_warm(self, command, *args):
        return subprocess.check_output(["bash", str(self.script), command, *map(str, args)],
                                       env=self.env, text=True, stderr=subprocess.STDOUT,
                                       stdin=subprocess.DEVNULL, timeout=120)

    def warm(self, command):
        return self.run_warm(command, self.disk, TRIPLE)

    def seed(self, *, recorded, exact):
        self.target.mkdir(parents=True)
        (self.target / "old-object").write_text("old output")
        (self.target / ".machine-channel-warm-toolchain").write_text("old-stamp" if recorded else "new-stamp")
        if recorded:
            (self.target / ".machine-channel-warm-source").write_text("a" * 40)
        self.assertEqual(self.warm("probe").strip(), "miss")
        self.checkout.mkdir()
        dep = self.checkout / TRIPLE / "release/deps/restored-dependency"
        dep.parent.mkdir(parents=True)
        dep.write_text("fallback output")
        self.env["MACHINE_CHANNEL_WARM_SEED_EXACT"] = str(exact).lower()

    def test_exact_fallback_replaces_old_and_interrupted_trees_then_warms(self):
        self.seed(recorded=True, exact=True)
        self.assertIn("seeded", self.warm("restore"))
        self.assertTrue(self.checkout.is_symlink())
        self.assertFalse((self.target / "old-object").exists())
        self.assertEqual((self.target / TRIPLE / "release/deps/restored-dependency").read_text(), "fallback output")
        self.assertIn("recorded", self.warm("record"))
        self.assertEqual(self.warm("probe").strip(), "hit")

    def test_fallback_recovers_a_same_stamp_tree_that_never_recorded(self):
        self.seed(recorded=False, exact=True)
        self.warm("restore")
        self.assertTrue(self.checkout.is_symlink())
        self.assertFalse((self.target / "old-object").exists())
        self.assertTrue((self.target / TRIPLE / "release/deps/restored-dependency").is_file())
        self.warm("record")
        self.assertEqual(self.warm("probe").strip(), "hit")

    def test_prefix_fallback_drops_unknown_toolchain_output_and_still_records(self):
        self.seed(recorded=True, exact=False)
        self.assertIn("toolchain changed", self.warm("restore"))
        self.assertTrue(self.checkout.is_symlink())
        self.assertFalse((self.target / TRIPLE / "release/deps/restored-dependency").exists())
        self.assertFalse((self.target / "old-object").exists())
        output = self.target / TRIPLE / "release/new-build-output"
        output.parent.mkdir(parents=True)
        output.write_text("built now")
        self.warm("record")
        self.assertEqual(self.warm("probe").strip(), "hit")




def _run_one_parallel_case(item):
    cls_name, method_name = item
    case = globals()[cls_name](method_name)
    result = unittest.TestResult()
    case.run(result)
    return (
        result.testsRun,
        [(str(t), err) for t, err in result.failures],
        [(str(t), err) for t, err in result.errors],
        len(result.skipped),
        len(result.expectedFailures),
        len(result.unexpectedSuccesses),
    )


def _maybe_run_parallel() -> None:
    import concurrent.futures as _cf
    import multiprocessing as _mp
    import os as _os
    import sys as _sys
    import threading as _th
    import time as _time

    if (
        len(_sys.argv) != 1
        or _os.environ.get("CMUX_TEST_CI_WARM_TARGET_RESEED_SERIAL") == "1"
        or _th.active_count() != 1
        or _mp.current_process().daemon
        or not hasattr(_os, "fork")
    ):
        return
    loader = unittest.defaultTestLoader
    work = []
    for name, obj in list(globals().items()):
        if isinstance(obj, type) and issubclass(obj, unittest.TestCase) and obj is not unittest.TestCase:
            if obj.__module__ != __name__:
                continue
            for method in loader.getTestCaseNames(obj):
                work.append((name, method))
    workers = min(_os.cpu_count() or 1, 8, len(work))
    if workers <= 1 or len(work) < 4:
        return
    started = _time.monotonic()
    total_run = 0
    all_failures = []
    all_errors = []
    total_skipped = total_xfail = total_xpass = 0
    ctx = _mp.get_context("fork")
    with _cf.ProcessPoolExecutor(max_workers=workers, mp_context=ctx) as pool:
        for ran, fails, errs, sk, xf, xp in pool.map(_run_one_parallel_case, work):
            total_run += ran
            all_failures.extend(fails)
            all_errors.extend(errs)
            total_skipped += sk
            total_xfail += xf
            total_xpass += xp
    elapsed = _time.monotonic() - started
    out = _sys.stderr
    for desc, err in sorted(all_errors, key=lambda kv: kv[0]):
        out.write("=" * 70 + "\nERROR: " + desc + "\n" + "-" * 70 + "\n")
        out.write(err + ("" if err.endswith("\n") else "\n"))
    for desc, err in sorted(all_failures, key=lambda kv: kv[0]):
        out.write("=" * 70 + "\nFAIL: " + desc + "\n" + "-" * 70 + "\n")
        out.write(err + ("" if err.endswith("\n") else "\n"))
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
    _sys.exit(0 if ok else 1)


if __name__ == "__main__":
    _maybe_run_parallel()
    unittest.main()
