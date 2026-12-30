#!/usr/bin/env python3
"""scripts/ci/head_fail_fast.py: an own red cancels the head's other heavy runs; a base-shared red, the own run,
light workflows and finished runs are left alone; the callers are wired."""
from __future__ import annotations

import argparse
import os
import re
import sys
import unittest

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(ROOT, "scripts", "ci"))
import gh_expressions  # noqa: E402  (finds each ${{ }}: a regex cuts at a }} in a string)
import head_fail_fast as hff  # noqa: E402

WORKFLOWS = os.path.join(ROOT, ".github", "workflows")
ENV = {"GITHUB_EVENT_NAME": "pull_request", "GITHUB_REPOSITORY": "o/r", "GITHUB_RUN_ID": "7",
       "GITHUB_RUN_ATTEMPT": "1", "HEAD_SHA": "a" * 40}


def args(**kw):
    base = dict(workflow="cmux-next.yml", base="feat-cmux-next", base_events="push", dispatch_title="", dry_run=False)
    base.update(kw)
    return argparse.Namespace(**base)


def run(id_, path, status="in_progress", event="pull_request"):
    return {"id": id_, "path": f".github/workflows/{path}", "status": status, "event": event, "name": path,
            "html_url": f"run/{id_}"}


HEAD_RUNS = [run(7, "cmux-next.yml"), run(8, "ci.yml"), run(9, "cmux-next-guards.yml", "queued"),
             run(10, "pr-router.yml"), run(11, "backend.yml", "completed"), run(12, "cmux-next-pr-autofix.yml")]


def reader(failed, base_red=False, runs=HEAD_RUNS):
    def read(path):
        if "/attempts/" in path:
            return {"jobs": [{"name": n, "conclusion": "failure"} for n in failed]
                    + [{"name": "ok job", "conclusion": "success"}]}
        if "/actions/workflows/" in path:
            return {"workflow_runs": [{"id": 99, "html_url": "base/99", "created_at": "2099-01-01T00:00:00Z"}]}
        if "/runs/99/jobs" in path:
            return {"jobs": [{"name": n, "conclusion": "failure" if base_red else "success", "html_url": "j"}
                             for n in failed]}
        if "/actions/runs?" in path:
            return {"workflow_runs": runs}
        raise AssertionError(path)
    return read


