#!/usr/bin/env python3
"""cmux/check_deleted_still_referenced.py refuses a change here that deletes a file cmux still names.

cmux-infra#3285 (2026-12-09, 2c02f666b) deleted cmux/scripts/ci/check_short_timeouts.py as "unreferenced" while
cmux's tests/test_short_timeout_guard.py loaded scripts/ci/check_short_timeouts.py by path; the next sync would have
deleted cmux's copy (the retired sync deleted what this tree no longer has) and broken that guard. The same holds for
a path newly listed in infra-only.txt. The check reads cmux's tree at each ref it is given (feat-cmux-next and main).

It reads this repository's own tree at HEAD too. cmux-infra#3254 deleted cmux/scripts/ci/owned_pool_rescue.py,
queue_janitor.py and starved_labels.py while cmux/scripts/ci/owned_pool_sources.py, ci_health_report.py,
python-test-lane-seconds.json and tools/cmux-names-ratchet.json here still named them. cmux CI reads this tree's
cmux/ at ci-stable (RFD 0284), so the tree must hold together on its own, and no cmux-side fix reaches these files.

Run: python3 -IB cmux/test_check_deleted_still_referenced.py -v
"""
import os
import runpy
import subprocess
import tempfile
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
C = runpy.run_path(str(HERE / "check_deleted_still_referenced.py"))
ENV = {**os.environ, "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1",
       "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@invalid", "GIT_COMMITTER_NAME": "t",
       "GIT_COMMITTER_EMAIL": "t@invalid"}


def git(repo: Path, *args: str) -> str:
    return subprocess.run(["git", "-C", str(repo), *args], check=True, capture_output=True, text=True,
                          env=ENV).stdout.strip()


def commit(repo: Path, files: dict, message: str) -> str:
    for rel, text in files.items():
        p = repo / rel
        if text is None:
            p.unlink()
            continue
        p.parent.mkdir(parents=True, exist_ok=True)
        p.write_text(text)
    git(repo, "add", "-A")
    git(repo, "commit", "-q", "--allow-empty", "-m", message)
    return git(repo, "rev-parse", "HEAD")


