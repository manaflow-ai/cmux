#!/usr/bin/env python3
"""scripts/ci/cmux_tui_tree_key.py takes the `key` verb its callers pass (cmux-machine-channel.yml's plan,
cmux_machine_channel_pr_head.py): `key --version v2 REV` prints the same key as `--version v2 REV`.

Before, `key` was a usage error, every caller read an empty key, and the pull request head plan built the
machine channel on every land-tier head whatever it changed."""

from __future__ import annotations

import importlib.util
import re
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock
import multiprocessing
import os
import threading
import time

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/ci/cmux_tui_tree_key.py"


def run(*args: str) -> subprocess.CompletedProcess[str]:
    return subprocess.run([sys.executable, str(SCRIPT), *args], cwd=ROOT, capture_output=True, text=True, timeout=120)


def read(stdout: str) -> subprocess.CompletedProcess:
    """A git read run_bounded answered with STDOUT."""
    return subprocess.CompletedProcess([], 0, stdout, None)


class TreeKeyVerb(unittest.TestCase):
    def test_key_verb_matches_bare_form(self):
        bare = run("--version", "v2", "HEAD")
        verb = run("key", "--version", "v2", "HEAD")
        self.assertEqual(bare.returncode, 0, bare.stderr)
        self.assertEqual(verb.returncode, 0, verb.stderr)
        self.assertRegex(verb.stdout.strip(), r"^[0-9a-f]{40}$")
        self.assertEqual(verb.stdout, bare.stdout)

    def test_key_verb_without_version(self):
        self.assertEqual(run("key", "HEAD").stdout, run("HEAD").stdout)

    def test_every_caller_form_is_accepted(self):
        # The argument shapes the callers use, read from their source, so a new caller shape is checked too.
        callers = [ROOT / ".github/workflows/cmux-machine-channel.yml", ROOT / "scripts/ci/cmux_machine_channel_pr_head.py"]
        for path in callers:
            text = path.read_text(encoding="utf-8")
            self.assertTrue(re.search(r'--version[\"\', ]+v2', text), f"{path} no longer passes `--version v2`")
        for prefix in ((), ("key",)):
            self.assertEqual(run(*prefix, "--version", "v2", "HEAD^{commit}").returncode, 0)

    def test_extra_arguments_still_refused(self):
        self.assertEqual(run("key", "HEAD", "HEAD").returncode, 2)


class TreeKeyInputList(unittest.TestCase):
    def setUp(self):
        spec = importlib.util.spec_from_file_location("tree_key_under_test", SCRIPT)
        self.module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(self.module)
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        root = Path(directory.name)
        inputs = root / self.module.INPUTS_PATH
        inputs.parent.mkdir(parents=True)
        inputs.write_text("tree checkout-only\n", encoding="utf-8")
        for name, value in (("ROOT", root), ("INPUTS", inputs)):
            patcher = mock.patch.object(self.module, name, value)
            patcher.start()
            self.addCleanup(patcher.stop)

    def test_revision_own_list(self):
        with mock.patch.object(self.module, "run_bounded", return_value=read("tree revision-only\n")):
            self.assertEqual(self.module.inputs_text("old"), "tree revision-only\n")

    def test_confirmed_legacy_absence_uses_checkout_list(self):
        missing = subprocess.CalledProcessError(128, ["git", "show"])
        with mock.patch.object(self.module, "run_bounded", side_effect=[missing, read("")]):
            self.assertEqual(self.module.inputs_text("old"), "tree checkout-only\n")

    def test_unreadable_tree_cannot_use_checkout_list(self):
        for failure in (
            subprocess.CalledProcessError(128, ["git", "ls-tree"]),
            subprocess.TimeoutExpired(["git", "ls-tree"], 60),
        ):
            with self.subTest(failure=failure), mock.patch.object(
                self.module, "run_bounded",
                side_effect=[subprocess.CalledProcessError(128, ["git", "show"]), failure],
            ):
                with self.assertRaisesRegex(RuntimeError, "cannot determine whether"):
                    self.module.inputs_text("old")

    def test_non_blob_input_list_is_rejected(self):
        listing = f"040000 tree {'a' * 40}\t{self.module.INPUTS_PATH}"
        with mock.patch.object(
            self.module, "run_bounded",
            side_effect=[subprocess.CalledProcessError(128, ["git", "show"]), read(listing)],
        ):
            with self.assertRaisesRegex(RuntimeError, "is not a blob"):
                self.module.inputs_text("old")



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


def _run_parallel_main():
    t0 = time.monotonic()
    loader = unittest.defaultTestLoader
    work = []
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
                work.append((obj.__name__, method))
    work.sort()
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
        and os.environ.get('TEST_CMUX_TUI_TREE_KEY_VERB_SERIAL') != "1"
        and _available_cpus() > 1
        and threading.active_count() == 1
        and not multiprocessing.current_process().daemon
        and "fork" in multiprocessing.get_all_start_methods()
    ):
        sys.exit(_run_parallel_main())
    unittest.main()
