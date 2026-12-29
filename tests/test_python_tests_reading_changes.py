#!/usr/bin/env python3
"""The detector for "a PR edits a file a Python test reads, and the test does not run" (python_tests_reading_changes.py)."""
import atexit
import contextlib
import inspect
import io
import os
import re
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock
# tests/git_fixture_env.py, loaded by path: `python3 -I` puts no script folder on sys.path.
import importlib.util as _git_fixture_importlib  # noqa: E402
from os import path as _git_fixture_path  # noqa: E402
_git_fixture_spec = _git_fixture_importlib.spec_from_file_location(
    "git_fixture_env", _git_fixture_path.join(_git_fixture_path.dirname(_git_fixture_path.abspath(__file__)), "git_fixture_env.py"))
git_fixture_env = _git_fixture_importlib.module_from_spec(_git_fixture_spec)
_git_fixture_spec.loader.exec_module(git_fixture_env)

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))
import focused_tests  # noqa: E402

STEP_INPUTS = "ci/test-reads.txt"


def without_gate_env(env):
    """env less every variable scripts/ci/new_red_only.sh reads or hands its command, and CI_STEP_DEADLINE, which
    ci_steps.py hands the gate. A test run inside the gate's base pass or its run-it-again-alone pass inherits them,
    and the gate fixtures it spawns then take that pass's branch: cmux#85529 (job 153349555317) recorded
    ['base', 'base'] for ['head', 'base', 'recheck']. The names are read from the gate, so a new one is dropped too."""
    gate = (Path(__file__).resolve().parents[1] / "scripts/ci/new_red_only.sh").read_text()
    names = {"CI_STEP_DEADLINE", *re.findall(r"\b(?:CMUX_)?NEW_RED_ONLY_[A-Z0-9_]+", gate),
             *re.findall(r'\b([A-Z][A-Z0-9_]*)="\$', gate)}
    return {key: value for key, value in env.items()
            if key not in names and not re.match(r"(?:CMUX_)?NEW_RED_ONLY_", key)}


def _workflows_checking_out(name: str) -> list[str]:
    """The workflows whose checkouts still name the committed map `name`."""
    return sorted(p.name for p in (ROOT / ".github" / "workflows").glob("*.yml") if name in p.read_text())


_TREE_DIRS: list[Path] = []
_TREE_OWNER_PID = os.getpid()


def _cleanup_tree_dirs() -> None:
    if os.getpid() != _TREE_OWNER_PID:
        return
    for d in _TREE_DIRS:
        shutil.rmtree(d, ignore_errors=True)
    _TREE_DIRS.clear()


atexit.register(_cleanup_tree_dirs)


def tree(files: dict[str, str]) -> Path:
    root = Path(tempfile.mkdtemp())
    _TREE_DIRS.append(root)
    for name, text in files.items():
        (root / name).parent.mkdir(parents=True, exist_ok=True)
        (root / name).write_text(text)
    subprocess.run(["git", "-C", str(root), "init", "-q"], check=True)
    subprocess.run(["git", "-C", str(root), "add", "-A"], check=True)
    return root


def selected(root: Path, *changed: str) -> dict[str, str]:
    kwargs: dict[str, object] = {}
    try:
        params = inspect.signature(focused_tests.plan).parameters
    except (TypeError, ValueError):
        params = {}
    if "python_only" in params:
        kwargs["python_only"] = True
    return {t["path"]: t["why"] for t in focused_tests.plan(root, list(changed), **kwargs)["python"]}


class IndexedReadsTests(unittest.TestCase):
    def test_index_preserves_scan_matches_and_first_sorted_reason(self) -> None:
        from itertools import combinations, product

        refs = ("a", "a/", "a/b", "a/b/c", "a/bb", "a//b", "x/y")
        choices = [set(c) for n in range(3) for c in combinations(refs, n)]
        paths = (*refs, "a/b/c/d", "a/bbb", "a//b/c", "ab", "x/y/z", "z")
        for left, right in product(choices, repeat=2):
            reads = {"tests/test_a.py": left, "tests/test_b.py": right}
            indexed = focused_tests.index_readers(reads)
            for path in paths:
                expected = {}
                for name, found in reads.items():
                    via = next((r for r in sorted(found) if path == r or path.startswith(r + "/")), None)
                    if via is not None:
                        expected[name] = via
                self.assertEqual(focused_tests.matching_readers(indexed, path), expected,
                                 (reads, path))

    def test_shared_reads_select_every_reader_but_only_exact_path_boundaries(self) -> None:
        reads = {"a": {"docs/one", "docs/one/x"}, "b": {"docs/one/x"}, "c": {"docs/one"}}
        indexed = focused_tests.index_readers(reads)
        self.assertEqual(focused_tests.matching_readers(indexed, "docs/one/x"),
                         {"a": "docs/one", "b": "docs/one/x", "c": "docs/one"})
        self.assertEqual(focused_tests.matching_readers(indexed, "docs/oneish/x"), {})


