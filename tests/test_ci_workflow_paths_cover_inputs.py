#!/usr/bin/env python3
"""Every file a path-filtered workflow's tests read starts that workflow, or the guard router runs the test for it.

scripts/ci/workflow_paths_cover_inputs.py reads each workflow with `paths:` or `paths-ignore:` on push or
pull_request, finds the tests its steps run, follows their imports, sourced scripts and the files they open by a
path built from `__file__`, and lists every such input the event's filter does not admit. A PR that changes only
that input starts no run of the workflow, merges green, and leaves the red for the next PR that touches a listed
path (cmuxterm-hq#8984: a suite imported a sibling tool's module its workflow did not list).

A gap is excused when cmux-next-guards.yml, which runs on every feat-cmux-next push and every pull request but a
docs-only one (its only filter is scripts/ci/docs_only_paths.py's block; an input that block leaves out is never
excused), runs the same test for that input: `guards-local.sh --feat-routes` runs ci-guards.yml's `ci` group plus the
groups detect_linux_guard_changes.classify_feat routes the changed path to (scripts/ci/run_ci_guards.py plans
them).
"""
from __future__ import annotations

import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))

import workflow_paths_cover_inputs as detector  # noqa: E402
# tests/git_fixture_env.py, loaded by path: `python3 -I` puts no script folder on sys.path.
import importlib.util as _git_fixture_importlib  # noqa: E402
from os import path as _git_fixture_path  # noqa: E402
_git_fixture_spec = _git_fixture_importlib.spec_from_file_location(
    "git_fixture_env", _git_fixture_path.join(_git_fixture_path.dirname(_git_fixture_path.abspath(__file__)), "git_fixture_env.py"))
git_fixture_env = _git_fixture_importlib.module_from_spec(_git_fixture_spec)
_git_fixture_spec.loader.exec_module(git_fixture_env)

# (workflow, event) -> why its filter deliberately leaves out inputs of the tests it runs. Each needs a reason; an
# entry with no gap left behind it fails.
# cmux-next.yml's push list no longer stays the product list (#21504): a pull request skips its checks and fast
# tier (cargo) jobs (scripts/ci/affected-jobs.json pull_request_skip), so its push starts on every path its pull
# request does, and no push gap is left to excuse.
EXEMPT: dict[tuple[str, str], str] = {}

# (workflow, input) -> why the "read" is a path the test names as data, not a file it opens. Each needs a reason; an
# entry with no gap left behind it fails.
NAMED_NOT_READ: dict[tuple[str, str], str] = {
    # README.md and README.ja.md left with base's docs-only put-backs (scripts/ci/docs_only_paths.py).
}


def guard_router(repo=None):
    """covered(test, path, workflow, event, document): whether cmux-next-guards' routed guard run executes `test` for
    a change to `path` every time `event` starts the workflow.

    cmux-next-guards runs for feat-cmux-next pull requests and pushes only, so it covers an event only when that
    event is limited to feat-cmux-next. A push run routes every group, release-notary included."""
    import detect_linux_guard_changes  # noqa: PLC0415 - scripts/ci, the router
    import run_ci_guards  # noqa: PLC0415

    units = run_ci_guards.plan(run_ci_guards.load_yaml(ROOT / ".github/workflows/ci-guards.yml"), "BASE", "HEAD")
    walker = detector.Walker(repo if repo is not None else detector.Repo.load(ROOT))
    tests: dict[str, set[str]] = {}
    for unit in units:
        for step in unit.steps:
            cwd = str(ROOT / step.working_directory) if step.working_directory else str(ROOT)
            for name in {unit.group, unit.job} - {None}:
                tests.setdefault(name, set()).update(walker.entries(step.run, cwd, {}))
    cache: dict[tuple[str, str], set[str]] = {}

    def feat_only(document, event: str) -> bool:
        config = detector.triggers(document).get(event)
        branches = config.get("branches") if isinstance(config, dict) else None
        return isinstance(branches, list) and set(map(str, branches)) == {"feat-cmux-next"}

    # cmux-next-guards' own pull_request filter (the docs-only block, scripts/ci/docs_only_paths.py): a path it
    # leaves out starts no guards run, so the router covers nothing for it.
    guards = detector.filtered_events(detector.load_yaml(ROOT / ".github/workflows/cmux-next-guards.yml"))

    def covered(test: str, path: str, workflow: str, event: str, document) -> bool:
        if not feat_only(document, event):
            return False
        if event in guards and not detector.admits(*guards[event], path):
            return False
        key = (path, event)
        if key not in cache:
            groups = set(run_ci_guards.FAST_GROUPS) | set(detect_linux_guard_changes.classify_feat([path]))
            cache[key] = set().union(*(tests.get(group, set()) for group in groups))
        return test in cache[key]

    return covered