class HeadFailFastTest(unittest.TestCase):
    def test_own_red_cancels_heavy_unfinished_runs_but_not_its_own(self):
        posted = []
        count, text = hff.cancel(args(), ENV, reader(["cmux-next app compile (build fleet)"]),
                                 lambda p: posted.append(p) or 202)
        self.assertEqual(posted, ["/repos/o/r/actions/runs/8/cancel", "/repos/o/r/actions/runs/9/cancel"])
        self.assertEqual(count, 2)
        self.assertIn("cmux-next app compile (build fleet)", text)
        self.assertIn("run/8", text)

    def test_red_shared_with_base_cancels_nothing(self):
        posted = []
        count, text = hff.cancel(args(), ENV, reader(["cmux-next fast tier"], base_red=True),
                                 lambda p: posted.append(p) or 202)
        self.assertEqual((count, posted), (0, []))
        self.assertIn("red on `feat-cmux-next` too", text)

    def test_one_own_red_among_shared_reds_still_cancels(self):
        def verdict(name):
            return (name == "shared", "u")
        own, shared = hff.own_reds(["shared", "mine"], verdict)
        self.assertEqual((own, [n for n, _ in shared]), (["mine"], ["shared"]))

    def test_unread_base_is_an_own_red(self):
        def boom(name):
            raise RuntimeError("down")
        self.assertEqual(hff.own_reds(["x"], boom)[0], ["x"])

    def test_advisory_and_own_jobs_are_not_a_verdict(self):
        read = reader(["cmux-next PR autofix", "head fail-fast after linux / head fail-fast", "web / comment"])
        self.assertEqual(hff.failed_jobs("o/r", "7", "1", read), [])

    def test_not_a_pull_request_does_nothing(self):
        count, _ = hff.cancel(args(), dict(ENV, GITHUB_EVENT_NAME="push"), reader(["x"]), lambda p: 202)
        self.assertEqual(count, 0)

    def test_dry_run_posts_nothing(self):
        posted = []
        count, text = hff.cancel(args(dry_run=True), ENV, reader(["x"]), lambda p: posted.append(p) or 202)
        self.assertEqual((count, posted), (2, []))
        self.assertIn("would be", text)

    def test_cancel_refused_is_named_and_finished_meanwhile_is_quiet(self):
        codes = iter([409, 403])
        count, text = hff.cancel(args(), ENV, reader(["x"]), lambda p: next(codes))
        self.assertEqual(count, 0)
        self.assertIn("not cancelled (HTTP 403)", text)
        self.assertNotIn("run/8)", text.split("not cancelled")[1] if "run/8" not in text else "")

    def test_targets_skip_non_pull_request_events(self):
        self.assertEqual(hff.targets([run(1, "ci.yml", event="push")], "7"), [])

    def test_multiple_failed_jobs_batch_base_verdicts_and_cancel_concurrently(self):
        import io
        import json
        import tempfile
        import threading
        import zipfile
        from pathlib import Path
        from unittest import mock

        base_reads = []
        base_reader = reader(["job-a", "job-b", "job-c"], base_red=False)

        def tracking_read(path):
            if "/actions/workflows/" in path or "/runs/99/jobs" in path:
                base_reads.append(path)
            return base_reader(path)

        cancel_barrier = threading.Barrier(2, timeout=5.0)
        cancel_paths = []
        lock = threading.Lock()

        def fake_request(method, path, token, deadline):
            self.assertEqual(method, "POST")
            cancel_barrier.wait()
            with lock:
                cancel_paths.append(path)
            return 202, b""

        with mock.patch.object(hff, "_request", side_effect=fake_request):
            count, text = hff.cancel(args(), ENV, read=tracking_read)
        self.assertEqual(count, 2)
        self.assertEqual(len(base_reads), 2)  # 1 workflow runs list + 1 base run jobs read for all 3 failed jobs
        self.assertEqual(sorted(cancel_paths), ["/repos/o/r/actions/runs/8/cancel", "/repos/o/r/actions/runs/9/cancel"])
        self.assertIn("job-a", text)
        self.assertIn("job-c", text)

        # tooling_reuse.fetch_records() fans out artifact listings and zip downloads concurrently while keeping order,
        # and apply() overlaps tree_of() with lookup().
        import tooling_reuse as tr

        def make_zip(attempt, passed):
            buf = io.BytesIO()
            with zipfile.ZipFile(buf, "w") as zf:
                zf.writestr(tr.RECORD_FILE, json.dumps({"attempt": attempt, "passed": passed, "tree": {"a.py": "100644 1"}}))
            return buf.getvalue()

        list_barrier = threading.Barrier(2, timeout=5.0)
        zip_barrier = threading.Barrier(2, timeout=5.0)
        zips = {201: make_zip("1", ["s1"]), 202: make_zip("1", ["s2"])}

        def fake_call(path):
            if path.startswith("actions/workflows/"):
                return json.dumps({"workflow_runs": [
                    {"id": 11, "head_sha": "aaaa11111111", "head_repository": {"full_name": "o/r"}},
                    {"id": 10, "head_sha": "bbbb22222222", "head_repository": {"full_name": "o/r"}},
                ]}).encode()
            if path.startswith("actions/runs/"):
                list_barrier.wait()
                rid = int(path.split("/")[2])
                aid = 201 if rid == 11 else 202
                return json.dumps({"artifacts": [{"id": aid, "name": f"{tr.ARTIFACT_PREFIX}1", "expired": False}]}).encode()
            if path.startswith("actions/artifacts/"):
                zip_barrier.wait()
                aid = int(path.split("/")[2])
                return zips[aid]
            raise AssertionError(path)

        records = tr.fetch_records("o/r", "feat", ".github/workflows/cmux-next-guards.yml", fake_call)
        self.assertEqual([r.passed for r in records], [{"s1"}, {"s2"}])

        apply_barrier = threading.Barrier(2, timeout=5.0)
        with tempfile.TemporaryDirectory() as tmp:
            route_out = Path(tmp) / "route.out"
            route_out.write_text("tooling_steps= s1 \ntooling_all=false\n", encoding="utf-8")

            def fake_tree(_root):
                apply_barrier.wait()
                return {"a.py": "100644 1"}

            def fake_lookup():
                apply_barrier.wait()
                return records

            with mock.patch.object(tr, "tree_of", side_effect=fake_tree):
                found = tr.apply(route_out, Path(tmp), "w.yml", "j", fake_lookup)
            self.assertIn("s1", found)

    def test_heavy_workflows_exist(self):
        for name in hff.HEAVY:
            self.assertTrue(os.path.exists(os.path.join(WORKFLOWS, name)), name)

    def test_callers_need_only_the_job_they_watch(self):
        callers = {"cmux-next.yml": ["app-compile-fleet", "fast-tier", "fast-tier-cargo", "web-bundles",
                                     "generated-files"],
                   "cmux-next-fast-gates.yml": ["fast-gates"], "cmux-next-guards.yml": ["tooling-tests"],
                   "pr-router.yml": ["pipeline"]}
        for wf, jobs in callers.items():
            with open(os.path.join(WORKFLOWS, wf), encoding="utf-8") as fh:
                text = fh.read()
            for job in jobs:
                m = re.search(rf"\n  {re.escape(job)}-fail-fast:\n(.*?)(?=\n  \S|\Z)", text, re.S)
                self.assertIsNotNone(m, f"{wf}: {job}-fail-fast")
                body = m.group(1)
                self.assertIn(f"needs: {job}\n", body)
                self.assertIn(f"needs.{job}.result == 'failure'", body)
                self.assertIn("vars.CI_HEAD_FAIL_FAST", body)
                self.assertIn("head.repo.full_name == github.repository", body)
                self.assertIn("uses: ./.github/workflows/head-fail-fast.yml", body)
                self.assertIn(f"workflow: {wf}", body)


