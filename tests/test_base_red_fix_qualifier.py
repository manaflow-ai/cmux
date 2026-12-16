#!/usr/bin/env python3
"""scripts/ci/base_red_fix_qualifier.py: which pull requests the base-red fix approval may approve.

The three fixtures are the files of the base-red fixes Leo merged by hand on 2026-12-04 ("i merged those 3 /
hoenstly those i think could/should be auto merged too"): cmux#74263 (a ratchet list and its floor), #74286 (two
Mac package tests and a one-line retention change) and #74247 (a bash 3.2 empty-array guard in a measure script
and a workflow). Each must qualify; a feature change, a security or CLA path, a skipped test, a trust line in a
workflow, a fork, a pull request that never claims a base red, or a red head must not.
"""
from __future__ import annotations

import json
import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))
import base_red_fix_qualifier as q  # noqa: E402

FIXTURES = ROOT / "tests" / "fixtures" / "base_red_fix_qualifier"


def files(n: int) -> list[dict]:
    return json.loads((FIXTURES / f"files-{n}.json").read_text(encoding="utf-8"))


def pr(n: int = 1, title: str = "fix the base red", body: str = "", base: str = "feat-cmux-next", fork: bool = False,
       draft: bool = False) -> dict:
    repo = {"full_name": "manaflow-ai/cmux"}
    return {"number": n, "state": "open", "title": title, "body": body, "draft": draft,
            "base": {"ref": base, "repo": repo},
            "head": {"sha": "h" * 40, "repo": {"full_name": "someone/cmux"} if fork else repo}}


def f(path: str, patch: str = "@@ -1 +1 @@\n-a\n+b", status: str = "modified", add: int = 1, rm: int = 1) -> dict:
    return {"filename": path, "status": status, "additions": add, "deletions": rm, "patch": patch}


GREEN = [{"name": "Swift packages on Linux / Swift targets on Linux (ratchet)", "conclusion": "success"},
         {"name": "fast gates", "conclusion": "success"}, {"name": "macos", "conclusion": "skipped"}]
BASE_RED = {"Swift targets on Linux (ratchet)": "https://example/run/1"}


class TodaysFixes(unittest.TestCase):
    def test_the_three_hand_merged_fixes_qualify(self):
        cases = {
            74263: ("swift-linux-targets: drop the 30 rows", "takes the unowned base red **Swift targets on Linux**"),
            74286: ("tests: fix base-red ControlsAtTop and HostBrowserSignInFlow handoff Mac tests", ""),
            74247: ("measure bash 3.2 arrays: guard the empty-array expansions (fast gates base red)",
                    "Base-red-sig: bare expansion(s)\nBase-red-job: fast gates"),
        }
        for n, (title, body) in cases.items():
            with self.subTest(pr=n):
                self.assertEqual(q.scope_reasons(files(n)), [])
                base_red = {**BASE_RED, "fast gates": "https://example/run/2"}
                v = q.judge(pr(n, title, body), files(n), GREEN, base_red)
                self.assertTrue(v.qualifies, v.reasons)
                self.assertTrue(v.in_scope)

    def test_a_base_red_the_head_does_not_run_is_listed_not_run(self):
        v = q.judge(pr(74286, "fix base-red Mac tests"), files(74286), GREEN, {"Mac package tests": "u"})
        self.assertTrue(v.qualifies, v.reasons)
        self.assertEqual(v.fixed_jobs, ["Mac package tests (not run on the head)"])


