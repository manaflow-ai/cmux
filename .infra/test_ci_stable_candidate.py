#!/usr/bin/env python3
import io
import re
import subprocess
import tempfile
import unittest
import urllib.error
from contextlib import redirect_stdout
from pathlib import Path
import sys

sys.path.insert(0, str(Path(__file__).resolve().parent))
import ci_stable_candidate as c

REPO = "example/infra"
A, B, C, D = (x * 40 for x in "abcd")
WORKFLOWS = Path(__file__).resolve().parents[1] / ".github/workflows"
RECONCILE = "cmux-ci-stable-reconcile.yml"


def run(sha, rid, **overrides):
    return {"head_sha": sha, "id": rid, "run_attempt": 1, "head_branch": "main",
            "path": c.WORKFLOW, "event": "push", "status": "completed", "conclusion": "success",
            "repository": {"full_name": REPO}, "head_repository": {"full_name": REPO}, **overrides}


def proof(r, **verdicts):
    jobs = [{"name": name, "head_sha": r["head_sha"], "run_id": r["id"], "run_attempt": r["run_attempt"],
             "status": "completed", "conclusion": verdicts.get(name, "success")} for name in sorted(c.EXPECTED)]
    return {"total_count": len(jobs), "jobs": jobs}



    def test_guarded_accepts_both_3_and_6_shard_complete_proofs(self):
        r = run(A, 10)
        six_jobs = [{"name": name, "head_sha": r["head_sha"], "run_id": r["id"], "run_attempt": r["run_attempt"],
                     "status": "completed", "conclusion": "success"} for name in sorted(c.EXPECTED_BY_SHARDS[6])]
        self.assertTrue(c.guarded(r, {"total_count": len(six_jobs), "jobs": six_jobs}))
        self.assertFalse(c.guarded(r, {"total_count": len(six_jobs) - 1, "jobs": six_jobs[:-1]}))


class Workflow(unittest.TestCase):
    def test_each_selected_revision_has_its_own_scan_inputs(self):
        # A blob-filtered checkout of main lacks earlier versions of changed
        # files. The scan reads tools and publication inputs at the candidate.
        workflow = (WORKFLOWS / RECONCILE).read_text()
        revisions = [(A, 1), (B, 2), (C, 3)]
        self.assertEqual(len(revisions), c.MAX_CANDIDATES)
        out = io.StringIO()
        c.write_candidates(out, revisions)
        outputs = dict(line.split("=", 1) for line in out.getvalue().splitlines())
        self.assertEqual(outputs["shas"].split(), [A, B, C])
        for index, sha in enumerate(outputs["shas"].split()):
            key = f"sha{index}"
            self.assertEqual(outputs[key], sha)
            ref = "${{ steps.select.outputs." + key + " }}"
            matches = [step for step in workflow.split("      - uses: actions/checkout@v4\n")
                       if f"ref: {ref}\n" in step]
            self.assertEqual(len(matches), 1, key)
            checkout = matches[0]
            self.assertIn(f"steps.select.outputs.{key} != ''", checkout)
            self.assertIn(f"id: snapshot{index}\n", checkout)
            self.assertIn("continue-on-error: true", checkout)
            self.assertIn(f"SNAPSHOT_{index}: " + "${{ steps.snapshot" + str(index) +
                          ".outcome == 'success' && steps.select.outputs." + key + " || '' }}", workflow)
            self.assertIn(f"path: snapshots/{ref}\n", checkout)
            self.assertIn("persist-credentials: false", checkout)
            self.assertIn("sparse-checkout-cone-mode: false", checkout)
            if index == 0:
                self.assertIn("sparse-checkout: &scan-paths |", checkout)
                for path in ("/cmux/", "/tools/", "/vendor/leo-workspace/machines/fleet-registry.json"):
                    self.assertIn(f"            {path}\n", checkout)
            else:
                self.assertIn("sparse-checkout: *scan-paths", checkout)
        self.assertIn('publish_stable.py move --ref ci-stable --sha "$sha" --repo "snapshots/$sha" --public cmux-public', workflow)
        self.assertEqual(workflow.count("continue-on-error: true"), c.MAX_CANDIDATES)

    def test_only_available_snapshots_reach_the_writer_in_order(self):
        workflow = (WORKFLOWS / RECONCILE).read_text()
        script = workflow.rsplit("        run: |\n", 1)[1]
        # Stand in for the writer in an empty directory. It refuses B.
        fake = 'python3() { echo "$7"; [[ "$7" != "' + B + '" ]]; }\n'
        for snapshots, code, attempts in (
                ((A, "", ""), 0, [A]), (("", B, C), 0, [B, C]),
                (("", "", C), 0, [C]), (("", B, ""), 1, [B]), (("", "", ""), 1, [])):
            with self.subTest(snapshots=snapshots), tempfile.TemporaryDirectory() as tmp:
                env = {f"SNAPSHOT_{i}": sha for i, sha in enumerate(snapshots)}
                proc = subprocess.run(["bash", "-c", fake + script], cwd=tmp, env=env,
                                      capture_output=True, text=True, timeout=5)
                self.assertEqual(proc.returncode, code, proc.stderr)
                self.assertEqual(proc.stdout.splitlines(), attempts)

    def test_only_admitted_jobs_join_the_recovery_queue(self):
        workflow = (WORKFLOWS / RECONCILE).read_text()
        top, jobs = workflow.split("\njobs:\n", 1)
        self.assertNotRegex(top, r"(?m)^concurrency:")
        self.assertIn("  schedule:\n", top)
        self.assertIn("  workflow_dispatch:\n", top)
        self.assertIn("  workflow_run:\n    workflows: [cmux-guards]", top)
        recover = jobs.split("  recover:\n", 1)[1]
        self.assertIn("github.ref == 'refs/heads/main'", recover)
        self.assertIn("github.event_name != 'workflow_run' ||", recover)
        self.assertIn("github.event.workflow_run.conclusion != 'success'", recover)
        self.assertIn("    concurrency:\n      group: cmux-ci-stable-reconcile\n      cancel-in-progress: false", recover)
        self.assertEqual(workflow.count("group: cmux-ci-stable-reconcile"), 1)

    def test_recovery_workflow_changes_trigger_their_own_guards(self):
        guards = (WORKFLOWS / "cmux-guards.yml").read_text()
        triggers = guards.split("\non:\n", 1)[1].split("\npermissions:", 1)[0]
        for event in ("pull_request", "push"):
            with self.subTest(event=event):
                block = triggers.split(f"  {event}:\n", 1)[1]
                paths = re.split(r"\n  \S", block, maxsplit=1)[0]
                self.assertIn(f".github/workflows/{RECONCILE}", paths)


