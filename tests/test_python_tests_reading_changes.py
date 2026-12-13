#!/usr/bin/env python3
"""The detector for "a PR edits a file a Python test reads, and the test does not run" (python_tests_reading_changes.py)."""
import contextlib
import io
import os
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


def tree(files: dict[str, str]) -> Path:
    root = Path(tempfile.mkdtemp())
    for name, text in files.items():
        (root / name).parent.mkdir(parents=True, exist_ok=True)
        (root / name).write_text(text)
    subprocess.run(["git", "-C", str(root), "init", "-q"], check=True)
    subprocess.run(["git", "-C", str(root), "add", "-A"], check=True)
    return root


def selected(root: Path, *changed: str) -> dict[str, str]:
    return {t["path"]: t["why"] for t in focused_tests.plan(root, list(changed))["python"]}


class ReadsSelectTests(unittest.TestCase):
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

    def test_cloud_power_model_export_routes_to_static_guard(self) -> None:
        """A future table-only change must execute the model proof, not just the changed-file tests."""
        import python_tests_reading_changes as step
        model = "tests/test_cloud_power_model.py"
        table = "schemas/cloud-machine-power/table.json"
        root = tree({
            model: (ROOT / model).read_text(encoding="utf-8"),
            table: "{}",
            "tests/test-execution.d/cloud.toml": '[[test]]\npath = "tests/test_cloud_power_model.py"\nlane = "linux-guard"\n',
        })
        self.assertIn(table, step.derived_inputs(root))
        picked = {item["path"]: item["lane"] for item in step.select([table], root)}
        self.assertEqual(picked.get(model), "linux-guard")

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
                self.assertIn("schemas/cloud-machine-power/table.json", table_step.inputs)
        if parts != [name]:
            count = len(parts)
            self.assertEqual(parts, sorted((f"{name}-{k}" for k in range(1, count + 1)), key=str))
            for k in range(1, count + 1):
                self.assertIn(f"--shard {k}/{count}", steps[f"{name}-{k}"].run, f"{name}-{k} runs part {k} of {count}")

    def test_the_map_is_built_where_it_is_used_never_committed(self) -> None:
        """Leo, 2026-10-21: "don't commit generatable files". The committed copy drifted on every base merge and
        refused the pull request until someone ran --write by hand (cmux#78782, cmux#78641)."""
        import python_tests_reading_changes as step
        tracked = subprocess.run(["git", "-C", str(ROOT), "ls-files", "--", step.INPUTS],
                                 capture_output=True, text=True, check=True).stdout
        self.assertEqual(tracked, "", f"{step.INPUTS} is built by ci_steps.load; take it out of git")
        readers = sorted(p.name for p in (ROOT / ".github" / "workflows").glob("*.yml") if step.INPUTS in p.read_text())
        self.assertEqual(readers, [], f"{step.INPUTS} is built by ci_steps.load; no workflow checks it out")
        ignored = subprocess.run(["git", "-C", str(ROOT), "check-ignore", "-q", "--no-index", step.INPUTS])
        self.assertEqual(ignored.returncode, 0, f"{step.INPUTS} (--write's output) belongs in .gitignore")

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
        # The ci-stable overlay may add runner options (e.g. --budget).
        # Test the selected paths, rather than their positional offset.
        argv = run.call_args.args[0]
        self.assertEqual([argv[i + 1] for i, arg in enumerate(argv) if arg == "--path"], [failed])
        self.assertEqual(argv[-2:], ["--path", failed])
        self.assertNotIn(self.step.SHARD_ENV, run.call_args.kwargs["env"])
        self.assertNotIn(self.step.HEAD_OUT_ENV, run.call_args.kwargs["env"])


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

    def test_a_workflow_merge_selects_the_workflow_readers_within_the_cap(self) -> None:
        # The merge that touches one workflow runs its readers on the base, and they fit the step.
        got = selected(ROOT, ".github/workflows/cloud-selftest.yml")
        self.assertIn("tests/test_ci_api_call_log_bootstrap.py", got)
        lane = {t["path"] for t in self.step.select([".github/workflows/cloud-selftest.yml"])}
        self.assertLessEqual(len(lane), self.step.CAP)


class SelectedConsistencyChecksRunTests(unittest.TestCase):
    """A seconds-long consistency check this step selects for a change runs; it is not dropped for lane = "manual".

    tests/test_ci_workflow_job_bounds.py reads every workflow and .github/workflow-job-bounds.json, and a workflow
    edit selected it, but its registry lane was "manual" (kept so under the 2026-10-23 no-new-CI rule, lifted
    2026-11-18), so select() dropped it: #76246 added an unlisted always() job and base went red until #78662. About
    90 checks sat in that lane on the same lifted rule (RFD 0212: each repo's selector runs what the diff can affect).
    """

    @classmethod
    def setUpClass(cls) -> None:
        import python_tests_reading_changes as step
        import validate_test_execution_registry as registry
        cls.step, cls.registry = step, registry

    def test_a_workflow_edit_runs_the_job_bounds_check(self) -> None:
        for path in (".github/workflows/cmux-tui-artifacts.yml", ".github/workflow-job-bounds.json"):
            with self.subTest(path=path):
                picked = {t["path"] for t in self.step.select([path])}
                self.assertIn("tests/test_ci_workflow_job_bounds.py", picked)

    def test_no_test_stays_manual_on_the_lifted_no_new_ci_rule(self) -> None:
        """The rule a reason cites is gone, so the entry is an exemption with no cause: wire the test (a ci-guards.yml
        step, then lane linux-guard), or say what really keeps it out (red at base, too slow, not Python)."""
        stale = sorted(
            entry["path"] for entry in self.registry.load_tree(ROOT)
            if entry.get("lane") == "manual" and isinstance(entry.get("path"), str)
            and ("No new CI tests" in str(entry.get("reason", "")) or "no-new-CI rule" in str(entry.get("reason", "")))
        )
        self.assertEqual(stale, [], "manual only because of the lifted 2026-10-23 no-new-CI rule")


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
                "def plan(root, files, *, names_data):\n"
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
                name: value for name, value in os.environ.items()
                if name not in (step.HEAD_OUT_ENV, step.SHARD_ENV)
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


if __name__ == "__main__":
    unittest.main()
