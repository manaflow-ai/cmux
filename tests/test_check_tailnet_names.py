#!/usr/bin/env python3
"""scripts/ci/check_tailnet_names.py: a new real tailnet name or address in a tracked file fails, placeholders and
the known ones (the baseline) pass, and the log never carries the match."""
import contextlib
import importlib.util
import io
import os
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("check_tailnet_names", ROOT / "scripts/ci/check_tailnet_names.py")
check = importlib.util.module_from_spec(spec)
spec.loader.exec_module(check)


def _git_iso_env() -> dict[str, str]:
    env = dict(os.environ)
    env["GIT_CONFIG_GLOBAL"] = os.devnull
    env["GIT_CONFIG_NOSYSTEM"] = "1"
    return env


def repo(files: dict[str, str], case: unittest.TestCase | None = None) -> Path:
    root = Path(tempfile.mkdtemp())
    if case is not None:
        case.addCleanup(shutil.rmtree, root, True)
    env = _git_iso_env()
    subprocess.run(["git", "-c", "core.hooksPath=/dev/null", "init", "-q", str(root)], check=True, env=env)
    for rel, text in files.items():
        (root / rel).parent.mkdir(parents=True, exist_ok=True)
        (root / rel).write_text(text)
    subprocess.run(["git", "-c", "core.hooksPath=/dev/null", "-C", str(root), "add", "-A"], check=True, env=env)
    return root


class TailnetNames(unittest.TestCase):
    def setUp(self):
        env_p = mock.patch.dict(os.environ, {"GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1"})
        env_p.start()
        self.addCleanup(env_p.stop)

    def test_real_names_and_addresses_count_and_placeholders_pass(self):
        root = repo({
            "a/real.ts": 'const H = "box.tail9f8e7d.ts.net"; const IP = "100.101.7.9";\n',
            "a/custom.md": "reach it at studio.some-team.ts.net\n",
            "a/placeholders.rs": ('let a = "vm.tail.ts.net"; let b = "h.tail1234.ts.net"; let c = "x.example.ts.net";\n'
                                  'let d = "100.64.0.7"; let e = "100.100.100.100"; let f = "100.64.0.0/10";\n'
                                  'let g = "10.0.0.1"; let h = "100.200.1.1"; let i = "n.example-tailnet.ts.net";\n'),
        }, self)
        self.assertEqual(check.counts(root), {"a/real.ts": 2, "a/custom.md": 1})
        self.assertEqual(check.counts(root, ["a/custom.md", "a/placeholders.rs"]), {"a/custom.md": 1})
        self.assertEqual(check.counts(root, []), {})

    def test_reserved_spec_addresses_are_not_tailnet_addresses(self):
        # Addresses Tailscale never gives a node (its service ranges 100.100.0.0/24 and 100.100.100.0/24, the
        # ChromeOS range 100.115.92.0/23), the top edge of 100.64.0.0/10, and non-canonical (leading-zero) forms
        # name no machine: tests of range checks need them verbatim.
        root = repo({
            "a/spec.ts": ('const A = ["100.127.255.255", "100.127.255.254", "100.100.100.200", "100.100.0.1",\n'
                          '  "100.115.92.1", "100.115.93.7", "100.64.01.2", "100.100.100.53"];\n'),
            "a/real.ts": ('const B = ["100.101.7.9", "100.100.5.7", "100.115.94.1", "100.127.255.253",\n'
                          '  "100.127.254.255", "box.tail9f8e7d.ts.net"];\n'),
        }, self)
        self.assertEqual(check.counts(root), {"a/real.ts": 6})

    def test_changed_reads_the_commit_against_its_parent(self):
        root = repo({"a/old.ts": "x\n"}, self)
        git = ["git", "-c", "core.hooksPath=/dev/null", "-C", str(root), "-c", "user.name=t", "-c", "user.email=t@example.com"]
        subprocess.run([*git, "commit", "-qm", "one"], check=True, env=_git_iso_env())
        self.assertIsNone(check.changed(root))
        (root / "a/new.ts").write_text('const H = "box.tail9f8e7d.ts.net";\n')
        subprocess.run([*git, "add", "-A"], check=True, env=_git_iso_env())
        subprocess.run([*git, "commit", "-qm", "two"], check=True, env=_git_iso_env())
        self.assertEqual(check.changed(root), ["a/new.ts"])
        self.assertEqual(check.counts(root, check.changed(root)), {"a/new.ts": 1})

    def test_baseline_only_goes_down(self):
        found = {"a/real.ts": 2, "a/new.ts": 1}
        self.assertEqual(len(check.problems(found, {})), 2)
        self.assertEqual(check.problems(found, {"a/real.ts": 2, "a/new.ts": 1}), [])
        self.assertEqual(len(check.problems(found, {"a/real.ts": 1, "a/new.ts": 1})), 1)

    def test_the_message_never_carries_the_match(self):
        line = check.problems({"a/real.ts": 1}, {})[0]
        self.assertNotIn("ts.net", line)
        self.assertIn("a/real.ts", line)

    def test_this_tree_is_within_its_baseline(self):
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            code = check.main([])
        self.assertEqual(code, 0, out.getvalue())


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
        or _os.environ.get("TEST_CHECK_TAILNET_NAMES_SERIAL") == "1"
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
