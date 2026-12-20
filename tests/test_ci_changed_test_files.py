#!/usr/bin/env python3
"""changed_test_files.py: a diff that changes only test X selects X, for every test kind (2026-12-06).

Leo: "Explicitly test cases where a small input change must invalidate downstream results." Each case is one changed
test file, alone, and the selection it must produce.
"""
from __future__ import annotations

import contextlib
import importlib.util
import io
import os
import re
import subprocess
import sys
import tempfile
import unittest
import unittest.mock
from pathlib import Path

HERE = Path(__file__).resolve().parents[1] / "scripts" / "ci"
sys.path.insert(0, os.path.dirname(str(HERE / "changed_test_files.py")))
import changed_test_files as ctf  # by name: one module object per file (tests/test_script_module_loads.py)
spec = importlib.util.spec_from_file_location("changed_test_files_replay", HERE / "changed_test_files_replay.py")
replay = importlib.util.module_from_spec(spec)
spec.loader.exec_module(replay)

# --- this repository ------------------------------------------------------------------------------------------------
THIS_REPO: dict = {
    # (changed paths, Python/shell files it must run, suites it must turn on)
    "cases": [
        (["tests/test_ci_changed_test_files.py"], ["tests/test_ci_changed_test_files.py"], []),
        # The carry CLI is named like a test but defines none. A neighboring unittest still routes.
        (["scripts/ci/test_compile_carry.py"], [], []),
        (["scripts/ci/test_launch_tti_check.py"], ["scripts/ci/test_launch_tti_check.py"], []),
        (["scripts/cmux-next/test-gate.sh"], ["scripts/cmux-next/test-gate.sh"], []),
    ],
    "workflow": ".github/workflows/changed-tests.yml",
    "needles": [
        "python3 scripts/ci/changed_test_files.py < \"$RUNNER_TEMP/changed-tests-paths\" | tee -a \"$GITHUB_OUTPUT\"",
        # GitHub checks out the test merge, whose first parent is the target branch even after a PR base update.
        "git diff --no-renames --name-only HEAD^1 HEAD > \"$RUNNER_TEMP/changed-tests-paths\"",
        # --base HEAD^1: a failed changed file is run again at the merge parent, and a red it shares test for test is
        # the base's, not counted. Base pushes never run this workflow, so no base verdict exists for the land judge
        # to compare with; without it a base red in a changed file stops the PR (cmux#81615, 2026-12-12).
        "python3 scripts/ci/changed_test_files.py --timeout 1500 --base HEAD^1 --run \"${files[@]}\"",
        "python3 tests/test_ci_changed_test_files.py",
    ],
}
# --------------------------------------------------------------------------------------------------------------------

CONFIG = {
    "depth": 0, "allow": "ci/allow.txt", "cwd": {"ops/tool/": "ops/tool"},
    "suites": [("rust", r"^tests/", ["rust"]), ("go", r"^bridge/", ["go"]), ("js", r"^web/", ["web"])],
}
SH_FLOW = """\
name: sh
on:
  pull_request:
    paths: ['podman/**']
jobs:
  t:
    runs-on: x
    steps:
      - run: bash podman/test-closure.sh
"""


class Tree:
    def __init__(self, files: dict[str, str]):
        self._tmp = tempfile.TemporaryDirectory()
        self.root = Path(self._tmp.name)
        for path, text in files.items():
            p = self.root / path
            p.parent.mkdir(parents=True, exist_ok=True)
            p.write_text(text)

    def route(self, changed):
        return ctf.route(list(changed), self.root, files=[str(p.relative_to(self.root))
                                                         for p in self.root.rglob("*") if p.is_file()],
                         config=CONFIG)


PASS_MAIN = "import unittest\nclass T(unittest.TestCase):\n    def test_x(self): pass\nunittest.main()\n" \
    .replace("unittest.main()", "if __name__ == '__main__':\n    unittest.main()")


