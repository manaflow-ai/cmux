#!/usr/bin/env python3
"""Unit tests for focused_tests.py fast AST _Index, sparse declared_reads, tracked_folder_counts,
RAW_READS_CACHE content-addressed caching, and shared inventory/corpus reuse."""
from __future__ import annotations

import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts" / "ci"))
import focused_tests  # noqa: E402


_GIT_ENV_PATCH = mock.patch.dict(os.environ, {"GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1"})
_GIT_ENV_ON = False


def setUpModule() -> None:
    global _GIT_ENV_ON
    if _GIT_ENV_ON:
        return
    _GIT_ENV_PATCH.start()
    _GIT_ENV_ON = True


def tearDownModule() -> None:
    global _GIT_ENV_ON
    if not _GIT_ENV_ON:
        return
    _GIT_ENV_ON = False
    _GIT_ENV_PATCH.stop()


class FocusedTestsSpeedAndParityTest(unittest.TestCase):

    def test_tracked_folder_counts_fast_and_special_paths_match_pathlib(self) -> None:
        cases = [
            set(),
            {"README.md"},
            {"a/b/c.py", "a/b/d.py", "a/e.py", "x/y/z/w.rs"},
            {"./a/b.py", "a//b/c.py", "dir/sub/", "/abs/path/file.txt", "normal/file.py"},
        ]
        for files in cases:
            expected: dict[str, int] = {}
            for f in files:
                folder = str(Path(f).parent)
                for name in (folder, *(str(parent) for parent in Path(folder).parents)):
                    if name != ".":
                        expected[name] = expected.get(name, 0) + 1
            self.assertEqual(focused_tests.tracked_folder_counts(files), expected, f"mismatch for {files}")

    def test_python_imports_handles_multiline_and_no_import_fast_path(self) -> None:
        self.assertEqual(focused_tests.python_imports("x = 1\ny = 'hello'\n"), set())
        src = (
            "import os, sys\n"
            "  from foo.bar import (baz, qux as q)\n"
            "\timport pkg.sub.mod\n"
            "# not an import: from fake import nope\n"
            "s = 'import not_a_line_start'\n"
        )
        self.assertEqual(
            focused_tests.python_imports(src),
            {"os", "sys", "foo", "bar", "baz", "qux", "pkg", "sub", "mod"},
        )

    def test_sparse_declared_reads_and_asserted_only_cover_all_ast_forms(self) -> None:
        source = "\n".join(
            [
                "from pathlib import Path",
                "import subprocess",
                "ROOT = Path(__file__).resolve().parents[1]",
                "STATIC_FILE = ROOT / 'docs/guide.md'",
                "ITEMS = ('apps/a.txt', 'apps/b.txt')",
                "def check():",
                "    raw = (ROOT / 'scripts/ci/foo.py').read_text()",
                "    for item in ITEMS:",
                "        (ROOT / item).read_text()",
                "    for p in (ROOT / 'crates/demo').rglob('*.rs'):",
                "        p.read_text()",
                "    out = subprocess.check_output(['git', 'ls-files', '--', 'tools/x'], cwd=ROOT)",
                "    self.assertIn('only/asserted.md', raw)",
                "    self.assertIn('docs/guide.md', raw)",
                "    return out",
            ]
        )
        declared, expected, enumerates = focused_tests._raw_reads(source)
        self.assertTrue(enumerates)
        self.assertEqual(declared, focused_tests.declared_reads(source))
        all_asserted = focused_tests.asserted_only(source)
        self.assertEqual(expected, all_asserted & declared)
        self.assertIn("scripts/ci/foo.py", declared)
        self.assertIn("apps/a.txt", declared)
        self.assertIn("apps/b.txt", declared)
        self.assertIn("crates/demo", declared)
        self.assertIn("tools/x", declared)
        self.assertIn("only/asserted.md", all_asserted)
        self.assertNotIn("scripts/ci/foo.py", all_asserted)

    def test_raw_reads_cache_cold_warm_edit_opt_out_and_corrupt_json(self) -> None:
        src_a = "from pathlib import Path\n(Path('.') / 'docs/a.md').read_text()\n"
        src_b = "from pathlib import Path\n(Path('.') / 'docs/b.md').read_text()\n"
        src_c = "from pathlib import Path\n(Path('.') / 'docs/c.md').read_text()\n"
        with tempfile.TemporaryDirectory() as tmp:
            cache_file = Path(tmp) / "raw-reads-v1.json"
            with mock.patch.object(focused_tests, "RAW_READS_CACHE", cache_file), mock.patch.dict(
                os.environ, {"CMUX_FOCUSED_TESTS_CACHE": "1"}, clear=False
            ):
                # Cold run populates cache
                with mock.patch.object(
                    focused_tests, "_raw_reads", wraps=focused_tests._raw_reads
                ) as spy:
                    res1 = focused_tests._raw_reads_of([src_a, src_b])
                    self.assertEqual(spy.call_count, 2)
                self.assertIn("docs/a.md", res1[src_a][0])
                self.assertIn("docs/b.md", res1[src_b][0])
                self.assertTrue(cache_file.is_file())

                # Warm run hits cache with 0 AST parses
                with mock.patch.object(
                    focused_tests, "_raw_reads", wraps=focused_tests._raw_reads
                ) as spy:
                    res2 = focused_tests._raw_reads_of([src_a, src_b])
                    self.assertEqual(spy.call_count, 0)
                self.assertEqual(res1, res2)

                # Editing 1 file only recomputes that 1 file
                with mock.patch.object(
                    focused_tests, "_raw_reads", wraps=focused_tests._raw_reads
                ) as spy:
                    res3 = focused_tests._raw_reads_of([src_a, src_c])
                    self.assertEqual(spy.call_count, 1)
                self.assertIn("docs/c.md", res3[src_c][0])

                # Corrupt cache file fails closed and recovers cleanly
                cache_file.write_text("{not-valid-json", encoding="utf-8")
                with mock.patch.object(
                    focused_tests, "_raw_reads", wraps=focused_tests._raw_reads
                ) as spy:
                    res4 = focused_tests._raw_reads_of([src_a, src_c])
                    self.assertEqual(spy.call_count, 2)
                self.assertEqual(res3, res4)

            # Opt-out bypasses disk cache completely
            with mock.patch.object(focused_tests, "RAW_READS_CACHE", cache_file), mock.patch.dict(
                os.environ, {"CMUX_FOCUSED_TESTS_CACHE": "0"}, clear=False
            ):
                with mock.patch.object(
                    focused_tests, "_raw_reads", wraps=focused_tests._raw_reads
                ) as spy:
                    res5 = focused_tests._raw_reads_of([src_a, src_c])
                    self.assertEqual(spy.call_count, 2)
                self.assertEqual(res3, res5)

    def test_plan_reuses_single_tracked_inventory_and_caches_helper_reads(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            repo = Path(tmp) / "repo"
            cache_file = Path(tmp) / "raw-reads-v1.json"
            repo.mkdir()
            (repo / "tests").mkdir()
            (repo / "docs").mkdir()
            (repo / "docs" / "spec.md").write_text("hello\n", encoding="utf-8")
            (repo / "tests" / "helper_mod.py").write_text(
                "from pathlib import Path\n"
                "def load_spec(root):\n"
                "    return (root / 'docs/spec.md').read_text()\n",
                encoding="utf-8",
            )
            (repo / "tests" / "test_demo.py").write_text(
                "import helper_mod\n"
                "def test_it():\n"
                "    assert helper_mod.load_spec\n",
                encoding="utf-8",
            )
            subprocess.run(["git", "-c", "core.hooksPath=/dev/null", "init", "-q", "--template="], cwd=repo, check=True)
            subprocess.run(["git", "-c", "core.hooksPath=/dev/null", "add", "."], cwd=repo, check=True)

            with mock.patch.object(focused_tests, "RAW_READS_CACHE", cache_file), mock.patch.dict(
                os.environ, {"CMUX_FOCUSED_TESTS_CACHE": "1"}, clear=False
            ):
                # Cold plan calls tracked_inventory once and finds test_demo via helper_mod
                with mock.patch.object(
                    focused_tests, "tracked_inventory", wraps=focused_tests.tracked_inventory
                ) as inv_spy:
                    plan1 = focused_tests.plan(repo, ["docs/spec.md"], python_only=True)
                    self.assertEqual(inv_spy.call_count, 1)
                paths1 = [item["path"] for item in plan1["python"]]
                self.assertIn("tests/test_demo.py", paths1)

                # Warm plan executes 0 _raw_reads calls (both test_demo.py and helper_mod.py cached!)
                with mock.patch.object(
                    focused_tests, "_raw_reads", wraps=focused_tests._raw_reads
                ) as raw_spy:
                    plan2 = focused_tests.plan(repo, ["docs/spec.md"], python_only=True)
                    self.assertEqual(raw_spy.call_count, 0)
                self.assertEqual(plan1, plan2)

    def test_plan_compat_with_legacy_3arg_monkeypatched_test_reads(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            repo = Path(tmp) / "repo"
            repo.mkdir()
            (repo / "tests").mkdir()
            (repo / "docs").mkdir()
            (repo / "scripts" / "ci").mkdir(parents=True)
            (repo / "docs" / "spec.md").write_text("hello\n", encoding="utf-8")
            (repo / "scripts" / "ci" / "tool.py").write_text("VALUE = 1\n", encoding="utf-8")
            (repo / "tests" / "test_demo.py").write_text(
                "import tool\n"
                "from pathlib import Path\n"
                "def test_it(root):\n"
                "    return (root / 'docs/spec.md').read_text(), tool.VALUE\n",
                encoding="utf-8",
            )
            subprocess.run(["git", "-c", "core.hooksPath=/dev/null", "init", "-q", "--template="], cwd=repo, check=True)
            subprocess.run(["git", "-c", "core.hooksPath=/dev/null", "add", "."], cwd=repo, check=True)

            # Mimic cmux/tests/test_invalidation_cases.py: 3-arg monkeypatch without kwargs.
            orig = focused_tests.test_reads
            cached: dict[Path, dict[str, set[str]]] = {}
            calls: list[int] = []

            def _cached_reads(root, corpus, modules):
                calls.append(1)
                if root not in cached:
                    cached[root] = orig(root, corpus, modules)
                return cached[root]

            with mock.patch.object(focused_tests, "test_reads", _cached_reads):
                plan_data = focused_tests.plan(repo, ["docs/spec.md"], python_only=True)
                plan_py = focused_tests.plan(repo, ["scripts/ci/tool.py"], python_only=True)

            self.assertEqual(len(calls), 2)
            self.assertIn("tests/test_demo.py", [row["path"] for row in plan_data["python"]])
            self.assertIn("tests/test_demo.py", [row["path"] for row in plan_py["python"]])

            # A 4-arg monkeypatch accepting only inventory receives inventory and not imports_by_text.
            seen_inv: list[object] = []

            def _inv_only_reads(root, corpus, modules, *, inventory=None):
                seen_inv.append(inventory)
                return orig(root, corpus, modules, inventory=inventory)

            with mock.patch.object(focused_tests, "test_reads", _inv_only_reads):
                plan_inv = focused_tests.plan(repo, ["scripts/ci/tool.py"], python_only=True)

            self.assertEqual(len(seen_inv), 1)
            self.assertIsInstance(seen_inv[0], list)
            self.assertIn("tests/test_demo.py", [row["path"] for row in plan_inv["python"]])

    def test_plan_fast_path_passes_inventory_and_imports_by_text(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            repo = Path(tmp) / "repo"
            repo.mkdir()
            (repo / "tests").mkdir()
            (repo / "docs").mkdir()
            (repo / "scripts" / "ci").mkdir(parents=True)
            (repo / "docs" / "spec.md").write_text("hello\n", encoding="utf-8")
            (repo / "scripts" / "ci" / "tool.py").write_text("VALUE = 1\n", encoding="utf-8")
            (repo / "tests" / "test_demo.py").write_text(
                "import tool\n"
                "from pathlib import Path\n"
                "def test_it(root):\n"
                "    return (root / 'docs/spec.md').read_text(), tool.VALUE\n",
                encoding="utf-8",
            )
            subprocess.run(["git", "-c", "core.hooksPath=/dev/null", "init", "-q", "--template="], cwd=repo, check=True)
            subprocess.run(["git", "-c", "core.hooksPath=/dev/null", "add", "."], cwd=repo, check=True)

            # 1) Unpatched fast path (test_reads is _DEFAULT_TEST_READS): tracked_inventory runs once
            #    and python_imports is not re-run inside test_reads for already-parsed corpus texts.
            self.assertIs(focused_tests.test_reads, focused_tests._DEFAULT_TEST_READS)
            with mock.patch.object(
                focused_tests, "tracked_inventory", wraps=focused_tests.tracked_inventory
            ) as inv_spy, mock.patch.object(
                focused_tests, "python_imports", wraps=focused_tests.python_imports
            ) as imp_spy:
                plan_unpatched = focused_tests.plan(repo, ["scripts/ci/tool.py"], python_only=True)
                self.assertEqual(inv_spy.call_count, 1)
                # PythonImports parses each .py file once (scripts/ci/tool.py + tests/test_demo.py);
                # test_reads must reuse imports_by_text rather than re-parsing tests/test_demo.py.
                self.assertEqual(imp_spy.call_count, 2)
            self.assertIn("tests/test_demo.py", [row["path"] for row in plan_unpatched["python"]])

            # 2) Spy wrapper (wraps=focused_tests.test_reads) receives both inventory and imports_by_text.
            with mock.patch.object(
                focused_tests, "test_reads", wraps=focused_tests.test_reads
            ) as reads_spy:
                plan_wrapped = focused_tests.plan(repo, ["scripts/ci/tool.py"], python_only=True)
                self.assertEqual(reads_spy.call_count, 1)
                _, kwargs = reads_spy.call_args
                self.assertIsInstance(kwargs.get("inventory"), list)
                self.assertIsInstance(kwargs.get("imports_by_text"), dict)
                self.assertTrue(kwargs["imports_by_text"])
            self.assertEqual(plan_unpatched, plan_wrapped)


_PARENTS = Path(__file__).resolve().parents
_TOOLS = _PARENTS[2] / "tools" if len(_PARENTS) > 2 else None
if _TOOLS is not None and (_TOOLS / "parallel_unittest.py").is_file():
    _tools_s = str(_TOOLS)
    if _tools_s not in sys.path:
        sys.path.insert(0, _tools_s)
    import parallel_unittest  # noqa: E402
    parallel_unittest.install_module_pool(__name__, serial_env="CMUX_TEST_FOCUSED_TESTS_SPEED_SERIAL", chunksize=1)


if __name__ == "__main__":
    unittest.main()
