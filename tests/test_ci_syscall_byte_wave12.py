#!/usr/bin/env python3
"""Unit tests for Wave 12 syscall & byte-level optimizations across cmux/scripts/ci/."""
from __future__ import annotations

import hashlib
import os
import sys
import tempfile
import unittest
import zlib
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "cmux" / "scripts" / "ci"))

import launch_tti_check as tti  # noqa: E402
import new_red_only_base_cache as base_cache  # noqa: E402
import node_product_cache as npc  # noqa: E402
import staged_tests  # noqa: E402
import startup_paths  # noqa: E402


class PersistedFormatsScandirTests(unittest.TestCase):
    @unittest.skipIf(sys.version_info < (3, 11), "persisted_formats requires stdlib tomllib")
    def test_test_files_prunes_node_modules_and_finds_real_tests(self):
        import persisted_formats as pf  # noqa: PLC0415

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            real = root / "webviews" / "src" / "store.test.ts"
            real.parent.mkdir(parents=True)
            real.write_text("test('ok', () => {})\n")
            nm = root / "webviews" / "node_modules" / "pkg" / "fake.test.ts"
            nm.parent.mkdir(parents=True)
            nm.write_text("test('skip', () => {})\n")
            surface = pf.SURFACES[1]
            label, found = pf.test_files(root, surface, "webviews/src/store.ts")
            self.assertIn("webviews", label)
            self.assertEqual(found, [real])


class StagedTestsScandirAndCacheTests(unittest.TestCase):
    def test_staged_copies_and_overlay_skip_pycache_and_refuse_symlink_parent(self):
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            ci_root = base / "ci-stable"
            tree = base / "worktree"
            (ci_root / "scripts" / "ci").mkdir(parents=True)
            (ci_root / "tests" / "__pycache__").mkdir(parents=True)
            (ci_root / "staged" / "tests").mkdir(parents=True)
            tree.mkdir()

            script_f = ci_root / "scripts" / "ci" / "demo.py"
            test_f = ci_root / "tests" / "test_demo.py"
            pyc_f = ci_root / "tests" / "__pycache__" / "test_demo.cpython-312.pyc"
            staged_f = ci_root / "staged" / "tests" / "test_demo.py"
            script_f.write_text("print('hi')\n")
            test_f.write_text("assert True\n")
            pyc_f.write_bytes(b"pyc")
            staged_f.write_text("assert 1 == 1\n")
            (ci_root / "staged" / "tests" / "test_demo.py.base").write_text("a" * 40 + "\n")

            copies = staged_tests.staged_copies(ci_root / "staged")
            self.assertEqual(
                copies,
                {"tests/test_demo.py": {staged_f: hashlib.sha256(b"assert 1 == 1\n").hexdigest()}},
            )

            staged_tests.overlay(ci_root, tree)
            self.assertTrue((tree / "scripts" / "ci" / "demo.py").is_file())
            self.assertTrue((tree / "tests" / "test_demo.py").is_file())
            self.assertFalse((tree / "tests" / "__pycache__").exists())

            # Refuses overlaying through a symlinked parent directory.
            tree2 = base / "worktree2"
            outside = base / "outside"
            tree2.mkdir()
            outside.mkdir()
            os.symlink(outside, tree2 / "tests")
            with self.assertRaises(SystemExit):
                staged_tests.overlay(ci_root, tree2)


class NewRedOnlyBaseCacheHashTreeTests(unittest.TestCase):
    def test_hash_tree_deterministic_and_rejects_git_or_symlink(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp) / "overlay"
            (root / "scripts" / "ci").mkdir(parents=True)
            (root / "tests").mkdir(parents=True)
            f1 = root / "scripts" / "ci" / "a.py"
            f2 = root / "tests" / "test_a.py"
            f1.write_bytes(b"print(1)\n")
            f2.write_bytes(b"assert 1\n")

            d1 = base_cache._hash_tree(root, ("scripts/ci", "tests", "staged", "infra-only.txt"))
            self.assertIsNotNone(d1)
            f2.write_bytes(b"assert 2\n")
            d2 = base_cache._hash_tree(root, ("scripts/ci", "tests", "staged", "infra-only.txt"))
            self.assertNotEqual(d1, d2)

            os.symlink(f1, root / "tests" / "bad_link.py")
            self.assertIsNone(base_cache._hash_tree(root, ("scripts/ci", "tests")))


class LaunchTtiAndStartupPathsTests(unittest.TestCase):
    @unittest.skipUnless(sys.platform.startswith("linux"), "Linux /proc test")
    def test_running_pids_and_own_executables_zero_fork_and_mock_safe(self):
        with mock.patch("ci_process_tree.subprocess.Popen", side_effect=AssertionError("ps must not run")):
            pids = tti.running_pids(Path(sys.executable))
            self.assertIn(os.getpid(), pids)
            own = dict(startup_paths.own_executables())
            self.assertIn(os.getpid(), own)
        with mock.patch.object(tti, "run_bounded", return_value=mock.Mock(stdout=f"{os.getpid()} /fake/bin\n")):
            self.assertEqual(tti.running_pids(Path("/fake/bin")), {os.getpid()})
        with mock.patch.object(startup_paths, "run_text", return_value=(0, "4242 /App.app/Contents/MacOS/cmux\n")):
            self.assertEqual(startup_paths.own_executables(), [(4242, "/App.app/Contents/MacOS/cmux")])

    def test_bundle_has_input_mark_scandir_plain_and_deflate(self):
        with tempfile.TemporaryDirectory() as tmp:
            app = Path(tmp) / "cmux.app"
            res = app / "Contents" / "Resources" / "agent-pane"
            res.mkdir(parents=True)
            (res / "icon.png").write_bytes(b"\x89PNG")
            self.assertFalse(tti.bundle_has_input_mark(app))
            comp = zlib.compressobj(wbits=-15)
            payload = comp.compress(b"prefix " + tti.INPUT_MARK_MESSAGE + b" suffix") + comp.flush()
            (res / "pane.js.deflate").write_bytes(payload)
            self.assertTrue(tti.bundle_has_input_mark(app))


class NodeProductCacheStreamingCopyTests(unittest.TestCase):
    def test_copy_verified_streaming_memoryview_matches_digest(self):
        with tempfile.TemporaryDirectory() as tmp:
            src = Path(tmp) / "src.tar"
            dst = Path(tmp) / "dst.tar"
            data = os.urandom(3 * 1024 * 1024 + 123)
            src.write_bytes(data)
            expected = hashlib.sha256(data).hexdigest()
            with mock.patch.object(npc, "_clonefile", return_value=False):
                size = npc._copy_verified(src, dst, expected)
            self.assertEqual(size, len(data))
            self.assertEqual(dst.read_bytes(), data)


if __name__ == "__main__":
    unittest.main(verbosity=2)