class EachKindAloneSelectsItself(unittest.TestCase):
    def setUp(self):
        self.tree = Tree({
            ".github/workflows/sh.yml": SH_FLOW,
            "ci/allow.txt": "# path # reason\nscripts/test-macos-vm.py # needs macOS Virtualization.framework\n"
                            "vendor/leo-workspace/ # leo-workspace's own CI runs these\n",
            "vendor/leo-workspace/apps/a.test.ts": "",
            "vendor/other/test_y.py": PASS_MAIN,
            "scripts/test-thing.py": PASS_MAIN,
            "tools/lw/test_snapshot.py": PASS_MAIN,
            "pkg/thing_test.py": PASS_MAIN,
            "scripts/test-macos-vm.py": PASS_MAIN,
            "scripts/test-bootstrap.sh": "true\n",
            "podman/test-closure.sh": "true\n",
            "tests/cli.rs": "",
            "crates/other/tests/e2e.rs": "",
            "bridge/protocol_test.go": "",
            "cmd/other/main_test.go": "",
            "web/src/plan.test.ts": "",
            "site/app.spec.tsx": "",
            "App/Tests/FooTests.swift": "",
            "gems/thing_spec.rb": "",
            "tests/fixtures/test_data.py": "",
            "vendor/leo-workspace/tools/test_x.py": PASS_MAIN,
            "docs/test_plan.md": "",
            "scripts/lib.py": "",
            "scripts/a b-test.py": "",
        })
        self.addCleanup(self.tree._tmp.cleanup)

    def check(self, path, run=(), suites=(), routed=False, allowed=False, unmapped=False):
        r = self.tree.route([path])
        self.assertEqual(r["run"], list(run), r)
        self.assertEqual(sorted(r["suites"]), list(suites), r)
        self.assertEqual(path in r["routed"], routed, r)
        self.assertEqual(path in r["allowed"], allowed, r)
        self.assertEqual(path in r["unmapped"], unmapped, r)

    def test_nothing_changed_selects_nothing(self):
        self.assertEqual(self.tree.route([]), {"run": [], "suites": {}, "routed": {}, "allowed": {}, "unmapped": []})

    def test_python_test_files_of_every_name_shape_run(self):
        for p in ("scripts/test-thing.py", "tools/lw/test_snapshot.py", "pkg/thing_test.py"):
            with self.subTest(p):
                self.check(p, run=[p])

    def test_shell_test_files_run(self):
        self.check("scripts/test-bootstrap.sh", run=["scripts/test-bootstrap.sh"])

    def test_rust_test_turns_on_its_suite(self):
        self.check("tests/cli.rs", suites=["rust"])

    def test_go_test_turns_on_its_suite(self):
        self.check("bridge/protocol_test.go", suites=["go"])

    def test_js_test_turns_on_its_suite(self):
        self.check("web/src/plan.test.ts", suites=["web"])

    def test_a_kind_no_suite_or_workflow_runs_fails_loudly(self):
        for p in ("crates/other/tests/e2e.rs", "cmd/other/main_test.go", "site/app.spec.tsx",
                  "App/Tests/FooTests.swift", "gems/thing_spec.rb"):
            with self.subTest(p):
                self.check(p, unmapped=True)

    def test_an_allowed_file_is_reported_not_dropped(self):
        self.check("scripts/test-macos-vm.py", allowed=True)

    def test_an_allowed_folder_reports_every_test_in_it(self):
        self.check("vendor/leo-workspace/tools/test_x.py", allowed=True)
        self.check("vendor/leo-workspace/apps/a.test.ts", allowed=True)

    def test_a_vendored_test_outside_an_allowed_folder_still_routes(self):
        self.check("vendor/other/test_y.py", run=["vendor/other/test_y.py"])

    def test_non_tests_fixtures_and_deleted_files_select_nothing(self):
        for p in ("scripts/lib.py", "docs/test_plan.md", "tests/fixtures/test_data.py", "scripts/test-gone.py"):
            with self.subTest(p):
                self.check(p)

    def test_a_path_with_whitespace_fails_rather_than_splitting(self):
        self.check("scripts/a b-test.py", unmapped=True)

    def test_adding_one_test_to_a_diff_adds_exactly_it(self):
        base = ["scripts/lib.py", "tests/cli.rs"]
        before, after = self.tree.route(base), self.tree.route(base + ["pkg/thing_test.py"])
        self.assertEqual(after["run"], before["run"] + ["pkg/thing_test.py"])
        self.assertEqual(after["suites"], before["suites"])

    def test_the_cli_fails_loudly_on_an_unmapped_file(self):
        out, err = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err), \
                unittest.mock.patch.object(ctf, "CONFIG", CONFIG), \
                unittest.mock.patch("sys.stdin", io.StringIO("gems/thing_spec.rb\nscripts/test-thing.py\n")):
            code = ctf.main(["--root", str(self.tree.root)])
        self.assertEqual(code, 1)
        self.assertIn("gems/thing_spec.rb", err.getvalue())
        self.assertIn("changed_tests=scripts/test-thing.py", out.getvalue())