class DeletedStillReferenced(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        t = Path(self.tmp.name)
        self.infra, self.cmux = t / "infra", t / "cmux"
        for r in (self.infra, self.cmux):
            r.mkdir()
            git(r, "init", "-q", "-b", "x")
        self.base = commit(self.infra, {
            "cmux/scripts/ci/check_short_timeouts.py": "x\n",
            "cmux/scripts/ci/bench_aligned_starts.py": "x\n",
            "cmux/scripts/ci/allowlist_util.py": "x\n",
            "cmux/tests/test_gone.py": "x\n",
            "cmux/infra-only.txt": "# header\n",
            "cmux/run_guards.py": "x\n",
        }, "base")
        # cmux at feat-cmux-next: the test loads the script by path; its manifest names everything.
        self.feat = commit(self.cmux, {
            "tests/test_short_timeout_guard.py": 'SCRIPT = ROOT / "scripts/ci/check_short_timeouts.py"\n',
            "scripts/ci/check_short_timeouts.py": "x\n",
            "scripts/ci/bench_aligned_starts.py": "# scripts/ci/bench_aligned_starts.py: by hand\n",
            ".github/ci-infra.manifest": "scripts/ci/bench_aligned_starts.py\nscripts/ci/check_short_timeouts.py\n"
                                         "tests/test_gone.py\n",
            # the retired sync deleted a deleted test's registry entry with it.
            "tests/test-execution.d/ci.toml": '[test."tests/test_gone.py"]\n',
        }, "feat")
        git(self.cmux, "branch", "feat")
        # cmux main: a workflow imports allowlist_util by module name.
        git(self.cmux, "checkout", "-q", "--orphan", "main")
        git(self.cmux, "rm", "-rqf", ".")
        self.main = commit(self.cmux, {".github/workflows/a.yml": "run: python3 -c 'import allowlist_util'\n"}, "main")

    def tearDown(self):
        self.tmp.cleanup()

    def check(self, head: str) -> list[str]:
        return C["findings"](self.infra, self.base, head, self.cmux, [self.feat, self.main])

    def test_3285_deleting_a_script_cmux_loads_by_path_is_refused(self):
        head = commit(self.infra, {"cmux/scripts/ci/check_short_timeouts.py": None}, "delete")
        out = self.check(head)
        self.assertEqual(len(out), 1, out)
        self.assertIn("scripts/ci/check_short_timeouts.py", out[0])
        self.assertIn("tests/test_short_timeout_guard.py", out[0])

    def test_a_file_only_the_manifest_and_itself_name_may_go(self):
        head = commit(self.infra, {"cmux/scripts/ci/bench_aligned_starts.py": None,
                                   "cmux/tests/test_gone.py": None}, "delete")
        self.assertEqual(self.check(head), [])

    def test_a_module_imported_by_name_on_main_is_refused(self):
        head = commit(self.infra, {"cmux/scripts/ci/allowlist_util.py": None}, "delete")
        out = self.check(head)
        self.assertEqual(len(out), 1, out)
        self.assertIn(".github/workflows/a.yml", out[0])

    def test_a_path_newly_listed_infra_only_is_a_deletion_too(self):
        head = commit(self.infra, {"cmux/infra-only.txt": "# header\nscripts/ci/check_short_timeouts.py\n"}, "list")
        out = self.check(head)
        self.assertEqual(len(out), 1, out)

    def test_files_outside_the_copy_are_not_judged(self):
        head = commit(self.infra, {"cmux/run_guards.py": None}, "delete")
        self.assertEqual(self.check(head), [])

    def test_3254_a_path_this_tree_still_names_is_refused(self):
        # owned_pool_sources.py named scripts/ci/owned_pool_rescue.py after #3254 deleted it; cmux names nothing.
        commit(self.infra, {"cmux/scripts/ci/owned_pool_rescue.py": "x\n",
                            "cmux/scripts/ci/owned_pool_sources.py": 'RESCUE = "scripts/ci/owned_pool_rescue.py"\n',
                            "tools/ratchet.json": '{"cmux/scripts/ci/owned_pool_rescue.py": 2}\n',
                            "tools/fixture.py": 'FILES = ["scripts/ci/owned_pool_rescue.py"]  # a cmux PR\'s paths\n'},
               "add")
        self.base = git(self.infra, "rev-parse", "HEAD")
        head = commit(self.infra, {"cmux/scripts/ci/owned_pool_rescue.py": None}, "delete")
        out = self.check(head)
        self.assertEqual(len(out), 1, out)
        self.assertIn("this tree still names it", out[0])
        self.assertIn("cmux/scripts/ci/owned_pool_sources.py", out[0])
        self.assertIn("tools/ratchet.json", out[0])
        # tools/ names cmux paths as data (a cmux PR's file list), not this tree's file.
        self.assertNotIn("tools/fixture.py", out[0])

    def test_a_module_this_tree_imports_by_name_is_refused(self):
        commit(self.infra, {"cmux/scripts/ci/queue_janitor.py": "x\n",
                            "cmux/scripts/ci/ci_health_report.py": "from queue_janitor import parse_time\n"}, "add")
        self.base = git(self.infra, "rev-parse", "HEAD")
        head = commit(self.infra, {"cmux/scripts/ci/queue_janitor.py": None}, "delete")
        out = self.check(head)
        self.assertEqual(len(out), 1, out)
        self.assertIn("cmux/scripts/ci/ci_health_report.py", out[0])

    def test_a_line_marked_as_naming_another_tree_does_not_count(self):
        # owned_pool_sources.py reads cmux main's own rescue with `git show`, not this tree's copy.
        commit(self.infra, {"cmux/scripts/ci/owned_pool_rescue.py": "x\n",
                            "cmux/scripts/ci/owned_pool_sources.py":
                                'RESCUE = "scripts/ci/owned_pool_rescue.py"  # deleted-ref-ok: cmux main\'s copy\n'},
               "add")
        self.base = git(self.infra, "rev-parse", "HEAD")
        head = commit(self.infra, {"cmux/scripts/ci/owned_pool_rescue.py": None}, "delete")
        self.assertEqual(self.check(head), [])

    def test_cmux_copy_of_a_marked_line_does_not_count(self):
        # cmux's synced copy of owned_pool_sources.py carries the same marked line as this tree's (cmux#78543 bump).
        git(self.cmux, "checkout", "-q", "feat")
        commit(self.cmux, {"scripts/ci/owned_pool_sources.py":
                           'RESCUE = "scripts/ci/check_short_timeouts.py"  # deleted-ref-ok: cmux main\'s copy\n'},
               "marked")
        commit(self.cmux, {"tests/test_short_timeout_guard.py": None}, "drop loader")
        self.feat = git(self.cmux, "rev-parse", "HEAD")
        head = commit(self.infra, {"cmux/scripts/ci/check_short_timeouts.py": None}, "delete")
        self.assertEqual(self.check(head), [])

    def test_the_guard_list_naming_an_infra_only_test_does_not_count(self):
        # tests/fixtures/ci_infra_guards.txt is this tree's guard run list; it names infra-only tests on purpose.
        git(self.cmux, "checkout", "-q", "feat")
        commit(self.cmux, {"tests/fixtures/ci_infra_guards.txt": "tests/test_gone.py\n"}, "guards")
        self.feat = git(self.cmux, "rev-parse", "HEAD")
        head = commit(self.infra, {"cmux/infra-only.txt": "# header\ntests/test_gone.py\n"}, "list")
        self.assertEqual(self.check(head), [])

    def test_an_unmarked_line_in_the_same_cmux_file_still_counts(self):
        git(self.cmux, "checkout", "-q", "feat")
        commit(self.cmux, {"scripts/ci/owned_pool_sources.py":
                           'A = "scripts/ci/check_short_timeouts.py"  # deleted-ref-ok: main\'s copy\n'
                           'B = "scripts/ci/check_short_timeouts.py"\n'}, "mixed")
        self.feat = git(self.cmux, "rev-parse", "HEAD")
        head = commit(self.infra, {"cmux/scripts/ci/check_short_timeouts.py": None}, "delete")
        out = self.check(head)
        self.assertEqual(len(out), 1, out)
        self.assertIn("scripts/ci/owned_pool_sources.py", out[0])

    def test_2967_a_cmux_copy_the_sync_rewrites_is_judged_on_this_tree(self):
        # cmux's stale copy of a synced file names the deleted path; this change's copy no longer does.
        commit(self.infra, {"cmux/scripts/ci/workflow_guard_groups.py": "x\n"}, "add")
        self.base = git(self.infra, "rev-parse", "HEAD")
        git(self.cmux, "checkout", "-q", "feat")
        commit(self.cmux, {"tests/test_short_timeout_guard.py": None,
                           "scripts/ci/workflow_guard_groups.py": '"scripts/ci/check_short_timeouts.py"\n'}, "stale")
        self.feat = git(self.cmux, "rev-parse", "HEAD")
        head = commit(self.infra, {"cmux/scripts/ci/check_short_timeouts.py": None}, "delete")
        self.assertEqual(self.check(head), [])
        # This tree's own copy still naming it is refused by the own-tree half.
        head = commit(self.infra, {"cmux/scripts/ci/workflow_guard_groups.py": '"scripts/ci/check_short_timeouts.py"\n'},
                      "still names")
        out = self.check(head)
        self.assertEqual(len(out), 1, out)
        self.assertIn("this tree still names it", out[0])

    def test_cli_exits_1_and_names_the_path(self):
        head = commit(self.infra, {"cmux/scripts/ci/check_short_timeouts.py": None}, "delete")
        p = subprocess.run(["python3", "-IB", str(HERE / "check_deleted_still_referenced.py"), "--infra",
                            str(self.infra), "--base", self.base, "--head", head, "--cmux", str(self.cmux),
                            "--cmux-rev", self.feat, "--cmux-rev", self.main], capture_output=True, text=True, env=ENV, stdin=subprocess.DEVNULL, timeout=300)
        self.assertEqual(p.returncode, 1, p.stdout + p.stderr)
        self.assertIn("scripts/ci/check_short_timeouts.py", p.stdout)


if __name__ == "__main__":
    unittest.main()
