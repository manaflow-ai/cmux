"""Exact tree lookups avoid redundant Git processes without changing key identity."""

import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts" / "ci"))
import cmux_tui_tree_key as key


class TreeObjectLookupTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        git_env = mock.patch.dict(os.environ, {"GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1"})
        git_env.start()
        self.addCleanup(git_env.stop)
        self.root = Path(tmp.name)
        self.git("init", "-q")
        for path, text in (
            ("schemas/a/f", "schema"),
            ("top", "blob"),
            ("cmux-tui/src/lib.rs", "runtime"),
            ("cmux-tui/docs/readme.md", "docs"),
        ):
            file = self.root / path
            file.parent.mkdir(parents=True, exist_ok=True)
            file.write_text(text)
        self.git("add", ".")
        self.git("-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid",
                 "-c", "core.hooksPath=/dev/null", "commit", "-qm", "fixture")
        root = mock.patch.object(key, "ROOT", self.root)
        root.start()
        self.addCleanup(root.stop)

    def git(self, *args):
        return subprocess.check_output(["git", "-C", str(self.root), *args], text=True).strip()

    def lookup(self, paths, calls):
        with mock.patch.object(key, "run_bounded", wraps=key.run_bounded) as run:
            found = key.tree_objects("HEAD", paths)
        self.assertIsNotNone(found)
        self.assertEqual(run.call_count, calls)
        for path, (_, _, oid) in found.items():
            self.assertEqual(oid, self.git("rev-parse", f"HEAD:{path}"))
        return found, run

    def test_complete_first_listing(self):
        found, _ = self.lookup(["top", "schemas", "top"], 1)
        self.assertEqual(set(found), {"top", "schemas"})

    def test_overlapping_parent_is_retried_by_itself(self):
        found, run = self.lookup(["top", "schemas", "schemas/a/f"], 2)
        self.assertEqual(set(found), {"top", "schemas", "schemas/a/f"})
        self.assertEqual(run.call_args.args[0][-2:], ["--", "schemas"])

    def test_missing_input_remains_unresolved(self):
        found, _ = self.lookup(["schemas", "schemas/a/f", "absent"], 2)
        self.assertEqual(set(found), {"schemas", "schemas/a/f"})

    def test_failed_listing_retains_per_path_fallback(self):
        with mock.patch.object(key, "run_bounded",
                               side_effect=subprocess.CalledProcessError(1, ["git", "ls-tree"])):
            self.assertIsNone(key.tree_objects("HEAD", ["schemas"]))

    def test_keys_match_the_per_path_oracle(self):
        inputs = self.root / "fixture.inputs"
        inputs.write_text("tree cmux-tui\ntree schemas\nblob schemas/a/f\nblob top\nblob absent\n")
        with mock.patch.object(key, "INPUTS", inputs):
            for version in key.KEY_VERSIONS:
                actual = key.tree_key("HEAD", version)
                with mock.patch.object(key, "tree_objects", return_value=None):
                    expected = key.tree_key("HEAD", version)
                self.assertEqual(actual, expected, version)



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
        or _os.environ.get("TEST_CMUX_TUI_TREE_OBJECTS_SERIAL") == "1"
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
