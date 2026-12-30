"""Pending-tree candidate walk: exact contiguous keys, oldest first, bounded processes."""

import os
import subprocess
import tempfile
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parents[1] / "scripts/ci/nightly-steps/resolve-tree-pending.sh"
FAKE_KEY = '''import os
import subprocess
import sys


def git(*args):
    return subprocess.check_output(["git", *args], text=True).strip()


def tree_key(revision, version="v2"):
    assert version == "v2"
    with open(os.environ["KEY_CALLS"], "a") as log:
        log.write(f"{os.getpid()} {git('rev-parse', revision)}\\n")
    return git("rev-parse", f"{revision}:payload")


if __name__ == "__main__":
    assert sys.argv[1:3] == ["--version", "v2"]
    print(tree_key(sys.argv[3]))
'''


def _git_env():
    return {**os.environ, "GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1"}


class PendingTreeWalkTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.git("init", "-q", "-b", "main")
        (self.root / "scripts/ci").mkdir(parents=True)
        (self.root / "scripts/ci/cmux_tui_tree_key.py").write_text(FAKE_KEY)
        (self.root / "scripts/cmux-next").mkdir()
        (self.root / "scripts/cmux-next/pin-cmux-tui.sh").write_text('exit "${VERIFY_RC:-1}"\n')

    def git(self, *args):
        return subprocess.check_output(
            ["git", "-c", "core.hooksPath=/dev/null", "-c", "maintenance.auto=false", "-c", "gc.auto=0", *args],
            cwd=self.root,
            env=_git_env(),
            text=True,
        ).strip()

    def commit_chain(self, payloads):
        """Build a linear commit chain in one git fast-import call (identical trees/commits to serial git commit)."""
        script_bytes = (self.root / "scripts/ci/cmux_tui_tree_key.py").read_bytes()
        pin_bytes = (self.root / "scripts/cmux-next/pin-cmux-tui.sh").read_bytes()
        stream = bytearray()
        base_ts = 1700000000
        for idx, payload in enumerate(payloads, 1):
            ts = base_ts + idx
            stream.extend(f"commit refs/heads/main\nmark :{idx}\n".encode())
            stream.extend(f"committer Fixture <fixture@example.invalid> {ts} +0000\n".encode())
            stream.extend(b"data 7\nfixture\n")
            if idx == 1:
                stream.extend(f"M 100644 inline scripts/ci/cmux_tui_tree_key.py\ndata {len(script_bytes)}\n".encode())
                stream.extend(script_bytes + b"\n")
                stream.extend(f"M 100644 inline scripts/cmux-next/pin-cmux-tui.sh\ndata {len(pin_bytes)}\n".encode())
                stream.extend(pin_bytes + b"\n")
            if payload is None:
                stream.extend(b"D payload\n")
            else:
                pb = payload.encode("utf-8")
                stream.extend(f"M 100644 inline payload\ndata {len(pb)}\n".encode())
                stream.extend(pb + b"\n")
        stream.extend(b"done\n")
        subprocess.run(
            ["git", "-c", "core.hooksPath=/dev/null", "-c", "maintenance.auto=false", "-c", "gc.auto=0", "fast-import", "--quiet", "--done"],
            cwd=self.root,
            env=_git_env(),
            input=bytes(stream),
            capture_output=True,
            check=True,
        )
        return self.git("rev-list", "--reverse", "HEAD").splitlines()

    def resolve(self, **overrides):
        env = {**_git_env(), "TIP_SHA": self.git("rev-parse", "HEAD"),
               "TRACK": "nightly-next", "GITHUB_REF": "refs/heads/nightly-next",
               "NIGHTLY_COMPILE_ARCHS": "arm64", "CMUX_TUI_TREE_REQUIRE_X86_64": "0",
               "VERIFY_RC": "1", "GITHUB_OUTPUT": str(self.root / "out"),
               "GITHUB_STEP_SUMMARY": str(self.root / "summary"),
               "KEY_CALLS": str(self.root / "calls"), **overrides}
        subprocess.run(["bash", str(SCRIPT)], cwd=self.root, env=env,
                              capture_output=True, text=True, check=True, stdin=subprocess.DEVNULL, timeout=300)
        result = dict(line.split("=", 1) for line in (self.root / "out").read_text().splitlines())
        calls = [line.split() for line in (self.root / "calls").read_text().splitlines()]
        return result, calls

    def test_long_same_key_walk_uses_one_ancestry_process(self):
        commits = self.commit_chain(["same"] * 42)
        result, calls = self.resolve()
        self.assertEqual(result["candidates"].split(), commits[-40:])
        self.assertEqual(result["source_commit"], commits[-1])
        self.assertEqual(result["fallback"], "")
        self.assertEqual([sha for _, sha in calls], list(reversed(commits[-40:])))
        self.assertEqual(len({pid for pid, _ in calls}), 2)

    def test_stops_at_first_different_key(self):
        _, different, first, tip = self.commit_chain(["same", "different", "same", "same"])
        result, calls = self.resolve()
        self.assertEqual(result["candidates"].split(), [first, tip])
        self.assertEqual([sha for _, sha in calls], [tip, first, different])

    def test_failed_key_keeps_only_verified_prefix(self):
        _, absent, tip = self.commit_chain(["same", None, "same"])
        result, calls = self.resolve(VERIFY_RC="2")
        self.assertEqual(result["candidates"], tip)
        self.assertEqual([sha for _, sha in calls], [tip, absent])
        self.assertEqual(result["tree_pending"], "true")

    def test_published_tip_skips_walk(self):
        [tip] = self.commit_chain(["same"])
        result, calls = self.resolve(VERIFY_RC="0")
        self.assertEqual(result, {"tree_pending": "false"})
        self.assertEqual([sha for _, sha in calls], [tip])

    def test_intel_rc_dry_run_skips_walk(self):
        [tip] = self.commit_chain(["same"])
        result, calls = self.resolve(TRACK="rc", GITHUB_REF="refs/heads/rc-dry/fixture")
        self.assertEqual(result, {"tree_pending": "false"})
        self.assertEqual([sha for _, sha in calls], [tip])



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
        or _os.environ.get("TEST_NIGHTLY_PENDING_TREE_WALK_SERIAL") == "1"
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