class RunFailsClosed(unittest.TestCase):
    def setUp(self):
        self.tree = Tree({
            "a/test_pass.py": PASS_MAIN,
            "a/test_fail.py": PASS_MAIN.replace("pass", "self.fail('red')"),
            "a/test_empty.py": "import unittest\nif __name__ == '__main__':\n    unittest.main()\n",
            "a/test_nomain.py": "import unittest\nclass T(unittest.TestCase):\n    def test_x(self): pass\n",
            "a/test-ok.sh": "exit 0\n",
            "a/test-red.sh": "exit 3\n",
        })
        self.addCleanup(self.tree._tmp.cleanup)

    def outcome(self, path):
        with contextlib.redirect_stdout(io.StringIO()):
            return ctf.run([path], self.tree.root, 1, 60)

    def test_each_outcome(self):
        for path, code in (("a/test_pass.py", 0), ("a/test_fail.py", 1), ("a/test_empty.py", 1),
                           ("a/test_nomain.py", 0), ("a/test-ok.sh", 0), ("a/test-red.sh", 1)):
            with self.subTest(path):
                self.assertEqual(self.outcome(path), code)


# cmux#75241's shape: four failing tests whose assertion messages fill more than the log group's tail, so the tail alone
# ended at "FAILED (failures=4)" naming none of them.
LONG_REDS = ("import unittest\nclass T(unittest.TestCase):\n"
             + "".join(f"    def test_red_{n}(self): self.fail('x' * 25000)\n" for n in range(4))
             + "if __name__ == '__main__':\n    unittest.main()\n")


class FailingRunNamesEachFailingTest(unittest.TestCase):
    def test_a_failing_runs_log_names_each_failing_test_before_its_summary(self):
        tree = Tree({"a/test_long_reds.py": LONG_REDS})
        self.addCleanup(tree._tmp.cleanup)
        printed = io.StringIO()
        with contextlib.redirect_stdout(printed):
            self.assertEqual(ctf.run(["a/test_long_reds.py"], tree.root, 1, 60), 1)
        log = printed.getvalue()
        summary = log.index("FAILED (failures=4)")
        for n in range(4):
            with self.subTest(n):
                named = re.search(rf"^FAIL: test_red_{n} \(", log, re.M)
                self.assertIsNotNone(named, f"test_red_{n} is not named in the log")
                self.assertLess(named.start(), summary)
        # The cut is still a cut: what the old tail printed (its last SHOWN_CHARS) named none of them.
        _, ok, out = ctf.run_one("a/test_long_reds.py", tree.root, 60)
        self.assertFalse(ok)
        self.assertGreater(len(out), ctf.SHOWN_CHARS)
        self.assertNotRegex(out[-ctf.SHOWN_CHARS:], r"(?m)^FAIL: test_red_")

    def test_output_under_the_bound_prints_whole_and_once(self):
        out = "FAIL: test_a (m.T.test_a)\nFAILED (failures=1)\n"
        self.assertEqual(ctf.shown(out), out)

    def test_each_runners_failing_test_line_is_kept(self):
        lines = ["FAIL: test_a (m.T.test_a)", "ERROR: test_b (m.T.test_b)", "FAILED tests/x_test.py::test_c - boom",
                 "--- FAIL: TestD (0.00s)", "test e::f ... FAILED"]
        shown = ctf.shown("\n".join(lines) + "\n" + "z" * 50, limit=10)
        for line in lines:
            with self.subTest(line):
                self.assertIn(line + "\n", shown)
        self.assertTrue(shown.endswith("z" * 10))


