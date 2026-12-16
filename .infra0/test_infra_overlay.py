#!/usr/bin/env python3
"""publish_stable.py builds the branch tree from cmux-infra's stable; infra_overlay.py lays it into a cmux checkout
untracked and excluded; advance_stable.py moves only forward."""
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import advance_stable  # noqa: E402
import infra_overlay  # noqa: E402
import publish_stable  # noqa: E402
import public_scan  # noqa: E402

ENV = {"GIT_AUTHOR_NAME": "a", "GIT_AUTHOR_EMAIL": "a@b.co", "GIT_COMMITTER_NAME": "a", "GIT_COMMITTER_EMAIL": "a@b.co"}


def git(d, *a):
    subprocess.run(["git", "-C", str(d), *a], check=True, capture_output=True, env={**os.environ, **ENV})


class Flow(unittest.TestCase):
    def setUp(self):
        self.t = Path(tempfile.mkdtemp())
        self.addCleanup(lambda: __import__("shutil").rmtree(self.t, ignore_errors=True))
        self.infra, self.cmux = self.t / "infra", self.t / "cmux"
        for rel, body in {"cmux/scripts/ci/a.sh": "echo a", "cmux/tests/test_x.py": "x", "cmux/tests/test_only.py": "o",
                          "cmux/infra_overlay.py": "# reader\n", "cmux/infra-only.txt": "tests/test_only.py\n",
                          "cmux/scripts/ci/__pycache__/z.pyc": "z"}.items():
            (self.infra / rel).parent.mkdir(parents=True, exist_ok=True)
            (self.infra / rel).write_text(body)
        subprocess.run(["git", "init", "-q", str(self.infra)], check=True)
        git(self.infra, "add", "-A")
        git(self.infra, "commit", "-qm", "i")
        (self.cmux / "tests").mkdir(parents=True)
        (self.cmux / "tests" / "own.py").write_text("own")
        subprocess.run(["git", "init", "-q", str(self.cmux)], check=True)
        git(self.cmux, "add", "-A")
        git(self.cmux, "commit", "-qm", "c")

    def branch_checkout(self):
        sha = publish_stable.git(self.infra, "rev-parse", "HEAD")
        tree = publish_stable.build_tree(self.infra, sha)
        out = self.t / "branch"
        out.mkdir()
        subprocess.run(f"git -C '{self.infra}' archive {tree} | tar -x -C '{out}'", shell=True, check=True)
        return out, sha

    def test_tree_has_files_reader_and_marker_only(self):
        out, sha = self.branch_checkout()
        names = sorted(str(p.relative_to(out)) for p in out.rglob("*") if p.is_file())
        self.assertEqual(names, [".cmux-infra-sha", "scripts/ci/a.sh", "scripts/ci/infra_overlay.py", "tests/test_x.py"])
        self.assertEqual((out / ".cmux-infra-sha").read_text().strip(), sha)

    def test_overlay_lands_clean_and_saves_last(self):
        out, sha = self.branch_checkout()
        with mock.patch.object(infra_overlay, "CACHE", self.t / "cache"):
            self.assertEqual(infra_overlay.main(["--src", str(out), "--dest", str(self.cmux)]), 0)
            self.assertTrue((self.t / "cache" / "last" / "scripts/ci/a.sh").exists())
        self.assertEqual((self.cmux / "scripts/ci/a.sh").read_text(), "echo a")
        self.assertEqual((self.cmux / ".cmux-infra-sha").read_text().strip(), sha)
        st = subprocess.run(["git", "-C", str(self.cmux), "status", "--porcelain"], capture_output=True, text=True)
        self.assertEqual(st.stdout, "", "overlaid files are excluded: the tree stays clean")

    def test_matching_marker_reuses_destination_and_last_good_copy(self):
        out, _ = self.branch_checkout()
        with mock.patch.object(infra_overlay, "CACHE", self.t / "cache"):
            self.assertEqual(infra_overlay.main(["--src", str(out), "--dest", str(self.cmux)]), 0)
            with mock.patch.object(infra_overlay, "overlay", side_effect=AssertionError("copied twice")), \
                    mock.patch.object(infra_overlay.shutil, "copytree", side_effect=AssertionError("saved twice")):
                self.assertEqual(infra_overlay.main(["--src", str(out), "--dest", str(self.cmux)]), 0)
        self.assertEqual((self.cmux / "scripts/ci/a.sh").read_text(), "echo a")

    def test_not_a_branch_checkout_exits_2(self):
        self.assertEqual(infra_overlay.main(["--src", str(self.t), "--dest", str(self.cmux)]), 2)


class Scan(unittest.TestCase):
    def test_a_leak_in_a_published_file_is_named_and_one_in_infra_only_is_not(self):
        t = Path(tempfile.mkdtemp())
        self.addCleanup(lambda: __import__("shutil").rmtree(t, ignore_errors=True))
        for rel, body in {"cmux/scripts/ci/a.sh": "ok\nsee deeplink/agent?session=abc123\n", "cmux/tests/t.py": "x",
                          "cmux/infra-only.txt": "tests/t.py\n", "tools/public_body_guard.py": GUARD,
                          "vendor/leo-workspace/machines/fleet-registry.json": "{}"}.items():
            (t / rel).parent.mkdir(parents=True, exist_ok=True)
            (t / rel).write_text(body)
        subprocess.run(["git", "init", "-q", str(t)], check=True)
        git(t, "add", "-A")
        git(t, "commit", "-qm", "i")
        sha = publish_stable.git(t, "rev-parse", "HEAD")
        found = public_scan.hits(t, sha)
        self.assertEqual([h.split(":")[0:2] for h in found], [["scripts/ci/a.sh", "2"]])