def _job(text, job):
    m = re.search(rf"\n  {re.escape(job)}:\n(.*?)(?=\n  \S|\Z)", text, re.S)
    assert m, job
    return m.group(1)


def _if(body):
    return gh_expressions.STRIPPED.fullmatch(re.search(r"^    if: (.*)$", body, re.M).group(1)).group(1)


class CheapGateTests(unittest.TestCase):
    """note-cheap-gate: heavy jobs start only after the cheap gate on the same head is not red."""

    ROUTER_GATED = ("machine-channel-pr-head", "screen-share-drop-gate", "swift-linux-packages", "ios-link-ffi-linux",
                    "pipeline")
    # An edit re-judges these with no new push (the size: and Classic API change: lines): never gated.
    ROUTER_UNGATED = ("size-budget", "classic-api-guard")
    # #72470: a pull request does not run Swift package tests, so this job's `if` opens with this, the gate after it.
    ROUTER_PR_OFF = {"swift-linux-packages": "github.event_name != 'pull_request' && "}
    # The pr pipeline also waits for the Swift logic ratchet, a cheap check of its own that is red on about a quarter of
    # the pull request runs that route it (Leo, 2026-12-15: "accelerate our checks to fail fast and loud").
    ROUTER_NEEDS = {"pipeline": "needs: [route, fast-gates, swift-logic-ratchet]\n"}
    CARGO = ("(github.event_name != 'pull_request' || needs.fast-tier-cargo.result == 'success' "
             "|| needs.fast-tier-cargo.result == 'skipped')")

    def read(self, name):
        with open(os.path.join(WORKFLOWS, name), encoding="utf-8") as fh:
            return fh.read()

    @staticmethod
    def ev(cond, fast_gates, event="pull_request", fork=False, labels=(), switch="", ratchet="skipped"):
        """The gate prefix of COND (everything before the router's start-list test), evaluated."""
        gate = cond.split(" && contains(fromJSON(needs.route.outputs.start", 1)[0]
        gate = gate.replace("needs.swift-logic-ratchet.result", repr(ratchet))
        gate = gate.replace("!cancelled()", "True").replace("needs.route.result", "'success'")
        gate = gate.replace("needs.fast-gates.result", repr(fast_gates)).replace("github.event_name", repr(event))
        gate = gate.replace("github.event.pull_request.head.repo.full_name != github.repository", repr(fork))
        # full-ci is one-shot on feat-cmux-next (CI_FULL_CI_ONE_SHOT): it escapes on the labelling event, modelled here.
        gate = gate.replace("(github.event.pull_request.base.ref != 'feat-cmux-next' || (github.event.action == 'labeled' "
                            "&& github.event.label.name == 'full-ci') || (vars.CI_FULL_CI_ONE_SHOT || '1') == '0')", "True")
        gate = gate.replace("contains(github.event.pull_request.labels.*.name, 'full-ci')", repr("full-ci" in labels))
        gate = gate.replace("format('{0}', vars.CI_HEAD_FAIL_FAST)", repr(switch))
        gate = gate.replace("&&", " and ").replace("||", " or ")
        return eval(gate, {"__builtins__": {}}, {})  # noqa: S307 - our own workflow's expression

    def test_router_heavy_callees_wait_for_fast_gates(self):
        text = self.read("pr-router.yml")
        for job in self.ROUTER_GATED:
            with self.subTest(job=job):
                body = _job(text, job)
                self.assertIn(self.ROUTER_NEEDS.get(job, "needs: [route, fast-gates]\n"), body)
                self.assertIn("note-cheap-gate", body)
                cond = _if(body)
                self.assertTrue(cond.startswith(self.ROUTER_PR_OFF.get(job, "")
                                                + "!cancelled() && needs.route.result == 'success' && "), cond)
                # The router's own start-list test is kept, untouched.
                self.assertIn("contains(fromJSON(needs.route.outputs.start || '[]'), ", cond)

    def test_pipeline_waits_for_the_swift_logic_ratchet(self):
        cond = _if(_job(self.read("pr-router.yml"), "pipeline"))
        # A red ratchet keeps the pipeline off a pull request, as a red fast gate does.
        self.assertFalse(self.ev(cond, "success", ratchet="failure"))
        for result in ("success", "skipped", "cancelled", ""):
            self.assertTrue(self.ev(cond, "success", ratchet=result), result)
        # The fast gates' escapes open it too: a push, a fork, full-ci, the switch off.
        self.assertTrue(self.ev(cond, "success", ratchet="failure", event="push"))
        self.assertTrue(self.ev(cond, "success", ratchet="failure", fork=True))
        self.assertTrue(self.ev(cond, "success", ratchet="failure", labels=("full-ci",)))
        self.assertTrue(self.ev(cond, "success", ratchet="failure", switch="0"))

    def test_router_gate_cases(self):
        text = self.read("pr-router.yml")
        for job in self.ROUTER_GATED:
            cond = _if(_job(text, job))
            with self.subTest(job=job):
                if job in self.ROUTER_PR_OFF:
                    # Never on a pull request, whatever the fast gates said; another event keeps the gate's escape.
                    for result in ("success", "skipped", "cancelled", "", "failure"):
                        self.assertFalse(self.ev(cond, result), result)
                    # No pull request escape re-opens it: a fork, full-ci, the switch off.
                    self.assertFalse(self.ev(cond, "failure", fork=True))
                    self.assertFalse(self.ev(cond, "failure", labels=("full-ci",)))
                    self.assertFalse(self.ev(cond, "failure", switch="0"))
                    self.assertTrue(self.ev(cond, "failure", event="push"))
                    continue
                self.assertFalse(self.ev(cond, "failure"))
                for result in ("success", "skipped", "cancelled", ""):
                    self.assertTrue(self.ev(cond, result), result)
                # The same escapes as head fail-fast: a fork, full-ci, another event, the switch off.
                self.assertTrue(self.ev(cond, "failure", fork=True))
                self.assertTrue(self.ev(cond, "failure", labels=("full-ci",)))
                self.assertTrue(self.ev(cond, "failure", event="push"))
                self.assertTrue(self.ev(cond, "failure", switch="0"))

    def test_router_edit_judged_callees_and_the_gate_itself_are_not_gated(self):
        text = self.read("pr-router.yml")
        for job in self.ROUTER_UNGATED + ("fast-gates",):
            with self.subTest(job=job):
                # Never waits on fast-gates; size-budget also reads compile-preflight's web bundle outputs.
                needs = re.search(r"^    needs: \[?(.*?)\]?$", _job(text, job), re.M).group(1).split(", ")
                self.assertIn("route", needs)
                self.assertNotIn("fast-gates", needs)

    def test_cmux_next_release_compiles_wait_for_cargo(self):
        text = self.read("cmux-next.yml")
        # The Release compile and the compile verdict wait for the cargo tier (#58899). The two placement jobs start
        # beside it (#56955, merged after #58899; Leo: "is this literally preventing stuff from compiling and building
        # so we can find true reds or not"): they place the PR compile, which then reds beside the cargo tier.
        for job in ("macos-placement", "app-compile-placement"):
            with self.subTest(job=job):
                needs = re.search(r"^    needs: \[(.*)\]$", _job(text, job), re.M).group(1).split(", ")
                self.assertNotIn("fast-tier-cargo", needs)
        for job in ("release-compile", "compile-status"):
            with self.subTest(job=job):
                body = _job(text, job)
                needs = re.search(r"^    needs: \[(.*)\]$", body, re.M).group(1).split(", ")
                self.assertIn("fast-tier-cargo", needs)
                cond = _if(body)
                self.assertIn("!cancelled()", cond)
                self.assertIn(self.CARGO, cond)
        # No cycle: cargo waits on none of the jobs it gates.
        cargo_needs = re.search(r"^    needs: \[(.*)\]$", _job(text, "fast-tier-cargo"), re.M).group(1)
        for job in ("release-compile", "compile-status", "macos-placement"):
            self.assertNotIn(job, cargo_needs.split(", "))


if __name__ == "__main__":
    unittest.main()