class ReadsSelectTests(unittest.TestCase):
    def test_legacy_focused_tests_api_still_works(self) -> None:
        """The overlay can run against a cmux tree before the matching planner API lands."""
        import python_tests_reading_changes as step

        root = tree({
            "docs/data.md": "x\n",
            "tests/test-execution.d/a.toml": (
                '[[test]]\npath = "tests/test_data.py"\nlane = "linux-guard"\n'
            ),
            "tests/test_data.py": 'P = ROOT / "docs" / "data.md"\n',
        })
        inventory = ["docs/data.md", "tests/test-execution.d/a.toml", "tests/test_data.py"]
        old_python_modules = focused_tests.python_modules
        old_test_reads = focused_tests.test_reads

        def legacy_python_modules(checkout: Path) -> dict[str, list[str]]:
            return old_python_modules(checkout)

        def legacy_test_reads(checkout: Path, corpus: dict[str, str], modules: dict[str, list[str]]) -> dict[str, set[str]]:
            return old_test_reads(checkout, corpus, modules)

        def legacy_plan(checkout: Path, files: list[str], names_data: bool = True) -> dict:
            return {"python": [{"path": "tests/test_data.py", "lane": "linux-guard"}]}

        with mock.patch.object(focused_tests, "tracked_inventory", return_value=inventory), \
             mock.patch.object(focused_tests, "python_modules", new=legacy_python_modules), \
             mock.patch.object(focused_tests, "test_reads", new=legacy_test_reads), \
             mock.patch.object(focused_tests, "plan", new=legacy_plan):
            self.assertEqual(step.derived_inputs(root), ["docs/data.md"])
            self.assertEqual(step.select(["docs/data.md"], root), [{"path": "tests/test_data.py", "lane": "linux-guard"}])

    def test_python_only_plan_preserves_rows_without_unrelated_language_graphs(self) -> None:
        import python_tests_reading_changes as step

        root = tree({
            "docs/data.md": "x",
            "webviews/src/view.ts": "export const value = 1;",
            "webviews/test/view.test.ts": 'import "../src/view";\n',
            "scripts/ci/helper.py": "pass\n",
            "tests/test_direct.py": 'P = ROOT / "docs" / "data.md"\n',
            "tests/test_import.py": "import helper\n",
            "tests/test_named.py": 'P = "scripts/ci/helper.py"\n',
            "tests/test_registry.py": 'P = "tests/test-execution.d"\n',
            "tests/test_extra.py": "pass\n",
            "scripts/ci/focused-tests-extra.json": (
                '{"rules":[{"prefix":"Resources/demo/","python":["tests/test_extra.py"]}]}'
            ),
            "tests/test-execution.d/a.toml": (
                '[[test]]\npath = "tests/test_direct.py"\nlane = "linux-guard"\nserial = true\n'
                '[[test]]\npath = "tests/test_import.py"\nlane = "macos"\n'
            ),
        })
        changed = ["docs/data.md", "webviews/src/view.ts", "scripts/ci/helper.py",
                   "tests/test_direct.py", "tests/test-execution.d/a.toml", "Resources/demo/input"]
        full = focused_tests.plan(root, changed, names_data=False)["python"]
        self.assertTrue({"tests/test_direct.py", "tests/test_import.py", "tests/test_named.py",
                         "tests/test_registry.py", "tests/test_extra.py"}.issubset(
                             {row["path"] for row in full}))
        with contextlib.ExitStack() as stack:
            for name in ("WebTests", "SwiftTests", "cmux_next_tests", "native_manifest",
                         "swift_package_root", "swift_package", "dependents", "cargo_outside_reads"):
                stack.enter_context(mock.patch.object(focused_tests, name,
                                                      side_effect=AssertionError(name + " was called")))
            self.assertEqual(focused_tests.plan(root, changed, names_data=False, python_only=True),
                             {"python": full})
            self.assertEqual(step.select(changed, root),
                             [row for row in full if row["lane"] == step.LANE])

    def test_changed_files_preserve_exact_git_paths(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            def git(*args):
                return subprocess.run(["git", "-C", directory, "-c", "user.name=t",
                                       "-c", "user.email=t@t", "-c", "commit.gpgsign=false", *args],
                                      check=True, capture_output=True).stdout

            git("init", "-q")
            (root / "old.md").write_text("old\n")
            git("add", "-A")
            git("commit", "-qm", "base")
            base = git("rev-parse", "HEAD").decode().strip()
            names = ["plain.md", "with space.md", "普通.md", "tab\tname.md",
                     "new\nline.md", 'quote".md', "CR\rfile.md"]
            for name in names:
                (root / name).write_text("new\n", encoding="utf-8")
            (root / "old.md").rename(root / "renamed.md")
            git("add", "-A")
            git("commit", "-qm", "head")
            expected = sorted(names + ["old.md", "renamed.md"])
            for quote in ("true", "false"):
                git("config", "core.quotePath", quote)
                with self.subTest(quote=quote):
                    self.assertEqual(focused_tests.changed_files(root, base, "HEAD"), expected)
            with self.assertRaises(subprocess.CalledProcessError):
                focused_tests.changed_files(root, "invalid-ref", "HEAD")

    def test_derived_inputs_analyzes_only_linux_guard_tests_but_keeps_all_helpers(self) -> None:
        import python_tests_reading_changes as step

        root = tree({
            "docs/direct.md": "x",
            "docs/helper.md": "x",
            "docs/other.md": "x",
            "docs/unregistered.md": "x",
            "tests/test-execution.d/a.toml": (
                '[[test]]\npath = "tests/test_linux.py"\nlane = "linux-guard"\n'
                '[[test]]\npath = "tests/test_helper.py"\nlane = "macos"\n'
                '[[test]]\npath = "tests/test_other.py"\nlane = "macos"\n'
            ),
            "tests/test_linux.py": 'import test_helper\nP = ROOT / "docs" / "direct.md"\n',
            "tests/test_helper.py": 'P = ROOT / "docs" / "helper.md"\n',
            "tests/test_other.py": 'P = ROOT / "docs" / "other.md"\n',
            "tests/test_unregistered.py": 'P = ROOT / "docs" / "unregistered.md"\n',
        })
        with mock.patch.object(focused_tests, "test_reads", wraps=focused_tests.test_reads) as reads:
            self.assertEqual(step.derived_inputs(root), ["docs/direct.md", "docs/helper.md"])
        self.assertEqual(set(reads.call_args.args[1]), {"tests/test_linux.py"})
        self.assertIn("test_helper", reads.call_args.args[2])

    def test_no_linux_guard_tests_needs_no_read_analysis(self) -> None:
        import python_tests_reading_changes as step

        with mock.patch.object(focused_tests, "lanes", return_value={}), \
             mock.patch.object(focused_tests, "python_tests", return_value={"tests/test_a.py": "pass"}), \
             mock.patch.object(focused_tests, "test_reads", side_effect=AssertionError("unexpected analysis")):
            self.assertEqual(step.derived_inputs(), [])

    def test_derived_inputs_shares_one_git_inventory(self) -> None:
        import python_tests_reading_changes as step

        root = tree({
            "docs/a/x.md": "x",
            "docs/helper.md": "x",
            "scripts/ci/helper.py": "pass\n",
            "tests/helper.py": 'P = ROOT / "docs" / "helper.md"\n',
            "tests/test_g.py": 'import helper\nD = sorted((ROOT / "docs" / "a").glob("*"))\n',
            "tests/test-execution.d/a.toml": '[[test]]\npath = "tests/test_g.py"\nlane = "linux-guard"\n',
        })
        with mock.patch.object(focused_tests.subprocess, "run", wraps=subprocess.run) as git:
            self.assertEqual(step.derived_inputs(root), ["docs/a/**", "docs/helper.md"])
        listings = [c.args[0] for c in git.call_args_list if "ls-files" in c.args[0]]
        self.assertEqual(listings, [["git", "-C", str(root), "ls-files", "-z"]])

        inventory = focused_tests.tracked_inventory(root)
        self.assertEqual(focused_tests.python_modules(root, inventory=inventory), focused_tests.python_modules(root))
        corpus = focused_tests.python_tests(root)
        modules = focused_tests.python_modules(root)
        self.assertEqual(focused_tests.test_reads(root, corpus, modules, inventory=inventory),
                         focused_tests.test_reads(root, corpus, modules))

    def test_empty_inventory_is_not_a_disk_fallback(self) -> None:
        root = tree({})
        (root / "docs").mkdir()
        (root / "docs/untracked.md").write_text("x")
        corpus = {"tests/test_g.py": 'P = ROOT / "docs" / "untracked.md"\n'}
        with mock.patch.object(focused_tests, "tracked_inventory", side_effect=AssertionError("extra listing")):
            self.assertEqual(focused_tests.python_modules(root, inventory=[]), {})
            self.assertEqual(focused_tests.test_reads(root, corpus, {}, inventory=[]),
                             {"tests/test_g.py": set()})

    def test_a_sparse_checkout_derives_the_same_folders(self) -> None:
        """A folder a test enumerates is `dir/**` by git's listing, not the disk: a route job's sparse checkout lacks
        the folder on disk and must build the same list (ci_steps.BUILT_INPUTS_SPARSE)."""
        import python_tests_reading_changes as step
        root = tree({"docs/a/x.md": "x",
                     "tests/test-execution.d/a.toml": '[[test]]\npath = "tests/test_g.py"\nlane = "linux-guard"\n',
                     "tests/test_g.py": 'D = sorted((ROOT / "docs" / "a").glob("*"))\n'})
        full = step.derived_inputs(root)
        self.assertEqual(full, ["docs/a/**"])
        (root / "docs/a/x.md").unlink()
        (root / "docs/a").rmdir()
        self.assertEqual(step.derived_inputs(root), full)

    def test_only_tracked_paths_count_so_the_derived_list_is_the_same_on_every_machine(self) -> None:
        """A `.build/` folder or `.git/HEAD` (a CI checkout's `.git` is a folder, a worktree's a file) is on one
        machine's disk only; counting it made ci/test-reads.txt drift between CI and a lane (2026-12-01)."""
        root = tree({"docs/privacy.md": "x", "tests/test_gate.py":
                     'DOC = ROOT / "docs" / "privacy.md"\nHEAD = ROOT / ".git" / "HEAD"\n'
                     'OUT = sorted((ROOT / "Pkg" / ".build").glob("*"))\n'})
        (root / "Pkg" / ".build").mkdir(parents=True)
        (root / "Pkg" / ".build" / "x.o").write_text("x")
        corpus = {"tests/test_gate.py": (root / "tests/test_gate.py").read_text()}
        reads = focused_tests.test_reads(root, corpus, {})["tests/test_gate.py"]
        self.assertEqual(reads, {"docs/privacy.md"})

    def test_tracked_folder_counts_match_original_ancestor_scans(self) -> None:
        from itertools import combinations

        paths = ("a", "a/b", "a/b/c", "a//b/c", "./a/b", "a/../b", "/a/b",
                 "a/b c", "a/b\tc", "a\\b/c", "x/y/z", "x/y/w",
                 "../a/b", "a/.hidden", "a/b/")
        for count in range(4):
            for group in combinations(paths, count):
                files = set(group)
                expected = {}
                for f in files:
                    for parent in Path(f).parents:
                        if str(parent) != ".":
                            expected[str(parent)] = expected.get(str(parent), 0) + 1
                self.assertEqual(focused_tests.tracked_folder_counts(files), expected, files)

    def test_tracked_folder_counts_accumulate_shared_parent_and_ancestors(self) -> None:
        files = {"root.txt", "docs/a/x.md", "docs/a/y.md", "docs/b/z.md", "docs/readme.md"}
        self.assertEqual(focused_tests.tracked_folder_counts(files),
                         {"docs/a": 2, "docs/b": 1, "docs": 4})
        self.assertEqual(focused_tests.tracked_folder_counts(set()), {})

    def test_non_python_changes_need_only_module_inventory(self) -> None:
        root = tree({
            "docs/privacy.md": "x",
            "tests/helper.py": 'DOC = ROOT / "docs" / "privacy.md"\n',
            "tests/test_gate.py": "from helper import DOC\n",
            "scripts/ci/unrelated.py": "import helper\n",
        })
        with mock.patch.object(focused_tests, "PythonImports", side_effect=AssertionError("unused import graph")):
            got = selected(root, "docs/privacy.md")
        self.assertIn("tests/test_gate.py", got)

    def test_python_change_still_builds_the_reverse_import_graph(self) -> None:
        root = tree({
            "scripts/ci/fixture_leaf.py": "VALUE = 1\n",
            "scripts/ci/fixture_middle.py": "import fixture_leaf\n",
            "tests/test_gate.py": "import fixture_middle\n",
        })
        with mock.patch.object(focused_tests, "PythonImports", wraps=focused_tests.PythonImports) as imports:
            got = selected(root, "scripts/ci/fixture_leaf.py")
        imports.assert_called_once_with(root)
        self.assertIn("tests/test_gate.py", got)

    def test_a_path_chain_and_a_markdown_file_select_the_reader(self) -> None:
        root = tree({"docs/privacy.md": "x", "tests/test_gate.py": 'DOC = ROOT / "docs" / "privacy.md"\n'})
        self.assertIn("tests/test_gate.py", selected(root, "docs/privacy.md"))

    def test_an_enumerated_folder_through_a_helper_selects_the_importer(self) -> None:
        root = tree({
            ".github/workflows/ci-web.yml": "x",
            "tests/helper.py": 'def load(root):\n    return sorted((root / ".github" / "workflows").glob("*.yml"))\n',
            "tests/test_table.py": "from helper import load\n",
        })
        self.assertIn("tests/test_table.py", selected(root, ".github/workflows/ci-web.yml"))

    def test_nested_helper_reads_reach_every_importing_test_and_the_step_inputs(self) -> None:
        import python_tests_reading_changes as step

        root = tree({
            "docs/deep.md": "x",
            "docs/outer.md": "x",
            "docs/unrelated.md": "x",
            "tests/test_outer.py": 'import helper_outer\n',
            "tests/test_inner.py": 'import helper_inner\n',
            "tests/helper_outer.py": 'import helper_inner\nP = ROOT / "docs" / "outer.md"\n',
            "tests/helper_inner.py": 'import helper_leaf\n',
            "tests/helper_leaf.py": 'P = ROOT / "docs" / "deep.md"\n',
            "tests/helper_unrelated.py": 'P = ROOT / "docs" / "unrelated.md"\n',
            "tests/test-execution.d/a.toml": (
                '[[test]]\npath = "tests/test_outer.py"\nlane = "linux-guard"\n'
                '[[test]]\npath = "tests/test_inner.py"\nlane = "linux-guard"\n'
            ),
        })
        self.assertEqual(set(selected(root, "docs/deep.md")),
                         {"tests/test_outer.py", "tests/test_inner.py"})
        self.assertEqual(set(selected(root, "docs/outer.md")), {"tests/test_outer.py"})
        self.assertEqual(step.derived_inputs(root), ["docs/deep.md", "docs/outer.md"])
        self.assertEqual(set(selected(root, "docs/unrelated.md")), set())

    def test_cyclic_helpers_share_reads_regardless_of_entry_order(self) -> None:
        root = tree({
            "docs/a.md": "x",
            "docs/b.md": "x",
            "tests/test_a.py": "import helper_a\n",
            "tests/test_b.py": "import helper_b\n",
            "tests/helper_a.py": 'import helper_b\nP = ROOT / "docs" / "a.md"\n',
            "tests/helper_b.py": 'import helper_a\nP = ROOT / "docs" / "b.md"\n',
        })
        corpus = focused_tests.python_tests(root)
        modules = focused_tests.python_modules(root)
        expected = {path: {"docs/a.md", "docs/b.md"} for path in corpus}
        self.assertEqual(focused_tests.test_reads(root, corpus, modules), expected)
        self.assertEqual(focused_tests.test_reads(root, dict(reversed(list(corpus.items()))), modules),
                         expected)

    def test_nested_helpers_do_not_read_scripts_in_full_or_sparse_checkout(self) -> None:
        import python_tests_reading_changes as step

        root = tree({
            "docs/deep.md": "x",
            "docs/script.md": "x",
            "tests/test_g.py": "import outer\n",
            "tests/outer.py": "import inner\nimport script_bridge\n",
            "tests/inner.py": 'P = ROOT / "docs" / "deep.md"\n',
            "scripts/ci/script_bridge.py": 'P = ROOT / "docs" / "script.md"\n',
            "tests/test-execution.d/a.toml": '[[test]]\npath = "tests/test_g.py"\nlane = "linux-guard"\n',
        })
        full = step.derived_inputs(root)
        self.assertEqual(full, ["docs/deep.md"])
        (root / "scripts/ci/script_bridge.py").unlink()
        self.assertEqual(step.derived_inputs(root), full)

    def test_a_folder_only_named_selects_nothing_for_its_other_files(self) -> None:
        root = tree({".github/workflows/a.yml": "x", ".github/workflows/b.yml": "x",
                     "tests/test_one.py": 'P = ROOT / ".github" / "workflows" / "a.yml"\n'})
        self.assertNotIn("tests/test_one.py", selected(root, ".github/workflows/b.yml"))

    def test_a_folder_named_only_in_an_assertion_is_expected_output_not_a_read(self) -> None:
        """The pre-push gate test asserts its refusal names "plans/cmux-next/sidebar-owner/" and lists an unrelated
        folder elsewhere; that selected its 193 git fixture cases for every sidebar look entry, past the step's 900 s
        (#74905, #76285). A folder it lists, or a file it names in an assertion, still selects it."""
        root = tree({"plans/owner/2026-entry.md": "x", "docs/listed/a.md": "x", "docs/named.md": "x",
                     "tests/test_gate.py": 'TOOLS = sorted(Path("tools").iterdir())\n'
                     'def test(self):\n    self.assertIn("plans/owner/", out)\n'
                     '    self.assertIn("docs/named.md", out)\n'
                     'LISTED = sorted((ROOT / "docs" / "listed").glob("*.md"))\n'})
        self.assertNotIn("tests/test_gate.py", selected(root, "plans/owner/2026-entry.md"))
        self.assertIn("tests/test_gate.py", selected(root, "docs/listed/a.md"))
        self.assertIn("tests/test_gate.py", selected(root, "docs/named.md"))
        self.assertNotIn("tests/test_cmux_next_prepush_gate.py",
                         selected(ROOT, "plans/cmux-next/sidebar-owner/2026-12-04-selection-clear-of-covers.md"))

    def test_the_two_base_reds(self) -> None:
        got = selected(ROOT, ".github/workflows/ci-web.yml", "docs/privacy.md")
        self.assertIn("tests/test_ci_step_table.py", got)
        self.assertIn("tests/test_egress_gate.py", got)

    def test_the_step_inputs_are_exactly_the_derived_reads(self) -> None:
        """The table builds the step's `inputs_from` from the tree as it loads (ci_steps.BUILT_INPUTS): its inputs
        are its own plus exactly what the tests read, with no committed copy to drift. The step is one entry or
        python-tests-reading-changes-1..N, one --shard K/N part each (a workflow edit selects about 200 tests, past
        one step's 900 s); every part routes on the same reads."""
        import ci_steps
        import python_tests_reading_changes as step
        name = "python-tests-reading-changes"
        steps = ci_steps.load().steps
        parts = sorted((n for n in steps if n == name or n.startswith(f"{name}-")), key=str)
        self.assertTrue(parts, f"ci/steps.toml has no {name} step")
        derived = tuple(step.derived_inputs())
        for part in parts:
            with self.subTest(step=part):
                table_step = steps[part]
                self.assertEqual(table_step.inputs_from, step.INPUTS)
                self.assertEqual(table_step.inputs, tuple(ci_steps.own_inputs(part)) + derived)
                self.assertIn("docs/privacy.md", table_step.inputs)
                self.assertIn(".github/workflows/ci-web.yml", table_step.inputs)
        if parts != [name]:
            count = len(parts)
            self.assertEqual(parts, sorted((f"{name}-{k}" for k in range(1, count + 1)), key=str))
            for k in range(1, count + 1):
                self.assertIn(f"--shard {k}/{count}", steps[f"{name}-{k}"].run, f"{name}-{k} runs part {k} of {count}")

    def test_the_map_is_built_where_it_is_used_never_committed(self) -> None:
        """Leo, 2026-10-21: "don't commit generatable files". The committed copy drifted on every base merge and
        refused the pull request until someone ran --write by hand (cmux#75659 three times in six hours)."""
        tracked = subprocess.run(["git", "-C", str(ROOT), "ls-files", "--", STEP_INPUTS],
                                 capture_output=True, text=True, check=True).stdout
        readers = _workflows_checking_out(STEP_INPUTS)
        if tracked and readers:
            # The pin that brings ci_steps.BUILT_INPUTS cannot land with the map gone, and the map cannot go before
            # ci_steps builds it: until cmux's follow-up drops it (and its sparse-checkout lines) in one change, the
            # base may still commit it, but only while a workflow still checks it out. Once none does, this binds.
            return
        self.assertEqual(readers, [], f"{STEP_INPUTS} is built by ci_steps.load; no workflow checks it out (BUILT_INPUTS_SPARSE)")
        self.assertEqual(tracked, "", f"{STEP_INPUTS} is built by ci_steps.load; take it out of git")
        ignored = subprocess.run(["git", "-C", str(ROOT), "check-ignore", "-q", "--no-index", STEP_INPUTS])
        self.assertEqual(ignored.returncode, 0, f"{STEP_INPUTS} (--write's output) belongs in .gitignore")

    def test_a_step_with_no_inputs_of_its_own_still_routes_by_the_file(self) -> None:
        import ci_steps
        table = ci_steps.load()
        got = ci_steps.route(table, ["docs/privacy.md", ".github/workflows/ci-web.yml"], pr_scope=True)
        step = "python-tests-reading-changes"
        routed = {name for name in got["linux"] if name == step or name.startswith(f"{step}-")}
        self.assertIn(routed, ({step}, {f"{step}-{index}" for index in range(1, 5)}))


class ScanGuardsRouteOnTheTreeTheyListTests(unittest.TestCase):
    """A whole-tree scan guard (it imports guard_delta, so a pull request's run reads only the changed files) lists
    its tree through `git ls-files -- *DIRS` with DIRS = ("scripts", ".github"). The derived reads left that tree out
    (a one-segment folder, a code folder, past the folder-size cap), so cmux#80932 dropped a line an allowance of
    tests/test_ci_noclobber_sweep.py named, no step ran the sweep, and cmux-next-guards went red on the push."""

    SCAN = ('import subprocess\nimport guard_delta\nDIRS = ("scripts", ".github")\n'
            'def hits(root):\n'
            '    return subprocess.run(["git", "-C", str(root), "ls-files", "--", *DIRS], capture_output=True)\n')

    def test_a_scan_guard_routes_on_every_file_of_the_tree_it_lists(self) -> None:
        root = tree({"scripts/cmux-next/bench.py": "x", ".github/workflows/a.yml": "x",
                     "tests/guard_delta.py": "x\n", "tests/test_scan.py": self.SCAN})
        self.assertIn("tests/test_scan.py", selected(root, "scripts/cmux-next/bench.py"))
        self.assertIn("tests/test_scan.py", selected(root, ".github/workflows/a.yml"))

    def test_a_test_that_lists_a_code_tree_without_a_delta_scope_keeps_the_cap(self) -> None:
        root = tree({"scripts/cmux-next/bench.py": "x", "tests/test_scan.py": self.SCAN.replace("import guard_delta\n", "")})
        self.assertNotIn("tests/test_scan.py", selected(root, "scripts/cmux-next/bench.py"))

    def test_80932_selects_the_noclobber_sweep(self) -> None:
        got = selected(ROOT, "scripts/cmux-next/bench_launch.py")
        self.assertIn("tests/test_ci_noclobber_sweep.py", got)


class LandingHeadRunsWhatReadsItsFilesTests(unittest.TestCase):
    """A landing head of the affected tier runs only nightly and land_gate steps (pr_router.py nightly_gate_steps).
    whats-new-highlights was neither, and its `release-notes/next/highlights/**` input is left to the post-merge batch
    under --pr-scope, so #80809, #80663, #80812 and #80642 each added a highlight with no docs link and no step ran
    scripts/whats-new/test_digest.py before the merge."""

    def test_a_highlight_change_runs_the_validator_on_a_landing_head(self) -> None:
        import ci_steps
        table = ci_steps.load(ROOT / "ci/steps.toml")
        for pr, path in (("80809", "release-notes/next/highlights/all-chats-live-pagination.md"),
                         ("80663", "release-notes/next/highlights/queue-restore-preserves-prompt.md")):
            with self.subTest(pr=pr):
                self.assertIn("whats-new-highlights", ci_steps.nightly_gate_steps(table, [path]))
                self.assertIn("whats-new-highlights", ci_steps.route(table, [path], pr_scope=True).get("linux", []))


class ShardTests(unittest.TestCase):
    def setUp(self) -> None:
        import python_tests_reading_changes as step
        self.step = step
        self.paths = ["tests/test_a.py", "tests/test_b.py", "tests/test_c.py"]
        patches = (
            mock.patch.dict(os.environ, {}, clear=True),
            mock.patch.object(step, "changed", return_value=["ci/config.toml"]),
            mock.patch.object(step, "select", return_value=[
                {"path": path, "why": "reads ci/config.toml"} for path in self.paths
            ]),
            mock.patch.object(step, "recorded_seconds", return_value=dict(zip(self.paths, [90.0, 45.0, 30.0]))),
        )
        for patch in patches:
            patch.start()
            self.addCleanup(patch.stop)

    def listed(self, *args: str) -> list[str]:
        with contextlib.redirect_stdout(io.StringIO()) as out:
            self.assertEqual(self.step.main(["--list", *args]), 0)
        return [line.split()[0] for line in out.getvalue().splitlines() if " <- " in line]

    def test_worker_fanout_is_bounded_for_each_shard(self) -> None:
        self.assertEqual(self.step.worker_jobs(64), 8)

    def test_each_of_the_four_shards_takes_its_share_of_the_jobs_cpus(self) -> None:
        # The four shards run at once in one linux job: 8 workers each on an 8-vCPU pool slot killed 61 test files at
        # the budget (cmux#81673, job 150752143446).
        for cpus, shards, expected in ((8, 4, 2), (4, 4, 1), (2, 4, 1), (32, 4, 8), (64, 4, 8), (8, 1, 8), (None, 4, 1)):
            with self.subTest(cpus=cpus, shards=shards):
                self.assertEqual(self.step.worker_jobs(cpus, shards), expected)
        with (mock.patch.object(self.step, "usable_cpus", return_value=8),
              contextlib.redirect_stdout(io.StringIO()),
              mock.patch.object(self.step.subprocess, "run", return_value=subprocess.CompletedProcess([], 0)) as run):
            self.assertEqual(self.step.main(["--shard", "1/4"]), 0)
        cmd = run.call_args.args[0]
        self.assertEqual(cmd[cmd.index("--jobs") + 1], "2")

    def test_usable_cpus_reads_the_slots_cgroup_quota_not_the_host(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory) / "cg"
            (root / "cmux-ci.slice" / "run.scope").mkdir(parents=True)
            (root / "cpu.max").write_text("max 100000\n")
            (root / "cmux-ci.slice" / "cpu.max").write_text("600000 100000\n")
            (root / "cmux-ci.slice" / "run.scope" / "cpu.max").write_text("max 100000\n")
            proc = Path(directory) / "cgroup"
            proc.write_text("0::/cmux-ci.slice/run.scope\n")
            with mock.patch.dict(os.environ, {"CMUX_CI_CPU_BUDGET": ""}):
                with mock.patch.object(self.step.os, "sched_getaffinity", create=True, return_value=set(range(8))):
                    self.assertEqual(self.step.usable_cpus(proc, root), 6)
                    self.assertEqual(self.step.usable_cpus(Path(directory) / "missing", root), 8)
            with mock.patch.object(self.step.os, "sched_getaffinity", create=True, return_value=set(range(32))):
                with mock.patch.dict(os.environ, {"CMUX_CI_CPU_BUDGET": "8"}):
                    self.assertEqual(self.step.usable_cpus(Path(directory) / "missing", root), 8)
                    self.assertEqual(self.step.usable_cpus(proc, root), 6)
                with mock.patch.dict(os.environ, {"CMUX_CI_CPU_BUDGET": "4"}):
                    self.assertEqual(self.step.usable_cpus(proc, root), 4)

    def test_listed_shards_partition_the_selection_by_recorded_duration(self) -> None:
        self.assertEqual(self.listed(), self.paths)
        self.assertEqual(self.listed("--shard", "1/2"), [self.paths[0]])
        with mock.patch.dict(os.environ, {self.step.SHARD_ENV: "2/2"}):
            self.assertEqual(self.listed(), self.paths[1:])

    def test_base_comparison_replays_the_failed_test_even_if_it_would_move_to_a_different_shard(self) -> None:
        failed = self.paths[1]
        with tempfile.TemporaryDirectory() as directory:
            head_out = Path(directory) / "head.log"
            head_out.write_text(
                f"==> {failed} FAILED (exit 1) in 1.0s\n"
                "FAIL: test_second (suite.Case)\n"
                "==> 1 tests in 1.0s (1 failed)\n"
                f"FAILED: {failed} (exit 1)\n",
                encoding="utf-8",
            )
            with (mock.patch.dict(os.environ, {self.step.SHARD_ENV: "2/2", self.step.HEAD_OUT_ENV: str(head_out)}),
                  contextlib.redirect_stdout(io.StringIO()),
                  mock.patch.object(self.step.subprocess, "run", return_value=subprocess.CompletedProcess([], 1)) as run):
                self.assertEqual(self.step.main([]), 1)
        # --budget (python_tests_reading_changes.BUDGET_SECONDS) bounds both runs inside the step's 900 s.
        self.assertEqual(run.call_args.args[0][6:], ["--budget", str(self.step.BUDGET_SECONDS), "--path", failed])
        self.assertNotIn(self.step.SHARD_ENV, run.call_args.kwargs["env"])
        self.assertNotIn(self.step.HEAD_OUT_ENV, run.call_args.kwargs["env"])

    def test_head_recheck_runs_its_named_paths_serially_without_rebalancing(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            paths = Path(directory) / "recheck.txt"
            paths.write_text("\n".join(self.paths[:2]), encoding="utf-8")
            with (mock.patch.dict(os.environ, {self.step.SHARD_ENV: "2/2", self.step.RECHECK_ENV: str(paths)}),
                  contextlib.redirect_stdout(io.StringIO()),
                  mock.patch.object(self.step.subprocess, "run", return_value=subprocess.CompletedProcess([], 0)) as run):
                self.assertEqual(self.step.main([]), 0)
        self.assertEqual(run.call_args.args[0][4:], [
            "--jobs", "1", "--budget", str(self.step.BUDGET_SECONDS),
            "--path", self.paths[0], "--path", self.paths[1],
        ])


class BasePushSelectionTests(unittest.TestCase):
    """A base push whose since-green paths select more tests than fit the step runs its own merge's readers, so the
    base has a verdict on them (run 47606704451 selected about 800, ran past 900 s and reported 4)."""

    def setUp(self) -> None:
        import python_tests_reading_changes as step
        self.step = step
        self.many = [{"path": f"tests/test_{i}.py"} for i in range(step.CAP + 1)]

    def test_a_push_past_the_cap_takes_its_own_merge(self) -> None:
        own = [".github/workflows/ci.yml"]
        self.assertEqual(self.step.base_push_files("push", ["a"] * 900, self.many, own), own)

    def test_a_pull_request_keeps_its_paths(self) -> None:
        self.assertIsNone(self.step.base_push_files("pull_request", ["a"], self.many, ["b"]))

    def test_a_push_within_the_cap_keeps_its_paths(self) -> None:
        self.assertIsNone(self.step.base_push_files("push", ["a"], self.many[:self.step.CAP], ["b"]))

    def test_a_push_with_no_merge_diff_keeps_its_paths(self) -> None:
        self.assertIsNone(self.step.base_push_files("push", ["a"], self.many, []))

    def test_a_base_tree_with_no_head_parent_reads_the_changes_merge_not_a_crash_81951(self) -> None:
        # cmux#81951 (2026-12-14, cmuxterm-hq run 49228227946): new_red_only.sh's base tree is a worktree of the base,
        # whose own parent a shallow fetch left out; `git diff HEAD^1...HEAD` exited 128, the replay was a traceback,
        # and a base red read as the change's. Here the base is a root commit (no HEAD^1) and the head is its child.
        with tempfile.TemporaryDirectory(prefix="ptrc-81951.") as temp:
            root = Path(temp)
            run = lambda *args: subprocess.run(["git", "-C", str(root), "-c", "user.name=t", "-c", "user.email=t@x",
                                                *args], check=True, capture_output=True, text=True).stdout.strip()
            run("init", "-q")
            (root / "base.txt").write_text("base\n")
            run("add", "-A")
            run("commit", "-qm", "base")
            (root / ".github").mkdir()
            (root / ".github" / "nightly.yml").write_text("on: push\n")
            run("add", "-A")
            run("commit", "-qm", "head")
            head = run("rev-parse", "HEAD")
            run("checkout", "-q", "--detach", "HEAD^1")
            with mock.patch.dict(os.environ, {"CMUX_GUARDS_HEAD_SHA": head}):
                self.assertEqual(self.step.own_merge_files(root), [".github/nightly.yml"])
            env = {k: v for k, v in os.environ.items() if k != "CMUX_GUARDS_HEAD_SHA"}
            with mock.patch.dict(os.environ, env, clear=True), contextlib.redirect_stderr(io.StringIO()) as err:
                self.assertIsNone(self.step.own_merge_files(root))
            self.assertIn("own merge paths unreadable", err.getvalue())
            self.assertIsNone(self.step.base_push_files("push", ["a"], self.many, None))

    def test_a_workflow_merge_selects_the_workflow_readers_within_the_cap(self) -> None:
        # The merge that touches one workflow runs its readers on the base, and they fit the step.
        got = selected(ROOT, ".github/workflows/cloud-selftest.yml")
        self.assertIn("tests/test_ci_api_call_log_bootstrap.py", got)
        lane = {t["path"] for t in self.step.select([".github/workflows/cloud-selftest.yml"])}
        self.assertLessEqual(len(lane), self.step.CAP)


class DataPathsSelectTheirReadersTests(unittest.TestCase):
    """A data file (a lockfile, a manifest) selects the tests that read it from the tree, not every test that spells it.

    #76039 (2026-12-06) changed cmux-tui/Cargo.lock and Cargo.toml and nothing a Python test reads of them: 30 tests
    were selected because they spell the paths as data (a path list handed to the router, a fixture file's name, a
    comment), the step ran past its 900 s on the head and the base run four times, and land gates stayed red."""

    FILES = {
        "cmux-tui/Cargo.lock": "version = 4\n",
        "tests/test-execution.toml": "".join(
            f'[[test]]\npath = "tests/{name}.py"\nlane = "linux-guard"\n\n'
            for name in ("test_lock_const", "test_lock_chain", "test_lock_loop", "test_lock_open", "test_router",
                         "test_runs_script")),
        "scripts/ci/gate.sh": "exit 0\n",
        # Readers: a constant joined onto the root, a chain, a loop over paths it joins, an opener's argument.
        "tests/test_lock_const.py": 'LOCK = "cmux-tui/Cargo.lock"\nTEXT = (ROOT / LOCK).read_text()\n',
        "tests/test_lock_chain.py": 'TEXT = (ROOT / "cmux-tui" / "Cargo.lock").read_text()\n',
        "tests/test_lock_loop.py": 'for p in ("cmux-tui/Cargo.lock", "x/y.toml"):\n    (ROOT / p).read_text()\n',
        "tests/test_lock_open.py": 'TEXT = open("cmux-tui/Cargo.lock").read()\n',
        # Spells the lock only as data: router input, a fixture tree's key, a fixture write, a loop it hands on.
        "tests/test_router.py": (
            '# cmux-tui/Cargo.lock reaches every Rust step\n'
            'def test_route():\n'
            '    assert route(["cmux-tui/Cargo.lock"])\n'
            '    tree({"cmux-tui/Cargo.lock": "", "a/b.rs": ""})\n'
            '    (repo / "cmux-tui/Cargo.lock").write_text("x")\n'
            '    for path in ("cmux-tui/Cargo.lock", "a/b.rs"):\n'
            '        assert route([path])\n'),
        # A script a test runs by path is a run dependency: naming it still selects the test.
        "tests/test_runs_script.py": 'subprocess.run(["bash", "scripts/ci/gate.sh"])\n',
    }

    def setUp(self) -> None:
        import python_tests_reading_changes as step
        self.step = step
        self.root = tree(self.FILES)

    def chosen(self, *changed: str) -> set[str]:
        return {t["path"] for t in self.step.select(list(changed), self.root)}

    def test_a_lockfile_change_selects_its_readers_only(self) -> None:
        self.assertEqual(self.chosen("cmux-tui/Cargo.lock"),
                         {"tests/test_lock_const.py", "tests/test_lock_chain.py", "tests/test_lock_loop.py",
                          "tests/test_lock_open.py"})

    def test_every_read_shape_counts_and_no_data_shape_does(self) -> None:
        reads = {
            'FILES = ("ci/steps.toml", "x/y.yml")\nfor name in FILES:\n    run(ROOT / name)\n': {"ci/steps.toml", "x/y.yml"},
            'callers = ["ci/steps.toml"]\nfor rel in callers:\n    (ROOT / rel).read_text()\n': {"ci/steps.toml"},
            'FILES = ["ci/steps.toml"]\nTEXTS = [(ROOT / f).read_text() for f in FILES]\n': {"ci/steps.toml"},
            'shutil.copyfile(ROOT / "backend/catalog" / name, dst)\n': {"backend/catalog"},
            'ROOT.joinpath("cmux-tui/spec/x.json").read_text()\n': {"cmux-tui/spec/x.json"},
            'open(file="docs/x.md")\n': {"docs/x.md"},
            'load_toml("ci/steps.toml")\n': {"ci/steps.toml"},
            # Data: fixture writes through a loop or a name, path lists and paths handed to non-openers.
            'for rel in ("cmux-tui/Cargo.lock", "a/b.rs"):\n    (repo / rel).write_text("")\n': set(),
            'LOCK = "cmux-tui/Cargo.lock"\n(tmp / LOCK).write_text("")\n': set(),
            'INPUTS = ("cmux-tui/Cargo.toml", "cmux-tui/Cargo.lock")\nassert gates(list(INPUTS))\n': set(),
            'open_pull_request("a/View.swift")\nupload("a/b.txt")\nstatus("a/c.txt")\n': set(),
        }
        for source, want in reads.items():
            with self.subTest(source=source):
                self.assertEqual(focused_tests.declared_reads(source), want)

    def test_a_script_a_test_names_still_selects_it(self) -> None:
        self.assertIn("tests/test_runs_script.py", self.chosen("scripts/ci/gate.sh"))

    def test_the_tree_lockfile_skips_the_router_tests(self) -> None:
        got = {t["path"] for t in self.step.select(["cmux-tui/Cargo.lock"])}
        for spells_it_as_data in ("tests/test_ci_step_table.py", "tests/test_cmux_next_checks_workflow.py",
                                  "tests/test_ci_affected_jobs.py", "tests/test_cmux_next_fast_gates.py"):
            self.assertNotIn(spells_it_as_data, got)
        self.assertIn("tests/test_cargo_lock_local_versions.py", got)


class AssertionSpellingScanTests(unittest.TestCase):
    def test_numeric_assertions_do_not_scan_unrelated_spelling_nodes(self):
        source = 'self.assertEqual(3, 4)\nfoo("unrelated/path")\n'
        with mock.patch.object(focused_tests, "_chain", wraps=focused_tests._chain) as chain:
            self.assertEqual(focused_tests.asserted_only(source), set())
        self.assertEqual(chain.call_count, 2)

    def test_resolved_candidates_stop_before_unrelated_nodes(self):
        source = 'self.assertIn("docs/x", out)\nfoo("docs/x/")\nfoo("unrelated/path")\n'
        with mock.patch.object(focused_tests, "_chain", wraps=focused_tests._chain) as chain:
            self.assertEqual(focused_tests.asserted_only(source), set())
        self.assertFalse(any(getattr(call.args[0], "value", None) == "unrelated/path"
                             for call in chain.call_args_list))

    def test_candidates_match_the_original_set_difference(self):
        import ast
        from itertools import product

        snippets = ('self.assertIn("docs/x", out)', 'foo("./docs/x/")',
                    'self.assertIn("docs/y", out)', 'ROOT / "docs" / "x"',
                    'self.assertEqual(3, 4)', 'self.assertIn("/", out)',
                    'self.assertIn(member="docs/x", container=out)',
                    'self.assertIn("with space", out)', 'foo("/")')
        for parts in product(snippets, repeat=3):
            source = "\n".join(parts)
            tree = ast.parse(source)
            nodes = list(ast.walk(tree))
            expected = [arg for node in nodes if focused_tests._is_assertion(node)
                        for arg in focused_tests._call_arguments(node)
                        if isinstance(arg, ast.Constant)]
            held = {id(arg) for arg in expected}
            want = focused_tests._spelled(tree, expected) - focused_tests._spelled(
                tree, (node for node in nodes if id(node) not in held))
            self.assertEqual(focused_tests.asserted_only(source), want, source)


class ReplayOutputTests(unittest.TestCase):
    def test_first_failure_keeps_its_header_after_long_selection_output(self) -> None:
        import python_tests_reading_changes as step
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            scripts = root / "scripts" / "ci"
            scripts.mkdir(parents=True)
            launcher = scripts / Path(step.__file__).name
            launcher.write_bytes(Path(step.__file__).read_bytes())
            (scripts / "focused_tests.py").write_text(
                "def plan(root, files, *, names_data, python_only=False):\n"
                "    return {'python': [{'path': 'tests/test_gate.py', 'lane': 'linux-guard',"
                " 'why': 'x' * 9000}]}\n"
            )
            (scripts / "run_python_test_lane.py").write_text(
                "def unexpected_shard(*args):\n"
                "    raise AssertionError('this fixture selects the full test list')\n"
                "recorded_seconds = shard = shard_argument = unexpected_shard\n"
                "if __name__ == '__main__':\n"
                "    print('==> tests/test_gate.py FAILED (exit 1) in 0.1s')\n"
                "    print('FAIL: test_gate')\n"
                "    print('==> 1 tests in 0.1s (jobs=1, serial=0); 1 failed')\n"
                "    print('FAILED: tests/test_gate.py (exit 1)')\n"
                "    raise SystemExit(1)\n"
            )
            paths = root / "changed.txt"
            paths.write_text("workflow.yml\n")
            child_env = {
                name: value for name, value in without_gate_env(os.environ).items() if name != step.SHARD_ENV
            }
            result = subprocess.run(
                [sys.executable, "-E", str(launcher), "--paths-file", str(paths)],
                capture_output=True, env=child_env, stdin=subprocess.DEVNULL
            )
            self.assertEqual(result.returncode, 1, result.stderr.decode())
            self.assertEqual(result.stderr, b"")
            head_out = root / "head-output.txt"
            head_out.write_bytes(result.stdout)
            self.assertEqual(step.head_failed_paths(head_out), {"tests/test_gate.py"})

    def test_head_failed_paths_narrows_summary_failed_without_unittest_id(self) -> None:
        """Non-unittest AssertionError/SystemExit failures and exit-124 timeouts narrow via summary FAILED lines."""
        import python_tests_reading_changes as step

        with tempfile.TemporaryDirectory() as tmp:
            # Plain AssertionError (e.g. test_ci_workflow_guards_are_wired.py): no FAIL:/ERROR: line in body,
            # only `FAILED: <path> (exit 1)` in summary (which new_red_only.sh matches in test-id mode).
            assertion_log = Path(tmp) / "assertion.out"
            assertion_log.write_text(
                "==> tests/test_pass.py ok in 1.0s\n"
                "OK\n"
                "==> tests/test_wired.py FAILED (exit 1) in 3.7s\n"
                "Traceback (most recent call last):\n"
                "  File \"tests/test_wired.py\", line 420, in test_allowlist\n"
                "    assert exists\n"
                "AssertionError: allowlisted file missing\n"
                "==> 2 tests in 4.7s (jobs=8, serial=0); 1 failed\n"
                "FAILED: tests/test_wired.py (exit 1)\n",
                encoding="utf-8",
            )
            self.assertEqual(step.head_failed_paths(assertion_log), {"tests/test_wired.py"})

            # Timeout (exit 124, e.g. test_cmux_next_route.py): no FAIL: line in body, only summary FAILED line.
            timeout_log = Path(tmp) / "timeout.out"
            timeout_log.write_text(
                "==> tests/test_pass.py ok in 1.0s\n"
                "OK\n"
                "==> tests/test_route.py FAILED (exit 124) in 134.5s\n"
                "run_python_test_lane: killed after 134s timeout\n"
                "==> 2 tests in 135.5s (jobs=8, serial=0); 1 failed\n"
                "FAILED: tests/test_route.py (exit 124)\n",
                encoding="utf-8",
            )
            self.assertEqual(step.head_failed_paths(timeout_log), {"tests/test_route.py"})

            # Without a summary FAILED line and with free-text-only body, still fails closed (None).
            free_text_log = Path(tmp) / "freetext.out"
            free_text_log.write_text(
                "==> tests/test_a.py FAILED (exit 1) in 1.0s\n"
                "free text only\n"
                "==> 1 tests in 1.0s (jobs=1, serial=0); 1 failed\n",
                encoding="utf-8",
            )
            self.assertIsNone(step.head_failed_paths(free_text_log))

            # Passing test emitting ^red: still takes precedence over summary FAILED lines.
            red_precedence_log = Path(tmp) / "red.out"
            red_precedence_log.write_text(
                "==> tests/test_a.py ok in 0.5s\n"
                "red: x: y\n"
                "==> tests/test_b.py FAILED (exit 1) in 0.5s\n"
                "AssertionError: boom\n"
                "==> 2 tests in 1.0s (jobs=2, serial=0); 1 failed\n"
                "FAILED: tests/test_b.py (exit 1)\n",
                encoding="utf-8",
            )
            self.assertEqual(step.head_failed_paths(red_precedence_log), {"tests/test_a.py", "tests/test_b.py"})

            # Unstructured crash (e.g. SyntaxError) and bare \r before FAIL: stay fail-closed (None).
            for name, text in (
                (
                    "syntax_crash",
                    "==> tests/test_red.py FAILED (exit 1) in 0.2s\n"
                    "SyntaxError: invalid syntax\n"
                    "==> 1 tests in 0.2s (jobs=8, serial=0); 1 failed\n"
                    "FAILED: tests/test_red.py (exit 1)\n",
                ),
                (
                    "cr_fail",
                    "==> tests/test_red.py FAILED (exit 1) in 0.2s\n"
                    "progress...\rFAIL: test_hidden (__main__.Suite)\n"
                    "==> 1 tests in 0.2s (jobs=8, serial=0); 1 failed\n"
                    "FAILED: tests/test_red.py (exit 1)\n",
                ),
            ):
                bad = Path(tmp) / f"{name}.out"
                bad.write_bytes(text.encode("utf-8"))
                self.assertIsNone(step.head_failed_paths(bad), name)



class CoveredSiblingDedupTests(unittest.TestCase):
    def test_covered_python_tests_extracts_unconditional_blocking_steps_only(self) -> None:
        import ci_steps

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            slow = root / "scripts" / "ci" / "cmux-next-slow-checks.txt"
            slow.parent.mkdir(parents=True)
            slow.write_text(
                "[checks-structure]\n"
                "python3 tests/test_cmux_next_checks_workflow.py\n"
                "python3 tests/test_dev_landing_place.py\n"
                "[other-group]\n"
                "python3 tests/test_other_group.py\n",
                encoding="utf-8",
            )
            steps = [
                ci_steps.Step(
                    name="ci-step-table-land",
                    job="linux",
                    run="scripts/ci/new_red_only.sh land -- python3 tests/test_ci_step_table.py",
                ),
                ci_steps.Step(
                    name="ci-workflow-shape-guards",
                    job="linux",
                    run=(
                        "for t in workflows_have_no_repeated_keys \\\n"
                        "         runs_on_values; do\n"
                        "  python3 \"tests/test_ci_$t.py\" &\n"
                        "done\n"
                    ),
                ),
                ci_steps.Step(
                    name="workflow-runner-guards",
                    job="linux",
                    run=(
                        "for t in tests/test_ci_owned_pool_sources.py tests/test_ci_runner_set.py; do\n"
                        "  python3 \"$t\"\n"
                        "done\n"
                    ),
                ),
                ci_steps.Step(
                    name="next-checks-structure",
                    job="linux",
                    run="group() { awk -v g=checks-structure '/^\\[/ { on = ($0 == \"[\" g \"]\"); next } on' scripts/ci/cmux-next-slow-checks.txt; }\n",
                ),
                # Must NOT be considered covered: advisory, alone, remote, tooling-tests conditional, self, or inside if
                ci_steps.Step(name="advisory-step", job="linux", blocks=False, run="python3 tests/test_advisory.py"),
                ci_steps.Step(name="alone-step", job="linux", alone=True, run="python3 tests/test_alone.py"),
                ci_steps.Step(name="remote-step", job="linux", remote=True, run="python3 tests/test_remote.py"),
                ci_steps.Step(
                    name="tooling-tests-1",
                    job="linux",
                    run="if want tt-a; then python3 tests/test_conditional_tooling.py; fi",
                ),
                ci_steps.Step(
                    name="conditional-if",
                    job="linux",
                    run="if [ -f foo ]; then\n  python3 tests/test_inside_if.py\nfi\npython3 tests/test_after_if.py\n",
                ),
                ci_steps.Step(
                    name="python-tests-reading-changes-1",
                    job="linux",
                    run="python3 scripts/ci/python_tests_reading_changes.py --shard 1/4",
                ),
            ]
            covered = ci_steps.covered_python_tests(steps, root=root)
            self.assertEqual(
                covered,
                {
                    "tests/test_ci_step_table.py",
                    "tests/test_ci_workflows_have_no_repeated_keys.py",
                    "tests/test_ci_runs_on_values.py",
                    "tests/test_ci_owned_pool_sources.py",
                    "tests/test_ci_runner_set.py",
                    "tests/test_cmux_next_checks_workflow.py",
                    "tests/test_dev_landing_place.py",
                    "tests/test_after_if.py",
                },
            )

    def test_step_key_changes_when_covered_set_changes_for_reading_changes_only(self) -> None:
        import ci_steps

        table = ci_steps.Table(jobs={}, steps={}, setup={}, tools={})
        ptrc = ci_steps.Step(name="python-tests-reading-changes-1", job="linux", run="echo ok")
        other = ci_steps.Step(name="other-step", job="linux", run="echo ok")
        k_none = ci_steps.step_key(ptrc, table, [], "tree", ["a"], {}, covered=None)
        k_cov = ci_steps.step_key(ptrc, table, [], "tree", ["a"], {}, covered=["tests/test_ci_step_table.py"])
        self.assertNotEqual(k_none, k_cov)
        # Non-reading-changes step keys are unaffected.
        self.assertEqual(
            ci_steps.step_key(other, table, [], "tree", ["a"], {}, covered=None),
            ci_steps.step_key(other, table, [], "tree", ["a"], {}, covered=["tests/test_ci_step_table.py"]),
        )

    def test_python_tests_reading_changes_excludes_covered_and_respects_opt_out(self) -> None:
        import python_tests_reading_changes as step

        tests = [
            {"path": "tests/test_ci_step_table.py", "why": "reads .github/workflows"},
            {"path": "tests/test_unique_guard.py", "why": "reads .github/workflows"},
        ]
        with tempfile.TemporaryDirectory() as tmp:
            cov = Path(tmp) / "covered.txt"
            cov.write_text("tests/test_ci_step_table.py\n", encoding="utf-8")
            with mock.patch.dict(os.environ, {}, clear=False):
                os.environ.pop("CMUX_DEDUP_COVERED_TESTS", None)
                kept, skipped = step.exclude_covered(tests, step.covered_paths(str(cov)))
                self.assertEqual([t["path"] for t in kept], ["tests/test_unique_guard.py"])
                self.assertEqual(skipped, 1)
            with mock.patch.dict(os.environ, {"CMUX_DEDUP_COVERED_TESTS": "0"}):
                self.assertEqual(step.covered_paths(str(cov)), set())

    def test_shard_worker_jobs_boosts_solo_heavy_sharded_suite_only(self) -> None:
        import python_tests_reading_changes as step
        import run_python_test_lane as lane

        with tempfile.TemporaryDirectory() as tmp:
            troot = Path(tmp)
            (troot / "tests").mkdir()
            sharded = troot / "tests/test_heavy_sharded.py"
            sharded.write_text('if __name__ == "__main__":\n    unittest_shard.main()\n', encoding="utf-8")
            plain = troot / "tests/test_heavy_plain.py"
            plain.write_text('if __name__ == "__main__":\n    unittest.main()\n', encoding="utf-8")
            seconds = {
                "tests/test_heavy_sharded.py": 502.7,
                "tests/test_heavy_plain.py": 502.7,
            }
            self.assertEqual(
                step.shard_worker_jobs([{"path": "tests/test_heavy_sharded.py"}], 8, 4, seconds=seconds, root=troot),
                6,
            )
            self.assertEqual(
                step.shard_worker_jobs([{"path": "tests/test_heavy_plain.py"}], 8, 4, seconds=seconds, root=troot),
                2,
            )
            self.assertEqual(
                step.shard_worker_jobs(
                    [{"path": "tests/test_heavy_sharded.py"}, {"path": "tests/test_heavy_plain.py"}],
                    8, 4, seconds=seconds, root=troot,
                ),
                2,
            )
            self.assertEqual(
                step.shard_worker_jobs(
                    [{"path": "tests/test_heavy_sharded.py"}],
                    8, 4, seconds={"tests/test_heavy_sharded.py": 25.0}, root=troot,
                ),
                2,
            )
            with mock.patch.object(lane, "ROOT", troot):
                self.assertEqual(lane.file_shard_count("tests/test_heavy_sharded.py", 6), 4)
                self.assertEqual(
                    lane.file_shard_count("tests/test_heavy_sharded.py", 6, max_shards=lane.MAX_SOLO_FILE_SHARDS),
                    6,
                )


if __name__ == "__main__":
    unittest.main()