class ReplayNames(unittest.TestCase):
    def test_named_by_path_name_glob_or_discover(self):
        self.assertTrue(replay.named("scripts/test-x.py", "suite python3 scripts/test-x.py"))
        self.assertTrue(replay.named("ops/cmux/tests/test_a.py", "for t in tests/test_*.py; do"))
        self.assertTrue(replay.named("tools/lw/test_a.py", "unittest discover -s tools/lw -t tools/lw -p 'test_*.py'"))
        self.assertFalse(replay.named("scripts/test-y.py", "suite python3 scripts/test-x.py"))
        self.assertFalse(replay.named("scripts/test-x.py", "suite python3 scripts/test-x.py.bak2"))


class ThisRepository(unittest.TestCase):
    def test_cases(self):
        for changed, run, suites in THIS_REPO["cases"]:
            with self.subTest(changed):
                r = ctf.route(changed, ctf.ROOT, exists=lambda p: True)
                self.assertEqual(r["run"], sorted(run), r)
                self.assertEqual(sorted(r["suites"]), sorted(suites), r)
                self.assertEqual(r["unmapped"], [], r)

    def test_the_workflow_runs_the_changed_test_files(self):
        if not THIS_REPO["workflow"]:
            self.skipTest("no workflow named")
        text = (ctf.ROOT / THIS_REPO["workflow"]).read_text()
        for needle in THIS_REPO["needles"]:
            self.assertIn(needle, text)

    def test_every_configured_suite_regex_matches_a_tracked_test(self):
        files = ctf.tracked(ctf.ROOT)
        for kind, rx, suites in ctf.CONFIG["suites"]:
            with self.subTest(rx):
                import re
                self.assertTrue(any(ctf.kind_of(f) == kind and re.search(rx, f) for f in files), (kind, rx))