GUARD = '''
from pathlib import Path
def names(p=None): return ["cmux34"]
def leaks(line, env=None, hosts=None):
    return ["a readable agent link"] if "deeplink/agent?" in line else []
'''


class Advance(unittest.TestCase):
    def test_unproven_ancestry_fails_instead_of_reporting_a_newer_winner(self):
        for response in ((503, {}), (403, {}), (200, {}), (200, {"status": "diverged"})):
            with self.subTest(response=response), mock.patch.object(
                advance_stable, "api", side_effect=[(200, {"object": {"sha": "a"}}), response]
            ) as api:
                self.assertEqual(advance_stable.main(["--sha", "b"]), 1)
                self.assertEqual(api.call_args_list, [
                    mock.call("GET", "git/ref/heads/stable"),
                    mock.call("GET", "compare/a...b"),
                ])

    def test_ref_read_error_never_enters_the_create_path(self):
        for flag in ("--sha", "--rollback"):
            with self.subTest(flag=flag), mock.patch.object(
                advance_stable, "api", return_value=(503, {})
            ) as api:
                self.assertEqual(advance_stable.main([flag, "b"]), 1)
                api.assert_called_once_with("GET", "git/ref/heads/stable")

    def run_publisher(self, *, present=True, passed=True, patch_status=200):
        def respond(method, path, body=None):
            if path == "git/ref/heads/stable":
                return (200, {"object": {"sha": "a"}}) if present else (404, {})
            if path == "compare/a...b":
                return 200, {"status": "ahead"}
            if path == "actions/workflows/cmux-guards.yml/runs?head_sha=b&event=push&per_page=20":
                run = {"head_sha": "b", "status": "completed", "conclusion": "success"}
                return 200, {"workflow_runs": [run] if passed else []}
            if method == "PATCH":
                return patch_status, {}
            if method == "POST":
                return 201, {}
            self.fail((method, path))

        with mock.patch.object(advance_stable, "api", side_effect=respond) as api:
            rc = advance_stable.main(["--sha", "b"])
            return rc, api.call_args_list

    def test_successful_advance_reads_the_ref_once_and_checks_the_push(self):
        rc, calls = self.run_publisher()
        self.assertEqual(rc, 0)
        self.assertEqual(calls, [
            mock.call("GET", "git/ref/heads/stable"),
            mock.call("GET", "compare/a...b"),
            mock.call("GET", "actions/workflows/cmux-guards.yml/runs?head_sha=b&event=push&per_page=20"),
            mock.call("PATCH", "git/refs/heads/stable", {"sha": "b", "force": False}),
        ])

    def test_ref_moved_during_checks_never_retries_with_force(self):
        rc, calls = self.run_publisher(patch_status=422)
        self.assertEqual(rc, 1)
        self.assertEqual([call for call in calls if call.args[0] != "GET"], [
            mock.call("PATCH", "git/refs/heads/stable", {"sha": "b", "force": False}),
        ])

    def test_absent_ref_is_created_only_after_guard_success(self):
        rc, calls = self.run_publisher(present=False, passed=False)
        self.assertEqual(rc, 1)
        self.assertTrue(all(call.args[0] == "GET" for call in calls))
        rc, calls = self.run_publisher(present=False)
        self.assertEqual(rc, 0)
        self.assertEqual(calls[-1], mock.call("POST", "git/refs", {"ref": "refs/heads/stable", "sha": "b"}))

    def run_main(self, argv, cur, ahead, passed):
        with mock.patch.object(advance_stable, "current", return_value=cur), \
             mock.patch.object(advance_stable, "is_ahead", return_value=ahead), \
             mock.patch.object(advance_stable, "guards_passed", return_value=passed), \
             mock.patch.object(advance_stable, "move", return_value=0) as mv:
            return advance_stable.main(argv), mv

    def test_green_ahead_moves(self):
        rc, mv = self.run_main(["--sha", "b"], "a", True, True)
        self.assertEqual((rc, mv.call_args.kwargs), (0, {"force": False}))

    def test_red_stays(self):
        rc, mv = self.run_main(["--sha", "b"], "a", True, False)
        self.assertEqual(rc, 1)
        mv.assert_not_called()

    def test_already_included_never_moves_back(self):
        for cur in ("b", "c"):
            with self.subTest(cur=cur), mock.patch.object(advance_stable, "api", side_effect=[
                (200, {"object": {"sha": cur}}), (200, {"status": "behind"}),
            ]) as api:
                self.assertEqual(advance_stable.main(["--sha", "b"]), 0)
                self.assertEqual(api.call_count, 1 if cur == "b" else 2)

    def test_rollback_forces(self):
        rc, mv = self.run_main(["--rollback", "a"], "b", False, False)
        self.assertEqual(mv.call_args.kwargs, {"force": True})


if __name__ == "__main__":
    unittest.main()