class WorkflowPathsCoverInputs(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        repo = detector.Repo.load(ROOT)
        cls.gaps, cls.unknown, cls.checked = detector.find_gaps(ROOT, covered=guard_router(repo), repo=repo)

    def test_every_input_of_a_filtered_workflows_tests_starts_it(self):
        open_gaps = [g for g in self.gaps if (g.workflow, g.event) not in EXEMPT
                     and (g.workflow, str(g.input)) not in NAMED_NOT_READ]
        lines = [f"{g.workflow} ({g.event}): {g.input}  [{' -> '.join(g.chain)}]" for g in open_gaps]
        self.assertEqual(lines, [], "add each input to the workflow's paths (both lists), or the test misses its "
                                    "changes (docs: scripts/ci/workflow_paths_cover_inputs.py)")

    def test_every_named_not_read_entry_still_has_a_gap_and_a_reason(self):
        found = {(g.workflow, str(g.input)) for g in self.gaps}
        for key, reason in NAMED_NOT_READ.items():
            self.assertTrue(reason.strip(), key)
            self.assertIn(key, found, f"{key} has no gap left: remove its NAMED_NOT_READ entry")

    def test_every_exemption_still_has_a_gap_and_a_reason(self):
        exempted = {(g.workflow, g.event) for g in self.gaps}
        for key, reason in EXEMPT.items():
            self.assertTrue(reason.strip(), key)
            self.assertIn(key, exempted, f"{key} has no gap left: remove its EXEMPT entry")

    def test_the_detector_reads_the_workflows(self):
        self.assertIn(".github/workflows/cmux-next.yml", self.checked)
        self.assertTrue(self.checked[".github/workflows/cmux-next.yml"], "cmux-next.yml runs tests the detector found")


class DetectorUnits(unittest.TestCase):
    def test_filters_follow_github(self):
        admits = detector.admits
        self.assertTrue(admits("paths", ["scripts/ci/**"], "scripts/ci/a/b.py"))
        self.assertFalse(admits("paths", [".github/workflows/*.yml"], ".github/workflows/x/y.yml"))
        self.assertFalse(admits("paths", ["build/**", "!build/**/*.md"], "build/a/README.md"))
        self.assertTrue(admits("paths", ["build/**", "!build/a/**", "build/a/keep.py"], "build/a/keep.py"))
        self.assertFalse(admits("paths-ignore", ["docs/**"], "docs/x.md"))
        self.assertTrue(admits("paths-ignore", ["docs/**"], "src/x.py"))
        self.assertTrue(admits("paths", ["**/*.py"], "a.py"))

    def test_ordered_filters_match_the_forward_reference(self):
        from itertools import product

        patterns = ["**", "!**", "src/**", "!src/**", "src/*.py", "!src/*.py",
                    "src/a.py", "**/*.md", "a[bc].py", "a[.py", ""]
        paths = ["", "src/a.py", "src/a/b.py", "src/a.md", "ab.py", "a[.py", "outside.txt"]
        for count in range(4):
            for ordered in product(patterns, repeat=count):
                for path in paths:
                    matched = False
                    for pattern in ordered:
                        negated = pattern.startswith("!")
                        if detector.glob_regex(pattern[1:] if negated else pattern).match(path):
                            matched = not negated
                    self.assertEqual(detector.admits("paths", list(ordered), path), matched)
                    self.assertEqual(detector.admits("paths-ignore", list(ordered), path), not matched)

    def test_compiled_filter_reuses_order_but_not_mutated_patterns(self):
        detector.compiled_filter.cache_clear()
        try:
            patterns = ["src/**", "!src/a.py"]
            self.assertFalse(detector.admits("paths", patterns, "src/a.py"))
            self.assertTrue(detector.admits("paths", patterns, "src/b.py"))
            self.assertEqual(detector.compiled_filter.cache_info().hits, 1)
            patterns.reverse()
            self.assertTrue(detector.admits("paths", patterns, "src/a.py"))
            self.assertEqual(detector.compiled_filter.cache_info().misses, 2)
        finally:
            detector.compiled_filter.cache_clear()

    def test_last_matching_pattern_stops_the_scan(self):
        from unittest.mock import Mock, patch

        earlier, last = Mock(), Mock()
        last.match.return_value = True
        with patch.object(detector, "compiled_filter", return_value=((True, last), (False, earlier))):
            self.assertFalse(detector.admits("paths", ["src/**", "!src/a.py"], "src/a.py"))
            last.match.assert_called_once_with("src/a.py")
            earlier.match.assert_not_called()

    def test_event_conditions_drop_only_other_events(self):
        self.assertFalse(detector.may_run_for("github.event_name == 'schedule'", "pull_request"))
        self.assertTrue(detector.may_run_for("github.event_name == 'schedule' || inputs.x", "pull_request"))
        self.assertFalse(detector.may_run_for("${{ github.event_name != 'pull_request' }}", "pull_request"))
        self.assertTrue(detector.may_run_for("${{ github.event_name != 'pull_request' }}", "push"))

    def test_run_targets(self):
        self.assertEqual(detector.run_targets(["python3", "-I", "tests/test_a.py", "-v"]), ["tests/test_a.py"])
        self.assertEqual(detector.run_targets(["X=1", "bash", "-o", "pipefail", "t.sh"]), ["t.sh"])
        self.assertEqual(detector.run_targets(["python3", "-m", "unittest", "a"]), [])
        self.assertEqual(detector.run_targets(["for", "t", "in", "a.py", "b.py"]), ["a.py", "b.py"])
        self.assertEqual(detector.run_targets(["chmod", "+x", "scripts/*.sh"]), ["chmod"])

    def test_python_paths_from_file(self):
        import ast
        import tempfile

        with tempfile.TemporaryDirectory() as tmp:
            source = Path(tmp) / "pkg" / "test_x.py"
            source.parent.mkdir()
            source.write_text(
                "import sys, subprocess\nfrom pathlib import Path\n"
                "ROOT = Path(__file__).resolve().parents[1]\n"
                "sys.path.insert(0, str(ROOT / 'tools' / 'lib'))\n"
                "DATA = ROOT / 'fixtures' / 'a.json'\n"
                "subprocess.run([sys.executable, str(ROOT / 'tools' / 'run.py')])\n"
                "import helper\n"
            )
            facts = detector.python_facts(str(source))
            self.assertIn(str(Path(tmp) / "tools" / "lib"), facts.sys_path)
            self.assertIn(str(Path(tmp) / "fixtures" / "a.json"), facts.paths)
            self.assertIn(str(Path(tmp) / "tools" / "run.py"), facts.runs)
            self.assertNotIn(str(Path(tmp) / "fixtures" / "a.json"), facts.runs)
            self.assertIn(("helper", 0, ()), facts.imports)
            ast.parse(source.read_text())

    def test_review_findings_on_a_fixture_repo(self):
        """Each case a review of the first version reproduced: a cached sys.path addition, an undotted unittest module,
        `go test $(go list)` and a Go file read, a `<` operand, a test covered while another is not, and a broken
        nested action file."""
        import subprocess

        files = {
            ".github/workflows/w.yml": (
                "on:\n  pull_request:\n    paths: ['a/**', '.github/workflows/w.yml']\n"
                "jobs:\n  t:\n    runs-on: x\n    steps:\n"
                "      - run: python3 a/test_one.py && python3 a/test_two.py\n"
                "      - run: cd a && python3 -m unittest -v solo_test\n"
                "      - run: bash a/test_redirect.sh\n"
                "      - run: |\n          pkgs=$(go list ./... | grep -v x)\n          go test $pkgs\n"
                "        working-directory: g\n"
                "      - uses: ./.github/actions/broken\n"
            ),
            ".github/actions/broken/action.yml": "runs: [unclosed\n",
            "a/test_one.py": "import sys\nfrom pathlib import Path\nsys.path.insert(0, str(Path(__file__).resolve().parent.parent / 'lib'))\nimport boot\n",
            "a/test_two.py": "import sys\nfrom pathlib import Path\nsys.path.insert(0, str(Path(__file__).resolve().parent.parent / 'lib'))\nimport boot\n",
            "lib/boot.py": "import sys\nfrom pathlib import Path\nsys.path.insert(0, str(Path(__file__).resolve().parent.parent / 'deep'))\nimport deepmod\n",
            "deep/deepmod.py": "",
            "a/solo_test.py": "import solo_dep\n",
            "a/solo_dep.py": "",
            "a/test_redirect.sh": "cat < data/input.py\n",  # relative to the step's directory
            "data/input.py": "import shouldnotfollow\n",
            "data/shouldnotfollow.py": "",
            "g/go.mod": "module ex\n",
            "g/p/p.go": "package p\n",
            "g/p/p_test.go": 'package p\nconst wf = "x.yml"\nfunc f() { os.ReadFile(filepath.Join("..", "..", "spec", wf)) }\n',
            "spec/x.yml": "",
        }
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            for rel, text in files.items():
                (root / rel).parent.mkdir(parents=True, exist_ok=True)
                (root / rel).write_text(text)
            subprocess.run(["git", "init", "-q", str(root)], check=True)
            subprocess.run(["git", "-C", str(root), "add", "."], check=True)
            gaps, unknown, checked = detector.find_gaps(root)
            found = {g.input for g in gaps}
            # Both tests reach deep/deepmod.py through lib/boot.py, whichever was walked first.
            self.assertIn("deep/deepmod.py", found)
            self.assertLessEqual({"a/test_one.py", "a/test_two.py", "a/solo_test.py", "g/p/p_test.go"},
                                 set(checked[".github/workflows/w.yml"]))
            self.assertIn("spec/x.yml", found)  # the Go test's ReadFile
            self.assertIn("data/input.py", found)  # read through `<`: data
            self.assertNotIn("data/shouldnotfollow.py", found)  # ...so its imports are not followed
            self.assertIn("lib/boot.py", found)
            self.assertTrue(any("unreadable" in " ".join(v) for v in unknown.values()), unknown)

            # An input read by two tests is a gap unless the router covers both.
            only_one = detector.find_gaps(root, covered=lambda test, path, *_: test == "a/test_one.py")[0]
            self.assertIn("lib/boot.py", {g.input for g in only_one})
            both = detector.find_gaps(root, covered=lambda test, path, *_: test in ("a/test_one.py",
                                                                                     "a/test_two.py"))[0]
            self.assertNotIn("lib/boot.py", {g.input for g in both})

    def test_shell_forms(self):
        words = list(detector.shell_words('DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"\n'
                                          'source "$DIR/lib.sh"\n. "$UNSET/x.sh"\n', "/r/s", {}, []))
        self.assertEqual(words[0], ["source", "/r/s/lib.sh"])
        self.assertEqual(words[1], [".", "$UNSET/x.sh"])

    def test_parallel_prewarm_matches_serial_find_gaps(self):
        import os
        import subprocess
        from unittest import mock

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            git_fixture_env.init_repo(root)
            (root / ".github/workflows").mkdir(parents=True)
            (root / "tests").mkdir()
            (root / "scripts/ci").mkdir(parents=True)
            (root / "scripts/ci/shared_lib.py").write_text("VALUE = 1\n", encoding="utf-8")
            (root / "outside.txt").write_text("x\n", encoding="utf-8")
            run_lines = []
            for i in range(36):
                t = root / "tests" / f"test_mod_{i}.py"
                extra = (
                    "from pathlib import Path\n"
                    "P = Path(__file__).resolve().parents[1] / 'outside.txt'\n"
                    if i == 0 else ""
                )
                t.write_text(
                    "import sys\nfrom pathlib import Path\n"
                    "sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'scripts/ci'))\n"
                    "import shared_lib\n" + extra,
                    encoding="utf-8",
                )
                run_lines.append(f"python3 tests/test_mod_{i}.py")
            (root / ".github/workflows/ci.yml").write_text(
                "on:\n  pull_request:\n    paths: ['tests/**', 'scripts/ci/**']\n"
                "jobs:\n  j:\n    runs-on: ubuntu-latest\n    steps:\n      - run: |\n"
                + "".join(f"          {line}\n" for line in run_lines),
                encoding="utf-8",
            )
            subprocess.run(["git", "-C", tmp, "add", "."], check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            with mock.patch.dict(os.environ, {"CMUX_WPCI_SERIAL": "1"}):
                ser = detector.find_gaps(root)
            env_par = {k: v for k, v in os.environ.items() if k != "CMUX_WPCI_SERIAL"}
            with mock.patch.dict(os.environ, env_par, clear=True):
                par = detector.find_gaps(root)
            self.assertEqual(par, ser)
            self.assertEqual({g.input for g in par[0]}, {"outside.txt"})


if __name__ == "__main__":
    unittest.main()