class Recovery(unittest.TestCase):
    def test_one_unavailable_job_list_cannot_discard_a_verified_candidate(self):
        newer, green = run(A, 2, conclusion="failure"), run(B, 1)
        for error in (TimeoutError(), urllib.error.HTTPError("url", 503, "unavailable", {}, None)):
            def read(rid):
                if rid == 2:
                    raise error
                return proof(green)

            with self.subTest(error=error), redirect_stdout(io.StringIO()) as output:
                self.assertEqual(c.select(REPO, [A, B], [newer, green], read), [(B, 1)])
                self.assertIn("Incomplete job read for run 2", output.getvalue())
                with self.assertRaisesRegex(RuntimeError, "incomplete"):
                    c.select(REPO, [A], [newer], read)

    def test_access_refusal_still_stops_the_selection(self):
        def refused(rid):
            raise urllib.error.HTTPError("url", 403, "refused", {}, None)
        with self.assertRaises(urllib.error.HTTPError):
            c.select(REPO, [A], [run(A, 1)], refused)

    def test_newer_pending_or_failed_tip_does_not_hide_verified_commit(self):
        r1, r2, r3 = run(A, 50, status="in_progress"), run(B, 40, conclusion="failure"), run(C, 90)
        docs = {40: proof(r2, **{"guards shard 1 of 3": "failure"}), 90: proof(r3)}
        self.assertEqual(c.select(REPO, [A, B, C], [r3, r2, r1], docs.__getitem__), [(C, 90)])

    def test_newest_main_commit_wins_over_newer_run_id(self):
        a, b = run(A, 10), run(B, 90)
        self.assertEqual(c.select(REPO, [A, B], [b, a], lambda rid: proof(a if rid == 10 else b)), [(A, 10)])

    def test_recover_failed_publication_with_complete_guards(self):
        r = run(A, 10, conclusion="failure")
        self.assertEqual(c.select(REPO, [A], [r], lambda _: proof(r, **{"advance-ci-stable": "failure", "public-scan": "skipped"})), [(A, 10)])

    def test_excludes_pr_dispatch_other_repo_and_non_ancestor(self):
        candidates = [run(A, 1, event="pull_request"), run(A, 2, event="workflow_dispatch"),
                      run(A, 3, head_branch="topic"), run(A, 4, head_repository={"full_name": "fork/infra"}),
                      run(D, 5), run(A, 6, path=".github/workflows/other.yml")]
        self.assertEqual(c.select(REPO, [A], candidates, lambda _: self.fail("untrusted candidate")), [])

    def test_missing_or_wrong_attempt_shard_is_not_proof(self):
        r = run(A, 10)
        for changed in (lambda d: d["jobs"].pop(), lambda d: d["jobs"][0].update(run_attempt=2),
                        lambda d: d["jobs"][0].update(head_sha=B), lambda d: d.update(total_count=101),
                        lambda d: d["jobs"][0].update(run_id=11), lambda d: d["jobs"][0].update(status="queued")):
            d = proof(r)
            changed(d)
            self.assertFalse(c.guarded(r, d))

    def test_bounded_probe_and_no_backward_candidate(self):
        runs = [run(A, i) for i in range(1, 101)]
        seen = []
        self.assertEqual(c.select(REPO, [A], runs, lambda rid: seen.append(rid) or {}), [])
        self.assertEqual(len(seen), c.MAX_PROBES)
        self.assertEqual(c.select(REPO, [], runs, lambda _: self.fail("already deployed")), [])

    def test_red_backlog_preserves_an_older_green_candidate(self):
        green = run(B, 1)
        reds = [run(A, i, conclusion="failure") for i in range(2, 102)]
        calls = []
        def read(rid):
            calls.append(rid)
            return proof(green) if rid == 1 else {}
        self.assertEqual(c.select(REPO, [A, B], reds + [green], read), [(B, 1)])
        self.assertEqual(calls[0], 1)
        self.assertEqual(len(calls), c.MAX_PROBES)

    def test_newer_failed_publisher_candidate_preserves_green_fallback(self):
        a, b = run(A, 10, conclusion="failure"), run(B, 20)
        docs = {10: proof(a, **{"advance-ci-stable": "failure"}), 20: proof(b)}
        self.assertEqual(c.select(REPO, [A, B], [b, a], docs.__getitem__), [(A, 10), (B, 20)])

    def test_scheduled_guard_is_eligible_but_failed_scan_is_not(self):
        r = run(A, 1, event="schedule", conclusion="failure")
        self.assertTrue(c.eligible(r, REPO))
        self.assertFalse(c.guarded(r, proof(r, **{"public-scan": "failure"})))


if __name__ == "__main__":
    unittest.main()