class CmuxRoutes(unittest.TestCase):
    """One changed file of each kind cmux has, alone, and where it must go."""

    def route(self, path):
        return ctf.route([path], ctf.ROOT, exists=lambda p: True)

    def test_a_linux_guard_python_test_runs_through_its_lane(self):
        r = self.route("tests/test_ci_changed_test_files.py")
        self.assertEqual(r["run"], ["tests/test_ci_changed_test_files.py"], r)
        cmd, _ = ctf.command("tests/test_ci_changed_test_files.py", ctf.ROOT)
        self.assertEqual(cmd[:4], ["python3", "scripts/ci/run_python_test_lane.py", "--lane", "linux-guard"])

    def test_a_manual_lane_python_test_runs_by_itself(self):
        # A manual entry means no workflow step runs it: its own change is the one time CI does.
        reg = ctf._registry(ctf.disk(ctf.ROOT))
        manual = sorted(p for p, e in reg.items() if e.get("lane") == "manual" and (ctf.ROOT / p).is_file())
        if not manual:
            self.skipTest("no manual entry")
        self.assertEqual(self.route(manual[0])["run"], [manual[0]])
        cmd, _ = ctf.command(manual[0], ctf.ROOT)
        self.assertNotIn("scripts/ci/run_python_test_lane.py", cmd)

    def test_a_script_style_test_runs_as_a_script_not_through_discover(self):
        # Run 47753758767: tests/test_nightly_next_delta_check.py (top-level expect() calls) passed, then discover
        # found no TestCase and exited 5 "NO TESTS RAN", failing the changed-tests check.
        import tempfile
        with tempfile.TemporaryDirectory() as d:
            root = Path(d)
            (root / "tests").mkdir()
            cases = {
                "tests/test_script.py": ("import sys\nassert 1 + 1 == 2\nprint('PASS')\n", True),
                "tests/test_pytest_style.py": ("def test_one():\n    assert True\n", False),
                "tests/test_unittest_style.py": ("import unittest\nclass T(unittest.TestCase):\n"
                                                 "    def test_a(self):\n        pass\n", False),
            }
            config = {**ctf.CONFIG, "command_hook": None}
            for path, (body, direct) in cases.items():
                (root / path).write_text(body)
                cmd, _ = ctf.command(path, root, config)
                self.assertEqual("discover" not in cmd, direct, (path, cmd))
            ok = subprocess.run(ctf.command("tests/test_script.py", root, config)[0], cwd=root,
                                capture_output=True, text=True)
            self.assertEqual(ok.returncode, 0, ok.stderr)

    def test_a_macos_lane_python_test_is_reported_with_its_reason(self):
        reg = ctf._registry(ctf.disk(ctf.ROOT))
        mac = sorted(p for p, e in reg.items() if str(e.get("lane", "")).startswith("macos"))
        if not mac:
            self.skipTest("no macOS entry")
        r = self.route(mac[0])
        self.assertIn(mac[0], r["allowed"], r)
        self.assertIn("needs macOS", r["allowed"][mac[0]])

    def test_the_replay_counts_a_manual_lane_test_as_unrun_before(self):
        reg = ctf._registry(ctf.disk(ctf.ROOT))
        read = ctf.disk(ctf.ROOT)
        manual = next((p for p, e in reg.items() if e.get("lane") == "manual"), None)
        guard = next((p for p, e in reg.items() if e.get("lane") == "linux-guard"), None)
        if manual:
            self.assertIs(ctf.CONFIG["replay_before_hook"](manual, read), False)
        if guard:
            self.assertIs(ctf.CONFIG["replay_before_hook"](guard, read), True)
        self.assertIsNone(ctf.CONFIG["replay_before_hook"]("webviews/test/a.test.ts", read))

    def test_a_python_test_outside_tests_runs_itself(self):
        files = ctf.tracked(ctf.ROOT)
        p = next(f for f in files if f.startswith("scripts/cmux-next/") and ctf.kind_of(f) == "py")
        self.assertEqual(self.route(p)["run"], [p])

    def test_a_webviews_test_is_routed_to_ci_web(self):
        files = ctf.tracked(ctf.ROOT)
        p = next(f for f in files if f.startswith("webviews/test/") and ctf.kind_of(f) == "js")
        self.assertIn(p, self.route(p)["routed"])

    def test_a_remote_daemon_go_test_is_routed_to_the_pr_pipeline(self):
        with unittest.mock.patch.object(sys, "path", [str(HERE), *sys.path]):
            import ci_steps

        path = "daemon/remote/cmd/cmuxd-remote/tmux_corpus_behavior_test.go"
        result = self.route(path)
        self.assertIn("remote-daemon-behavior", result["routed"][path])

        table = ci_steps.load()
        routed = ci_steps.route(table, [path], pr_scope=True, tier="pr")
        self.assertIn("remote-daemon-behavior", routed.get("linux", []))
        self.assertIn("remote-daemon-behavior", ci_steps.nightly_gate_steps(table, [path], ["linux"]))
        self.assertNotIn("remote-daemon-behavior", ci_steps.controller_land_gates(table, [path]))
        self.assertIn("go -C daemon/remote test -race", table.steps["remote-daemon-behavior"].run)

    def test_each_other_kind_routes_or_fails_loudly_never_drops(self):
        files = ctf.tracked(ctf.ROOT)
        samples = {kind: [] for kind in ("swift", "rust", "go", "js")}
        for path in files:
            sample = samples.get(ctf.kind_of(path))
            if sample is not None and len(sample) < 40:
                sample.append(path)
        for kind, sample in samples.items():
            with self.subTest(kind):
                self.assertTrue(sample, kind)
                r = ctf.route(sample, ctf.ROOT, exists=lambda p: True)
                handled = set(r["run"]) | set(r["routed"]) | set(r["allowed"]) | set(r["unmapped"])
                handled |= {p for ps in r["suites"].values() for p in ps}
                self.assertEqual(handled, set(sample))


