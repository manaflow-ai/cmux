#!/usr/bin/env python3
"""gh_app_token.sh and gh_budget_wait.sh never call each other in a loop.

2026-12-15 05:48Z, a CI host: an elastic runner's memory group (cmux.slice/cmux-ci.slice) hit its limit and the kernel
killed 42 processes, all `gh`. Each of its OOM dumps listed about 53,000 `gh` processes of 8 MB each, all bash: the
wrappers, nested. The box's sshd hung until the box was hard-rebooted. A second `--install` in a job recorded the
wrapper installed before it as the real gh. gh_app_token's then pointed at gh_budget_wait's and gh_budget_wait's at
gh_app_token's, and each runs its REAL_GH as a child, so one `gh` call nested without end.
"""
from __future__ import annotations

import os
import re
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
APP = ROOT / "scripts" / "ci" / "gh_app_token.sh"
BUDGET = ROOT / "scripts" / "ci" / "gh_budget_wait.sh"
REAL = "#!/bin/sh\necho call >> \"$FAKE_LOG\"\necho real-gh \"$@\"\n"


class WrapperLoop(unittest.TestCase):
    def setUp(self) -> None:
        t = tempfile.TemporaryDirectory()
        self.addCleanup(t.cleanup)
        self.tmp = Path(t.name)
        (self.tmp / "real").mkdir()
        (self.tmp / "temp").mkdir()
        real = self.tmp / "real" / "gh"
        real.write_text(REAL)
        real.chmod(0o755)
        self.real = real
        self.ghpath = self.tmp / "github_path"
        self.ghpath.write_text("")
        self.log = self.tmp / "calls"

    def env(self) -> dict[str, str]:
        # A step's PATH: GITHUB_PATH's entries, the newest first, before the runner's own
        added = [p for p in self.ghpath.read_text().splitlines() if p][::-1]
        return {"PATH": ":".join(added + [str(self.tmp / "real"), "/usr/bin", "/bin"]), "HOME": str(self.tmp),
                "RUNNER_TEMP": str(self.tmp / "temp"), "GITHUB_PATH": str(self.ghpath), "RUNNER_TRACKING_ID": "job1",
                "GH_APP_TOKEN": "ghs_app", "GH_FALLBACK_TOKEN": "ghs_actions", "FAKE_LOG": str(self.log)}

    def install(self, script: Path) -> None:
        subprocess.run(["bash", str(script), "--install"], env=self.env(), check=True, capture_output=True, timeout=30)

    def chain(self) -> list[str]:
        """The gh a step runs, then each wrapper's REAL_GH, to the first that is no wrapper (at most 8 hops)."""
        first = next(Path(d) / "gh" for d in self.env()["PATH"].split(":") if (Path(d) / "gh").is_file())
        hops = [str(first)]
        for _ in range(8):
            m = re.search(r"^REAL_GH='([^']*)'", Path(hops[-1]).read_text(), re.M)
            if not m:
                break
            hops.append(m.group(1))
        return hops

    def test_a_second_install_of_each_keeps_one_chain_to_the_real_gh(self) -> None:
        for script in (APP, BUDGET, APP, BUDGET):
            self.install(script)
        hops = self.chain()
        self.assertEqual(len(hops), len(set(hops)), f"the wrappers loop: {hops}")
        self.assertEqual(hops[-1], str(self.real), hops)

    def test_a_second_install_refreshes_the_app_token(self) -> None:
        self.install(APP)
        env = self.env() | {"GH_APP_TOKEN": "ghs_app2"}
        subprocess.run(["bash", str(APP), "--install"], env=env, check=True, capture_output=True, timeout=30)
        self.assertEqual((self.tmp / "temp" / "gh-app-token" / "token").read_text(), "ghs_app2")

    def test_a_loop_past_the_depth_bound_stops_without_calling_gh(self) -> None:
        self.install(APP)
        self.install(BUDGET)
        env = self.env() | {"CMUX_GH_WRAPPER_DEPTH": "64", "GH_TOKEN": "ghs_actions"}
        run = subprocess.run(["gh", "api", "repos/o/r/contents/x"], env=env, capture_output=True, text=True, timeout=30)
        self.assertNotEqual(run.returncode, 0)
        self.assertIn("gh wrapper loop", run.stderr)
        self.assertFalse(self.log.exists(), "the real gh was called")



def _run_pool_case(item):
    cls_name, method_name = item
    cls = globals()[cls_name]
    result = unittest.TestResult()
    cls(method_name).run(result)
    return (
        cls_name,
        method_name,
        result.testsRun,
        [(str(t), tb) for t, tb in result.failures],
        [(str(t), tb) for t, tb in result.errors],
        [(str(t), r) for t, r in result.skipped],
    )


def _maybe_run_parallel():
    import multiprocessing as mp  # noqa: PLC0415
    import os as _os  # noqa: PLC0415
    import sys as _sys  # noqa: PLC0415
    import time as _time  # noqa: PLC0415
    if (
        len(_sys.argv) > 1
        or _os.environ.get("TEST_GH_WRAPPER_LOOP_SERIAL") == "1"
        or _sys.platform == "win32"
    ):
        return
    loader = unittest.defaultTestLoader
    items = []
    for name, obj in sorted(globals().items()):
        if isinstance(obj, type) and issubclass(obj, unittest.TestCase) and obj is not unittest.TestCase:
            if (
                obj.setUpClass.__func__ is not unittest.TestCase.setUpClass.__func__
                or obj.tearDownClass.__func__ is not unittest.TestCase.tearDownClass.__func__
            ):
                return
            for m in loader.getTestCaseNames(obj):
                items.append((name, m))
    workers = min(8, _os.cpu_count() or 1, len(items))
    if workers <= 1:
        return
    t0 = _time.monotonic()
    ctx = mp.get_context("fork")
    with ctx.Pool(processes=workers) as pool:
        rows = list(pool.imap_unordered(_run_pool_case, items, chunksize=1))
    dt = _time.monotonic() - t0
    total = sum(r[2] for r in rows)
    fails = [f for r in rows for f in r[3]]
    errs = [e for r in rows for e in r[4]]
    skips = [s for r in rows for s in r[5]]
    for label, tb in errs:
        _sys.stderr.write("=" * 70 + f"\nERROR: {label}\n" + "-" * 70 + f"\n{tb}")
    for label, tb in fails:
        _sys.stderr.write("=" * 70 + f"\nFAIL: {label}\n" + "-" * 70 + f"\n{tb}")
    _sys.stderr.write("-" * 70 + f"\nRan {total} tests in {dt:.3f}s\n\n")
    if fails or errs:
        parts = []
        if fails:
            parts.append(f"failures={len(fails)}")
        if errs:
            parts.append(f"errors={len(errs)}")
        if skips:
            parts.append(f"skipped={len(skips)}")
        joined = ", ".join(parts)
        _sys.stderr.write(f"FAILED ({joined})\n")
        _sys.exit(1)
    suffix = f" (skipped={len(skips)})" if skips else ""
    _sys.stderr.write(f"OK{suffix}\n")
    _sys.exit(0)


if __name__ == "__main__":
    _maybe_run_parallel()
    unittest.main()