class Refusals(unittest.TestCase):
    def judge(self, changed, **kw):
        return q.judge(pr(**kw), changed, GREEN, BASE_RED)

    def test_a_feature_change_does_not_qualify(self):
        v = self.judge([f("ios/Sources/Workspaces/WorkspaceList.swift"), f("ios/Tests/WorkspaceListTests.swift")])
        self.assertFalse(v.qualifies)
        self.assertFalse(v.in_scope)
        self.assertIn("not a test, CI script or ratchet list", v.reasons[0])

    def test_no_claim_no_approval(self):
        v = self.judge([f("tests/test_x.py")], title="tests: tidy", body="")
        self.assertFalse(v.qualifies)

    def test_fork_draft_and_other_bases(self):
        for kw in ({"fork": True}, {"draft": True}, {"base": "nightly-next"}):
            with self.subTest(**kw):
                self.assertFalse(self.judge([f("tests/test_x.py")], **kw).qualifies)

    def test_security_cla_and_self_paths(self):
        for path in ("tests/test_supplychain_security.py", "scripts/ci/cla_check.py", ".github/CODEOWNERS",
                     "scripts/ci/secret_scan_baseline.txt", ".github/actions/setup/action.yml",
                     "scripts/ci/base_red_fix_qualifier.py", ".github/workflows/base-red-fix-approve.yml"):
            with self.subTest(path=path):
                self.assertFalse(self.judge([f(path)]).qualifies)

    def test_skips_and_deleted_tests_wave_a_red_off(self):
        for changed in ([f("Tests/FooTests.swift", "@@\n+    throw XCTSkip(\"flaky\")")],
                        [f("tests/test_foo.py", "@@\n+@pytest.mark.skip(reason='red')")],
                        [f("web/src/a.test.ts", "@@\n+it.skip('x', () => {})")],
                        [f("tests/test_foo.py", "@@\n-def test_a(): pass", status="removed")]):
            with self.subTest(changed=changed[0]["patch"]):
                self.assertFalse(self.judge(changed).qualifies)

    def test_workflow_trust_lines(self):
        for line in ("+permissions: write-all", "+    runs-on: ubuntu-latest", "+      continue-on-error: true",
                     "+      - uses: evil/action@v1", "+      env: {T: ${{ secrets.KEY }}}", "+        run: make || true",
                     "+    if: false"):
            with self.subTest(line=line):
                self.assertFalse(self.judge([f(".github/workflows/ci-macos.yml", f"@@\n-x\n{line}")]).qualifies)
        self.assertFalse(self.judge([f(".github/workflows/release-app.yml")]).qualifies)

    def test_size_caps(self):
        many = [f(f"tests/test_{i}.py") for i in range(q.MAX_FILES + 1)]
        self.assertFalse(self.judge(many).qualifies)
        self.assertFalse(self.judge([f("tests/test_big.py", add=q.MAX_LINES, rm=1)]).qualifies)

    def test_red_or_running_head_and_green_base(self):
        changed = [f("tests/test_x.py")]
        red = GREEN + [{"name": "lint", "conclusion": "failure"}]
        self.assertFalse(q.judge(pr(), changed, red, BASE_RED).qualifies)
        running = GREEN + [{"name": "lint", "conclusion": None}]
        v = q.judge(pr(), changed, running, BASE_RED)
        self.assertFalse(v.qualifies)
        self.assertTrue(v.in_scope)  # waits for CI; an earlier approval is not retracted for this
        self.assertFalse(q.judge(pr(), changed, GREEN, {}).qualifies)

    def test_an_app_approved_pull_request_that_leaves_scope_is_marked_for_retraction(self):
        labeled = {**pr(), "labels": [{"name": q.LABEL}]}
        v = q.judge(labeled, [f("ios/Sources/App.swift")], GREEN, BASE_RED)
        self.assertEqual((v.qualifies, v.in_scope, v.labeled), (False, False, True))

    def test_base_workflow_names_come_from_the_base_files(self):
        import tempfile
        with tempfile.TemporaryDirectory() as d:
            (Path(d) / "cmux-next-fast-gates.yml").write_text("name: cmux-next fast gates\nrun-name: x\n", encoding="utf-8")
            (Path(d) / "noname.yml").write_text("on: push\n", encoding="utf-8")
            self.assertEqual(q.workflow_names(d), {"cmux-next fast gates": ".github/workflows/cmux-next-fast-gates.yml"})

    def test_named_job_must_be_a_base_red_the_head_passed(self):
        v = q.judge(pr(body="Base-red-job: rust workspaces"), [f("tests/test_x.py")], GREEN, BASE_RED)
        self.assertFalse(v.qualifies)


