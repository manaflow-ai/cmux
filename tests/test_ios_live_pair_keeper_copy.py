#!/usr/bin/env python3
"""The pairs' keeper copy (bin/pair-host.sh) follows the supervisor's, so no keeper stays on a frozen copy.

A pair host's pair 1, 2026-12-01 to 2026-12-14: the pair's launchd hold ran bin/pair-host.sh, a copy pair-install
wrote on 2026-12-01. Only pair-install replaces it, and pair-install runs only after a pair-up that built. That copy had
no submodule_at_gitlink (cmux#81741), so every pair-up it started failed ("pair 1: not built (failed at ...)" every
5 min) and the copy was never replaced. The supervisor (bin/supervise-host.sh) is the copy every take keeps at the
newest supervisor_version; its supervise pass now puts itself in the keeper's place when the keeper's is older.
Runs host.sh's own supervise with the disk cap fixture of test_ios_live_build_slots (fake df, lsof, launchctl).
"""
from __future__ import annotations

import functools
import multiprocessing
import os
import sys
import threading
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import test_ios_live_build_slots as bs  # noqa: E402

HOST_SH = bs.HOST_SH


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


class PairKeeperFollowsSupervisor(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        _run_cases_in_fork_pool(cls)

    def setUp(self) -> None:
        if not getattr(self, "_running_in_pool", False) and (type(self).__name__, self._testMethodName) in _FORK_RESULTS:
            return
        bs.IosLiveDiskCap.setUp(self)
    host = bs.IosLiveDiskCap.host
    supervise = bs.IosLiveDiskCap.supervise

    def keeper(self, text: str) -> Path:
        k = self.root / "bin" / "pair-host.sh"
        k.parent.mkdir(parents=True, exist_ok=True)
        k.write_text(text)
        return k

    @_fork_case
    def test_a_frozen_keeper_copy_is_replaced_by_the_supervisor_s(self) -> None:
        # A 2026-12-01 copy: an older supervisor_version, no submodule_at_gitlink.
        k = self.keeper("#!/usr/bin/env bash\nsupervisor_version=1\necho old keeper\n")
        out = self.supervise(200)
        self.assertEqual(k.read_bytes(), HOST_SH.read_bytes(), out)
        self.assertIn("submodule_at_gitlink", k.read_text())
        self.assertIn("pair keeper bin/pair-host.sh: version 1 ->", out)
        self.assertFalse(k.with_name("pair-host.sh.tmp").exists())

    @_fork_case
    def test_a_keeper_copy_with_no_version_is_replaced(self) -> None:
        k = self.keeper("#!/usr/bin/env bash\necho older still\n")
        out = self.supervise(200)
        self.assertEqual(k.read_bytes(), HOST_SH.read_bytes(), out)

    @_fork_case
    def test_a_newer_keeper_copy_is_kept(self) -> None:
        newer = "#!/usr/bin/env bash\nsupervisor_version=999\n"
        k = self.keeper(newer)
        out = self.supervise(200)
        self.assertEqual(k.read_text(), newer, out)
        self.assertNotIn("pair keeper", out)

    @_fork_case
    def test_no_pair_no_keeper_copy(self) -> None:
        out = self.supervise(200)
        self.assertFalse((self.root / "bin" / "pair-host.sh").exists(), out)


if __name__ == "__main__":
    unittest.main()
