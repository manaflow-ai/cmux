#!/usr/bin/env python3
"""The supervisor (bin/supervise-host.sh) follows the tip's host.sh, so no slot host keeps a frozen supervisor.

2026-12-14: supervisor_version 14 (the pairs' keeper copy follows the supervisor, cmux#83186) merged at 11:44Z, and
by 23:00Z no slot host ran it: only a slot-take whose client is newer replaced the supervisor, so every host nobody
took kept 11, 12 or 13, and a pair host's pair 1 kept its 2026-12-01 keeper copy. The supervise pass now reads
scripts/ios-live/host.sh at the fleet mirror's tip and installs it when its supervisor_version is higher.
Runs host.sh's own supervise with the disk cap fixture of test_ios_live_build_slots, against a scratch mirror.
"""
from __future__ import annotations

import functools
import multiprocessing
import os
import subprocess
import sys
import threading
import traceback
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import test_ios_live_build_slots as bs  # noqa: E402

HOST_SH = bs.HOST_SH
BRANCH = "feat-cmux-next"


def _usable_cpus() -> int:
    try:
        return len(os.sched_getaffinity(0))
    except (AttributeError, OSError):
        return os.cpu_count() or 1


def _fork_case(fn):
    @functools.wraps(fn)
    def wrapper(self):
        if getattr(self, "_running_in_pool", False):
            return fn(self)
        outcome = self._case_results[fn.__name__]
        if outcome is not None:
            kind, detail = outcome
            if kind == "skip":
                self.skipTest(detail)
            self.fail(detail)

    wrapper._is_fork_case = True
    return wrapper


_FORK_CLS = None


def _run_fork_case(name: str):
    assert _FORK_CLS is not None
    inst = _FORK_CLS(methodName=name)
    inst._running_in_pool = True
    try:
        try:
            inst.setUp()
            try:
                getattr(inst, name)()
            finally:
                inst.tearDown()
        finally:
            inst.doCleanups()
        return name, None
    except unittest.SkipTest as exc:
        return name, ("skip", str(exc))
    except BaseException:
        return name, ("fail", traceback.format_exc())


def _run_cases_in_fork_pool(cls, case_names, max_workers: int):
    global _FORK_CLS
    prev = _FORK_CLS
    _FORK_CLS = cls
    try:
        workers = min(_usable_cpus(), len(case_names), max_workers)
        if (
            workers >= 2
            and threading.active_count() == 1
            and getattr(sys.modules.get(__name__), "_run_fork_case", None) is _run_fork_case
        ):
            try:
                ctx = multiprocessing.get_context("fork")
                pool = ctx.Pool(processes=workers)
                try:
                    items = pool.map(_run_fork_case, case_names)
                    pool.close()
                    pool.join()
                except BaseException:
                    pool.terminate()
                    pool.join()
                    raise
                return dict(items)
            except (OSError, ValueError):
                pass
        return dict(_run_fork_case(name) for name in case_names)
    finally:
        _FORK_CLS = prev


class SupervisorFollowsTip(unittest.TestCase):
    setUp_cap = bs.IosLiveDiskCap.setUp
    host = bs.IosLiveDiskCap.host
    supervise_cap = bs.IosLiveDiskCap.supervise

    @classmethod
    def setUpClass(cls) -> None:
        case_names = sorted(
            name for name, val in cls.__dict__.items()
            if getattr(val, "_is_fork_case", False)
        )
        cls._case_results = _run_cases_in_fork_pool(cls, case_names, max_workers=5)

    def setUp(self) -> None:
        if not getattr(self, "_running_in_pool", False):
            return
        self.setUp_cap()
        self.mirror_dir = self.tmp / "mirror"
        self.mirror_dir.mkdir()
        self.env["CMUX_CI_STEP_GLAEDA_MIRROR_DIR"] = str(self.mirror_dir)
        self.env["IOS_LIVE_FILL"] = "0"

    def tip(self, text: str | None) -> None:
        """A bare cmux.git whose BRANCH holds scripts/ios-live/host.sh = text (no branch when text is None)."""
        bare = self.mirror_dir / "cmux.git"
        subprocess.run(["git", "init", "-q", "--bare", str(bare)], check=True, timeout=60)
        if text is None:
            return
        work = self.tmp / "tipwork"
        subprocess.run(["git", "init", "-q", "-b", BRANCH, str(work)], check=True, timeout=60)
        f = work / "scripts" / "ios-live" / "host.sh"
        f.parent.mkdir(parents=True)
        f.write_text(text)
        g = dict(os.environ, GIT_AUTHOR_NAME="t", GIT_AUTHOR_EMAIL="t@t", GIT_COMMITTER_NAME="t",
                 GIT_COMMITTER_EMAIL="t@t")
        subprocess.run(["git", "-C", str(work), "add", "-A"], check=True, env=g, timeout=60)
        subprocess.run(["git", "-C", str(work), "commit", "-q", "-m", "tip"], check=True, env=g, timeout=60)
        subprocess.run(["git", "-C", str(work), "push", "-q", str(bare), f"{BRANCH}:refs/heads/{BRANCH}"], check=True,
                       env=g, timeout=60)

    def installed(self, text: str) -> Path:
        b = self.root / "bin" / "supervise-host.sh"
        b.parent.mkdir(parents=True, exist_ok=True)
        b.write_text(text)
        return b

    @_fork_case
    def test_a_frozen_supervisor_is_replaced_by_the_tip_s(self) -> None:
        newer = "#!/usr/bin/env bash\nsupervisor_version=999\necho tip supervisor\n"
        self.tip(newer)
        b = self.installed("#!/usr/bin/env bash\nsupervisor_version=13\necho frozen\n")
        out = self.supervise_cap(200)
        self.assertEqual(b.read_text(), newer, out)
        self.assertIn("supervisor bin/supervise-host.sh: version 13 -> 999", out)
        self.assertEqual([p.name for p in b.parent.iterdir() if ".tip." in p.name], [])

    @_fork_case
    def test_an_older_tip_leaves_the_supervisor(self) -> None:
        self.tip("#!/usr/bin/env bash\nsupervisor_version=2\n")
        mine = "#!/usr/bin/env bash\nsupervisor_version=13\n"
        b = self.installed(mine)
        out = self.supervise_cap(200)
        self.assertEqual(b.read_text(), mine, out)
        self.assertNotIn("supervisor bin/supervise-host.sh", out)

    @_fork_case
    def test_a_tip_that_does_not_parse_is_not_installed(self) -> None:
        self.tip("#!/usr/bin/env bash\nsupervisor_version=999\nif then fi (\n")
        mine = "#!/usr/bin/env bash\nsupervisor_version=13\n"
        b = self.installed(mine)
        out = self.supervise_cap(200)
        self.assertEqual(b.read_text(), mine, out)

    @_fork_case
    def test_no_mirror_branch_no_change(self) -> None:
        self.tip(None)
        mine = "#!/usr/bin/env bash\nsupervisor_version=13\n"
        b = self.installed(mine)
        out = self.supervise_cap(200)
        self.assertEqual(b.read_text(), mine, out)

    @_fork_case
    def test_no_supervisor_installed_none_is_created(self) -> None:
        self.tip("#!/usr/bin/env bash\nsupervisor_version=999\n")
        self.supervise_cap(200)
        self.assertFalse((self.root / "bin" / "supervise-host.sh").exists())


if __name__ == "__main__":
    unittest.main()