class ConditionalReads(unittest.TestCase):
    """A pass every 15 minutes re-read unchanged resources on the shared GITHUB_TOKEN hour. Answers that never
    change are kept in QUALIFIER_ETAG_DIR between passes; changing ones are read plainly."""

    def passes(self, paths: list[str], n: int, fake) -> list[list[str]]:
        """Run `n` passes reading `paths` against `fake` with a kept store; return each gh argv."""
        import os
        import tempfile
        calls: list[list[str]] = []

        def recording(argv, **kw):
            calls.append(list(argv))
            return fake(argv, **kw)

        real, old = q.subprocess.run, os.environ.get("QUALIFIER_ETAG_DIR")
        with tempfile.TemporaryDirectory() as store:
            os.environ["QUALIFIER_ETAG_DIR"] = store
            q.subprocess.run = recording
            try:
                for _ in range(n):
                    q._CACHE.clear()
                    for p in paths:
                        q.gh_api(p, 0)
            finally:
                q.subprocess.run = real
                q._CACHE.clear()
                if old is None:
                    os.environ.pop("QUALIFIER_ETAG_DIR", None)
                else:
                    os.environ["QUALIFIER_ETAG_DIR"] = old
        return calls

    def test_a_changing_resource_is_read_plainly_and_nothing_of_it_is_kept(self):
        """An ETag never comes back 304 for another job's token: each job's GITHUB_TOKEN gets its own ETag for the
        same unchanged resource, and another job's ETag is answered 200 (probe run 49189523731, a pull request and
        a check-run page: same token 304, next job's token 200 with a different ETag). Every judge pass since the
        ETags were kept read not_modified=0. So a pull request, file list or check-run page is asked plainly and
        no body or ETag of it is kept between passes."""
        import os
        import subprocess
        import tempfile
        calls: list[list[str]] = []

        def fake(argv, **_):
            calls.append(list(argv))
            if any(a.startswith("If-None-Match:") for a in argv):
                return subprocess.CompletedProcess(argv, 1, 'HTTP/2.0 304 Not Modified\r\nEtag: W/"e1"\r\n\r\n', "")
            return subprocess.CompletedProcess(argv, 0, 'HTTP/2.0 200 OK\r\nEtag: W/"e1"\r\n\r\n{"n": 7}', "")

        real, old = q.subprocess.run, os.environ.get("QUALIFIER_ETAG_DIR")
        with tempfile.TemporaryDirectory() as store:
            os.environ["QUALIFIER_ETAG_DIR"] = store
            q.subprocess.run = fake
            try:
                for _ in range(2):
                    q._CACHE.clear()
                    self.assertEqual(q.gh_api("repos/o/r/pulls/1", 0), {"n": 7})
                kept = sorted(p.name for p in Path(store).iterdir())
            finally:
                q.subprocess.run = real
                q._CACHE.clear()
                if old is None:
                    os.environ.pop("QUALIFIER_ETAG_DIR", None)
                else:
                    os.environ["QUALIFIER_ETAG_DIR"] = old
        self.assertEqual(len(calls), 2)
        self.assertFalse(any(a.startswith("If-None-Match:") for c in calls for a in c), calls)
        self.assertEqual(kept, [])

    def test_a_compare_of_two_commits_is_read_once_ever(self):
        """compare/A...B between two full shas never changes, yet each pass re-asked it (62 of run 49157430878's
        330 logged reads). A kept answer is used with no request at all."""
        import subprocess

        def fake(argv, **_):
            if any(a.startswith("If-None-Match:") for a in argv):
                return subprocess.CompletedProcess(argv, 1, 'HTTP/2.0 304 Not Modified\r\nEtag: W/"c"\r\n\r\n', "")
            return subprocess.CompletedProcess(argv, 0, 'HTTP/2.0 200 OK\r\nEtag: W/"c"\r\n\r\n{"status": "ahead"}', "")

        a, b = "a" * 40, "b" * 40
        calls = self.passes([f"repos/o/r/compare/{a}...{b}?per_page=1"], 3, fake)
        self.assertEqual(len(calls), 1, calls)

    def test_a_pass_reports_charged_and_kept_reads(self):
        """The pass says how many reads the hour was charged and how many it answered from the kept store."""
        import contextlib
        import io
        import subprocess

        def fake(argv, **_):
            if any(a.startswith("If-None-Match:") for a in argv):
                return subprocess.CompletedProcess(argv, 1, 'HTTP/2.0 304 Not Modified\r\nEtag: W/"e"\r\n\r\n', "")
            return subprocess.CompletedProcess(argv, 0, 'HTTP/2.0 200 OK\r\nEtag: W/"e"\r\n\r\n{"n": 1}', "")

        q.READS.clear()
        self.passes(["repos/o/r/pulls/1", "repos/o/r/pulls/2"], 2, fake)
        err = io.StringIO()
        with contextlib.redirect_stderr(err):
            q.report_reads()
        self.assertIn("reads: charged=4 kept=0", err.getvalue())

    def test_a_pull_requests_files_are_read_once_per_head(self):
        """Every pass re-read each candidate's file list (52 of run 49176584180's 294 charged reads) though most
        heads had not moved, and no ETag kept from an earlier job's token ever came back 304 (not_modified=0).
        The files of one head commit on one base commit never change, so they are read again only when the head
        (or the base) moves."""
        import os
        import subprocess
        import tempfile
        head = {"sha": "a" * 40}
        calls: list[str] = []

        def fake(argv, **_):
            path = argv[-1]
            calls.append(path)
            if "/files" in path:
                body = json.dumps([f("tests/test_x.py")])
            elif "/check-runs" in path:
                body = json.dumps({"check_runs": [{"name": "fast gates", "conclusion": None}]})
            else:
                body = json.dumps({**pr(1), "head": {"sha": head["sha"], "repo": {"full_name": "manaflow-ai/cmux"}},
                                   "base": {"ref": "main", "sha": "c" * 40, "repo": {"full_name": "manaflow-ai/cmux"}}})
            return subprocess.CompletedProcess(argv, 0, f"HTTP/2.0 200 OK\r\n\r\n{body}", "")

        real, old = q.subprocess.run, os.environ.get("QUALIFIER_ETAG_DIR")
        with tempfile.TemporaryDirectory() as store:
            os.environ["QUALIFIER_ETAG_DIR"] = store
            q.subprocess.run = fake
            try:
                for sha in ("a" * 40, "a" * 40, "a" * 40, "b" * 40, "b" * 40):
                    head["sha"] = sha
                    q._CACHE.clear()
                    v = q.judge_pr("manaflow-ai/cmux", 1, None, 0)
                    self.assertEqual(v.head_sha, sha)
                    self.assertTrue(v.in_scope, v.reasons)
            finally:
                q.subprocess.run = real
                q._CACHE.clear()
                if old is None:
                    os.environ.pop("QUALIFIER_ETAG_DIR", None)
                else:
                    os.environ["QUALIFIER_ETAG_DIR"] = old
        self.assertEqual(sum("/files" in c for c in calls), 2, calls)
        self.assertEqual(sum(c.endswith("/pulls/1") for c in calls), 5, calls)

    def test_a_head_not_finished_green_is_read_only_to_its_first_pending_or_red_page(self):
        """A head that is running or red cannot qualify, so the pass needs one pending or red check, not all of
        them. Every page was read anyway: run 49607048049 made 73 check-runs reads of its 157 calls, on heads of
        206 to 2,021 latest check runs whose first page already showed a pending or red one."""
        import os
        import subprocess
        import tempfile
        calls: list[str] = []

        def fake(argv, **_):
            path = argv[-1]
            calls.append(path)
            if "/files" in path:
                body = json.dumps([f("tests/test_x.py")])
            elif "/check-runs" in path:
                first = "page=1&" in path
                body = json.dumps({"check_runs": [{"name": f"job {i}", "conclusion": None if first and i == 7
                                                   else "success"} for i in range(100)]})
            else:
                body = json.dumps({**pr(1), "head": {"sha": "a" * 40, "repo": {"full_name": "manaflow-ai/cmux"}},
                                   "base": {"ref": "main", "sha": "c" * 40, "repo": {"full_name": "manaflow-ai/cmux"}}})
            return subprocess.CompletedProcess(argv, 0, f"HTTP/2.0 200 OK\r\n\r\n{body}", "")

        real, old = q.subprocess.run, os.environ.get("QUALIFIER_ETAG_DIR")
        with tempfile.TemporaryDirectory() as store:
            os.environ["QUALIFIER_ETAG_DIR"] = store
            q.subprocess.run = fake
            try:
                q._CACHE.clear()
                v = q.judge_pr("manaflow-ai/cmux", 1, None, 0)
            finally:
                q.subprocess.run = real
                q._CACHE.clear()
                if old is None:
                    os.environ.pop("QUALIFIER_ETAG_DIR", None)
                else:
                    os.environ["QUALIFIER_ETAG_DIR"] = old
        self.assertTrue(v.in_scope, v.reasons)
        self.assertFalse(v.qualifies, v.reasons)
        self.assertEqual(sum("/check-runs" in c and "filter=latest" in c for c in calls), 1, calls)

    def _check_passes(self, counts: list[int]) -> list[list[str]]:
        """One head_check_runs pass per entry of `counts` over a finished green head of 205 latest check runs;
        each entry is the head's count of all its check runs (reruns included) during that pass. Returns each
        pass's check-runs requests."""
        import os
        import subprocess
        import tempfile
        passes: list[list[str]] = []
        total = {"all": 0}

        def fake(argv, **_):
            path = argv[-1]
            passes[-1].append(path)
            if "filter=all" in path:
                body = {"total_count": total["all"], "check_runs": [{"name": "job 0", "conclusion": "success"}]}
            else:
                page = int(path.split("&page=")[1].split("&")[0])
                body = {"total_count": 205, "check_runs": [{"name": f"job {page}-{i}", "conclusion": "success",
                                                            "check_suite": {"id": page}}
                                                           for i in range(100 if page < 3 else 5)]}
            return subprocess.CompletedProcess(argv, 0, f"HTTP/2.0 200 OK\r\n\r\n{json.dumps(body)}", "")

        real, old = q.subprocess.run, os.environ.get("QUALIFIER_ETAG_DIR")
        with tempfile.TemporaryDirectory() as store:
            os.environ["QUALIFIER_ETAG_DIR"] = store
            q.subprocess.run = fake
            try:
                for n in counts:
                    total["all"] = n
                    passes.append([])
                    q._CACHE.clear()
                    got = q.head_check_runs(lambda p: q.gh_api(p, 0), "manaflow-ai/cmux", "a" * 40)
                    self.assertEqual(len(got), 205)
                    self.assertTrue(all(c["conclusion"] == "success" for c in got))
            finally:
                q.subprocess.run = real
                q._CACHE.clear()
                if old is None:
                    os.environ.pop("QUALIFIER_ETAG_DIR", None)
                else:
                    os.environ["QUALIFIER_ETAG_DIR"] = old
        return passes

    def test_an_unchanged_green_head_is_not_read_again(self):
        """Each pass, every 15 minutes, re-read all the check runs of heads it had already judged finished green,
        and most heads stay unchanged for days: run 49607048049 made 73 check-runs reads of its 157 calls, on
        heads of up to 1,378 latest check runs. An ETag cannot save it (each job's token gets its own ETag; see
        above). A green head's check runs are kept under its sha, with the count of all its check runs: a rerun
        or a new check adds a run, so one one-item read says whether anything changed."""
        passes = self._check_passes([230, 230, 230])
        self.assertLessEqual(len(passes[1]), 1, passes[1])
        self.assertLessEqual(len(passes[2]), 1, passes[2])

    def test_a_rerun_on_a_kept_green_head_reads_it_again(self):
        """A rerun or a new check adds a check run, so the head is read again in full."""
        passes = self._check_passes([230, 231])
        self.assertGreaterEqual(sum("filter=latest" in p for p in passes[1]), 3, passes[1])

    def _judge_three(self, graphql_ok: bool) -> tuple[list[str], list[dict]]:
        import contextlib
        import io
        import os
        import subprocess
        calls: list[str] = []

        def node(n: int) -> dict:
            return {"number": n, "state": "OPEN", "title": "fix the base red", "body": "", "isDraft": False,
                    "headRefOid": str(n) * 40, "baseRefOid": "c" * 40, "baseRefName": "main",
                    "headRepository": {"nameWithOwner": "manaflow-ai/cmux"},
                    "baseRepository": {"nameWithOwner": "manaflow-ai/cmux"}, "labels": {"nodes": []}}

        def fake(argv, **_):
            calls.append(" ".join(argv))
            if "graphql" in argv:
                if not graphql_ok:
                    return subprocess.CompletedProcess(argv, 1, "", "HTTP 502")
                return subprocess.CompletedProcess(argv, 0, json.dumps(
                    {"data": {"repository": {f"p{n}": node(n) for n in (1, 2, 3)}}}), "")
            path = argv[-1]
            if "/files" in path:
                body = json.dumps([f("tests/test_x.py")])
            elif "/check-runs" in path:
                body = json.dumps({"check_runs": [{"name": "fast gates", "conclusion": None}]})
            else:
                n = int(path.rsplit("/", 1)[1])
                body = json.dumps({**pr(n), "head": {"sha": str(n) * 40, "repo": {"full_name": "manaflow-ai/cmux"}},
                                   "base": {"ref": "main", "sha": "c" * 40, "repo": {"full_name": "manaflow-ai/cmux"}}})
            return subprocess.CompletedProcess(argv, 0, body, "")

        real, old = q.subprocess.run, os.environ.pop("QUALIFIER_ETAG_DIR", None)
        q.subprocess.run = fake
        q._CACHE.clear()
        out = io.StringIO()
        try:
            with contextlib.redirect_stdout(out), contextlib.redirect_stderr(io.StringIO()):
                q.main(["judge", "--repo", "manaflow-ai/cmux", "--json", "--pr", "1", "--pr", "2", "--pr", "3"])
        finally:
            q.subprocess.run = real
            q._CACHE.clear()
            if old is not None:
                os.environ["QUALIFIER_ETAG_DIR"] = old
        return calls, [json.loads(line) for line in out.getvalue().splitlines() if line.strip()]

    def test_a_pass_reads_its_pull_requests_in_one_graphql_query(self):
        """Each pass read every candidate with its own REST GET /pulls/{n} (51 of run 49184016274's 238 charged
        reads on the shared GITHUB_TOKEN hour, four passes an hour). One GraphQL query answers them all, from the
        GraphQL budget, not the REST hour."""
        calls, verdicts = self._judge_three(graphql_ok=True)
        self.assertEqual([v["head_sha"] for v in verdicts], ["1" * 40, "2" * 40, "3" * 40])
        self.assertTrue(all(v["in_scope"] for v in verdicts), verdicts)
        self.assertEqual(sum("graphql" in c for c in calls), 1, calls)
        self.assertEqual([c for c in calls if "graphql" not in c and "/files" not in c and "/check-runs" not in c],
                         [], calls)

    def test_an_unanswered_graphql_query_falls_back_to_rest(self):
        calls, verdicts = self._judge_three(graphql_ok=False)
        self.assertEqual([v["head_sha"] for v in verdicts], ["1" * 40, "2" * 40, "3" * 40])
        self.assertEqual(sum(c.endswith(("/pulls/1", "/pulls/2", "/pulls/3")) for c in calls), 3, calls)


if __name__ == "__main__":
    unittest.main()