def candidates_script(workflow_text: str) -> str:
    """The shell the "Look for test paths" step runs before its Python heredoc, as the runner sees it."""
    lines = workflow_text.splitlines()
    start = next(i for i, l in enumerate(lines) if l.strip() == "- name: Look for test paths in the complete diff")
    run = next(i for i in range(start, len(lines)) if lines[i].strip() == "run: |")
    body = []
    for line in lines[run + 1:]:
        if "python3 -I -" in line:
            break
        body.append(line)
    indent = min(len(l) - len(l.lstrip()) for l in body if l.strip())
    return "\n".join(l[indent:] for l in body) + "\n"


class TheDiffIsThePullRequestsOwn(unittest.TestCase):
    """The step's own shell, run on real merge commits shaped like refs/pull/N/merge (2026-12-13).

    A string needle did not hold this: cmux#79104 rewrote the step to diff_base=HEAD^2 and rewrote its needle with it,
    so for four hours every pull request routed every base-side change as its own (a 10-file pull request ran
    Swift/iOS/mobile tests, run 49096441362). GitHub's merge ref has the base as HEAD^1 and the pull request head as
    HEAD^2; only a diff against HEAD^1 is the pull request's change, with or without a base-update merge in its head.
    """

    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self._tmp.cleanup)
        self.repo = Path(self._tmp.name) / "repo"
        self.repo.mkdir()
        self.git("init", "-q", "-b", "base")
        self.commit("base0.txt")
        self.script = candidates_script((ctf.ROOT / THIS_REPO["workflow"]).read_text())

    def git(self, *args):
        env = {**os.environ, "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@t", "GIT_COMMITTER_NAME": "t",
               "GIT_COMMITTER_EMAIL": "t@t", "GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1"}
        return subprocess.run(["git", *args], cwd=self.repo, env=env, check=True, capture_output=True,
                              text=True, timeout=60).stdout.strip()

    def commit(self, path):
        (self.repo / path).parent.mkdir(parents=True, exist_ok=True)
        (self.repo / path).write_text(path)
        self.git("add", path)
        self.git("commit", "-q", "-m", path)

    def merge_ref(self, base, head):
        """refs/pull/N/merge: a merge commit whose first parent is BASE and second is HEAD."""
        self.git("checkout", "-q", "--detach", base)
        self.git("merge", "-q", "--no-ff", "--no-edit", head)
        self.assertEqual(self.git("rev-parse", "HEAD^1"), self.git("rev-parse", base))
        self.assertEqual(self.git("rev-parse", "HEAD^2"), self.git("rev-parse", head))

    def changed(self):
        temp = Path(self._tmp.name) / "runner"
        temp.mkdir(exist_ok=True)
        subprocess.run(["bash", "-c", self.script], cwd=self.repo, check=True, timeout=60,
                       env={**os.environ, "RUNNER_TEMP": str(temp), "GIT_CONFIG_GLOBAL": os.devnull})
        return sorted((temp / "changed-tests-paths").read_text().split())

    def test_a_merge_ref_after_the_base_moved_diffs_only_the_pull_requests_files(self):
        self.git("checkout", "-q", "-b", "pr")
        self.commit("tests/test_pr.py")
        self.git("checkout", "-q", "base")
        self.commit("ios/tests/test_base_only.py")
        self.merge_ref("base", "pr")
        self.assertEqual(self.changed(), ["tests/test_pr.py"])

    def test_a_merge_ref_whose_head_merged_a_base_update_diffs_only_the_pull_requests_files(self):
        self.git("checkout", "-q", "-b", "pr")
        self.commit("tests/test_pr.py")
        self.git("checkout", "-q", "base")
        self.commit("ios/tests/test_base_one.py")
        self.git("checkout", "-q", "pr")
        self.git("merge", "-q", "--no-ff", "--no-edit", "base")
        self.git("checkout", "-q", "base")
        self.commit("mobile/tests/test_base_two.py")
        self.merge_ref("base", "pr")
        self.assertEqual(self.changed(), ["tests/test_pr.py"])

    def test_a_plain_single_parent_commit_diffs_against_its_parent(self):
        self.commit("tests/test_pushed.py")
        self.assertEqual(self.changed(), ["tests/test_pushed.py"])


if __name__ == "__main__":
    unittest.main()
