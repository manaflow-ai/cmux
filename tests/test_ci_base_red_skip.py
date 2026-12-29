#!/usr/bin/env python3
"""scripts/ci/base_red_skip.py: a PR job red on the base is skipped; green, unknown or unread runs it."""
from __future__ import annotations

import argparse
import datetime as dt
import json
import os
import re
import sys
import tempfile
import unittest

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(ROOT, "scripts", "ci"))
import base_red_skip as brs  # noqa: E402

WORKFLOWS = os.path.join(ROOT, ".github", "workflows")


def args(**kw):
    base = dict(workflow="w.yml", job="kit", base="feat-cmux-next", runs=6, max_age_hours=12.0, audit_percent=0)
    base.update(kw)
    return argparse.Namespace(**base)


NOW = dt.datetime(2026, 11, 23, 23, 0, tzinfo=dt.timezone.utc)


def reader(runs, created="2026-11-23T22:00:00Z"):
    """runs: list of (run id, [(job name, conclusion)]), newest first."""
    def read(path):
        if "/workflows/" in path:
            return {"workflow_runs": [{"id": rid, "html_url": f"run/{rid}", "created_at": created} for rid, _ in runs]}
        rid = int(path.split("/runs/")[1].split("/")[0])
        jobs = dict(runs)[rid]
        return {"jobs": [{"name": n, "conclusion": c, "html_url": f"job/{rid}/{n}"} for n, c in jobs]}
    return read


PR = {"GITHUB_EVENT_NAME": "pull_request", "GITHUB_REPOSITORY": "o/r", "GITHUB_RUN_ID": "7", "GITHUB_RUN_ATTEMPT": "1"}


class BaseRedSkip(unittest.TestCase):
    def test_red_on_base_skips(self):
        out = brs.decide(args(), PR, now=NOW, read=reader([(3, [("kit", "failure")])]))
        self.assertEqual(out, ["base_red=true", "base_run=job/3/kit"])

    def test_green_on_base_runs(self):
        self.assertEqual(brs.decide(args(), PR, now=NOW, read=reader([(3, [("kit", "success")])])), ["base_red=false"])

    def test_skipped_and_cancelled_are_passed_over(self):
        runs = [(5, [("kit", "skipped")]), (4, [("kit", "cancelled"), ("other", "failure")]), (3, [("kit", "success")])]
        self.assertEqual(brs.decide(args(), PR, now=NOW, read=reader(runs)), ["base_red=false"])
        runs[2] = (3, [("kit", "failure")])
        self.assertEqual(brs.decide(args(), PR, now=NOW, read=reader(runs))[0], "base_red=true")

    def test_no_verdict_within_runs_runs(self):
        runs = [(5, [("kit", "skipped")]), (4, [("kit", "failure")])]
        self.assertEqual(brs.decide(args(runs=1), PR, now=NOW, read=reader(runs)), ["base_red=false"])

    def test_old_red_runs(self):
        old = reader([(3, [("kit", "failure")])], created="2026-11-23T10:00:00Z")
        self.assertEqual(brs.decide(args(), PR, now=NOW, read=old), ["base_red=false"])
        self.assertEqual(brs.decide(args(max_age_hours=24.0), PR, now=NOW, read=old)[0], "base_red=true")

    def test_unread_base_fails_open(self):
        def boom(path):
            raise RuntimeError("HTTP 403")
        self.assertEqual(brs.decide(args(), PR, boom), ["base_red=false"])

    def test_refused_token_moves_to_the_fallback(self):
        seen = []

        def get(path, token, deadline):
            seen.append(token)
            if token == "repo":
                raise brs.Refused(f"GET {path}: HTTP 403 (rate limit left: 0)")
            return reader([(3, [("kit", "failure")])])(path)
        read = brs.token_reader(["repo", "app"], deadline=None, get=get)
        self.assertEqual(brs.decide(args(), PR, now=NOW, read=read), ["base_red=true", "base_run=job/3/kit"])
        self.assertEqual(seen, ["repo", "app", "app"], "a refused token is not asked again")

        def refused(path, token, deadline):
            raise brs.Refused("HTTP 403")
        self.assertEqual(brs.decide(args(), PR, now=NOW, read=brs.token_reader(["repo", "app"], None, refused)),
                         ["base_red=false"])

    def test_workflows_pass_a_fallback_token(self):
        # name: (decide sites, of which mint the routing App as the 403 fallback while BASE_RED_READ_TOKEN is unset)
        sites = {"cmux-next-guards.yml": (1, 1), "cloud-journey-pr.yml": (1, 1), "cmux-next.yml": (2, 2),
                 "pr-pipeline.yml": (0, 0), "cmux-next-pr-pipeline-linux-batch.yml": (1, 0)}
        for name, (count, mints) in sites.items():
            with open(os.path.join(WORKFLOWS, name), encoding="utf-8") as fh:
                text = fh.read()
            # Their own App's pushed token reads first (leo-workspace quota-goblin-9021, actions_only): not
            # GITHUB_TOKEN's bucket, and not the routing App installation the controller and 57 steps share.
            self.assertEqual(text.count("GH_TOKEN: ${{ secrets.BASE_RED_READ_TOKEN || github.token }}"), count, name)
            # Unset, GITHUB_TOKEN reads first and the routing App answers only its 403 (#54723's order).
            fallback = "steps.base-red-token.outputs.token || " if mints else ""
            self.assertEqual(text.count(
                "GH_TOKEN_FALLBACK: ${{ secrets.BASE_RED_READ_TOKEN && github.token || " + fallback + "'' }}"),
                count, name)
            # the routing token step itself; its pool and mint inputs (base-red-token-pool, -mint) are not it
            self.assertEqual(len(re.findall(r"^\s*id: base-red-token$", text, re.M)), mints, name)

    def test_reusable_pipeline_declares_and_receives_the_read_token(self):
        """A reusable workflow reads only the secrets it declares and its caller passes (actionlint refuses the rest)."""
        # cmux-next-guards.yml is pr-router.yml's callee too since #75106; its decide step reads the token.
        for callee in ("pr-pipeline.yml", "cmux-next-guards.yml"):
            with open(os.path.join(WORKFLOWS, callee), encoding="utf-8") as fh:
                self.assertIn("      BASE_RED_READ_TOKEN:\n        required: false", fh.read(), callee)
        # pr-router.yml: pr pipeline, pr web pipeline and cmux-next guards.
        for name, callers in (("pr-router.yml", 3), ("ios-fast-verdict-dispatch.yml", 1)):
            with open(os.path.join(WORKFLOWS, name), encoding="utf-8") as fh:
                self.assertEqual(fh.read().count("BASE_RED_READ_TOKEN: ${{ secrets.BASE_RED_READ_TOKEN }}"), callers, name)

    def test_cmux_next_reads_the_base_only_when_cargo_is_routed(self):
        """The walk reads up to 61 pages on github.token; a PR run that does not route cargo (its only reader)
        must not spend them (2026-11-27: the repo's 5000 calls an hour gone ~8 min after each reset)."""
        with open(os.path.join(WORKFLOWS, "cmux-next.yml"), encoding="utf-8") as fh:
            lines = fh.read().splitlines()
        gate = "steps.route.outputs.fast_tier_cargo != 'false'"
        for step_id in ("base-red-token", "base-red"):
            at = lines.index(f"        id: {step_id}")
            cond = lines[at + 1]
            self.assertTrue(cond.lstrip().startswith("if:"), step_id)
            self.assertIn(gate, cond, step_id)

    def test_push_runs_never_skip(self):
        env = dict(PR, GITHUB_EVENT_NAME="push")
        self.assertEqual(brs.decide(args(), env, now=NOW, read=reader([(3, [("kit", "failure")])])), ["base_red=false"])

    def test_dispatch_runs_count_when_asked(self):
        def read(path):
            if "/workflows/" in path:
                if "event=workflow_dispatch" in path:
                    return {"workflow_runs": [
                        {"id": 10, "created_at": "2026-11-23T22:40:00Z", "display_title": "cmux NEXT DEV daily · a"},
                        {"id": 9, "created_at": "2026-11-23T22:30:00Z", "display_title": "cmux-next base tier · b"}]}
                return {"workflow_runs": [{"id": 8, "created_at": "2026-11-23T22:45:00Z"},
                                          {"id": 7, "created_at": "2026-11-23T22:00:00Z"}]}
            rid = int(path.split("/runs/")[1].split("/")[0])
            verdict = {8: "skipped", 9: "failure", 7: "success", 10: "success"}[rid]
            return {"jobs": [{"name": "kit", "conclusion": verdict, "html_url": f"job/{rid}"}]}
        self.assertEqual(brs.decide(args(), PR, now=NOW, read=read), ["base_red=false"])
        self.assertEqual(brs.decide(args(events="push,workflow_dispatch"), PR, now=NOW, read=read),
                         ["base_red=false"])  # the DEV daily run's green is newest
        out = brs.decide(args(events="push,workflow_dispatch", dispatch_title="cmux-next base tier"), PR, now=NOW,
                         read=read)
        self.assertEqual(out, ["base_red=true", "base_run=job/9"])
        # Two newer push runs that skip the job do not crowd out the dispatch under --runs 1.
        self.assertEqual(brs.decide(args(events="push,workflow_dispatch", dispatch_title="cmux-next base tier",
                                         runs=1), PR, now=NOW, read=read)[0], "base_red=true")

    def test_audit_runs_in_full(self):
        self.assertTrue(any(brs.audited(10, str(i), "1", "kit") for i in range(100)))
        self.assertFalse(brs.audited(0, "7", "1", "kit"))
        out = brs.decide(args(audit_percent=100), PR, now=NOW, read=reader([(3, [("kit", "failure")])]))
        self.assertEqual(out[0], "base_red=false")

    def test_decide_many_one_read_set_for_every_job(self):
        calls = []
        base = reader([(5, [("a", "failure"), ("b", "skipped")]), (4, [("b", "success"), ("c", "failure")]),
                       (3, [("c", "success")])])

        def read(path):
            calls.append(path)
            return base(path)
        out = brs.decide_many(args(job=["a", "b", "c", "d"]), PR, now=NOW, read=read)
        self.assertEqual(out, ['red_jobs=["a","c"]'])
        self.assertEqual(len(calls), 4, calls)  # the list, then each run once; d has no verdict, so all are read

    def test_decide_many_stops_reading_once_every_job_is_decided(self):
        calls = []
        base = reader([(5, [("a", "success"), ("b", "failure")]), (4, [("a", "failure")])])

        def read(path):
            calls.append(path)
            return base(path)
        self.assertEqual(brs.decide_many(args(job=["a", "b"]), PR, now=NOW, read=read), ['red_jobs=["b"]'])
        self.assertEqual(len(calls), 2)

    def test_decide_many_moves_to_the_fallback_token(self):
        base = reader([(3, [("a", "failure")])])

        def get(path, token, deadline):
            if token == "repo":
                raise brs.Refused(f"GET {path}: HTTP 403")
            return base(path)
        read = brs.token_reader(brs.tokens_of({"GH_TOKEN": "repo", "GH_TOKEN_FALLBACK": "app"}), None, get)
        self.assertEqual(brs.decide_many(args(job=["a"]), PR, now=NOW, read=read), ['red_jobs=["a"]'])
        self.assertEqual(brs.tokens_of({"GH_TOKEN": "repo", "GH_TOKEN_FALLBACK": ""}), ["repo"])

    def test_decide_many_fails_open_and_skips_only_pull_requests(self):
        def boom(path):
            raise RuntimeError("HTTP 403")
        self.assertEqual(brs.decide_many(args(job=["a"]), PR, boom), ["red_jobs=[]"])
        red = reader([(3, [("a", "failure")])])
        self.assertEqual(brs.decide_many(args(job=["a"]), dict(PR, GITHUB_EVENT_NAME="push"), now=NOW, read=red),
                         ["red_jobs=[]"])
        old = reader([(3, [("a", "failure")])], created="2026-11-23T10:00:00Z")
        self.assertEqual(brs.decide_many(args(job=["a"]), PR, now=NOW, read=old), ["red_jobs=[]"])

    def test_decide_many_audit_runs_the_job(self):
        red = reader([(3, [("a", "failure"), ("b", "failure")])])
        self.assertEqual(brs.decide_many(args(job=["a", "b"], audit_percent=100), PR, now=NOW, read=red),
                         ["red_jobs=[]"])

    def test_a_red_past_twelve_skipped_base_runs_still_skips(self):
        """2026-11-25: 462 of 548 base push cargo rows were skipped, so 12 runs often held no verdict and the PR ran."""
        runs = [(100 - i, [("kit", "skipped")]) for i in range(20)] + [(50, [("kit", "failure")])]
        self.assertEqual(brs.decide(args(runs=12), PR, now=NOW, read=reader(runs)), ["base_red=false"])
        self.assertEqual(brs.decide(args(runs=60), PR, now=NOW, read=reader(runs))[0], "base_red=true")

    def test_a_failed_read_keeps_the_verdicts_already_read(self):
        base = reader([(5, [("a", "failure")]), (4, [("b", "success")])])

        def read(path):
            if "/runs/4/" in path:
                raise TimeoutError("deadline")
            return base(path)
        self.assertEqual(brs.decide_many(args(job=["a", "b"]), PR, now=NOW, read=read), ['red_jobs=["a"]'])

        def none_found(path):
            if "/runs/" in path and "/workflows/" not in path:
                raise TimeoutError("deadline")
            return base(path)
        self.assertEqual(brs.decide_many(args(job=["a"]), PR, now=NOW, read=none_found), ["red_jobs=[]"])

    def test_cmux_next_cargo_reads_past_the_skipped_base_runs(self):
        with open(os.path.join(WORKFLOWS, "cmux-next.yml"), encoding="utf-8") as fh:
            text = fh.read()
        line = next(x for x in text.splitlines() if 'decide-many --workflow cmux-next.yml' in x)
        runs = int(line.split("--runs ")[1].split()[0])
        # 0.85 ** 12 = 14% of PRs found no verdict; 0.85 ** 40 = 0.15%.
        self.assertGreaterEqual(runs, 40, line)

    def test_get_json_tries_a_slow_or_5xx_read_again(self):
        answers = [TimeoutError("slow"), (502, b"", {}), (200, b'{"ok": 1}', {})]
        calls, pauses = [], []

        def request(req, deadline):
            calls.append(deadline.seconds)
            answer = answers.pop(0)
            if isinstance(answer, Exception):
                raise answer
            return answer
        saved = brs.deadline_http.request
        brs.deadline_http.request = request
        try:
            got = brs.get_json("/x", "t", brs.deadline_http.Deadline(90.0), sleep=pauses.append)
        finally:
            brs.deadline_http.request = saved
        self.assertEqual(got, {"ok": 1})
        self.assertEqual(len(calls), 3)
        self.assertTrue(all(s <= brs.READ_S for s in calls), calls)  # one slow read cannot eat the whole budget
        self.assertEqual(pauses, [2.0, 4.0])

    def test_a_bad_token_401_moves_to_the_fallback(self):
        # cmux#78558 (run 48386417719): BASE_RED_READ_TOKEN answered 401 and github.token was never tried.
        saved = brs.deadline_http.request
        brs.deadline_http.request = lambda req, deadline: (401, b'{"message": "Bad credentials"}', {})
        try:
            with self.assertRaises(brs.Refused):
                brs.get_json("/x", "t", brs.deadline_http.Deadline(90.0), sleep=lambda s: None)
        finally:
            brs.deadline_http.request = saved
        used = []

        def get(path, token, deadline):
            used.append(token)
            if token == "stale":
                raise brs.Refused(f"GET {path}: HTTP 401")
            return {"ok": 1}
        read = brs.token_reader(["stale", "github"], brs.deadline_http.Deadline(90.0), get=get)
        self.assertEqual(read("/x"), {"ok": 1})
        self.assertEqual(used, ["stale", "github"])

    def test_get_json_gives_up_after_its_tries_and_on_a_hard_status(self):
        def request(req, deadline):
            raise TimeoutError("slow")
        saved = brs.deadline_http.request
        brs.deadline_http.request = request
        try:
            with self.assertRaisesRegex(RuntimeError, "slow"):
                brs.get_json("/x", "t", brs.deadline_http.Deadline(90.0), sleep=lambda s: None)
            brs.deadline_http.request = lambda req, deadline: (403, b"", {})
            with self.assertRaisesRegex(RuntimeError, "HTTP 403"):
                brs.get_json("/x", "t", brs.deadline_http.Deadline(90.0), sleep=lambda s: None)
        finally:
            brs.deadline_http.request = saved

    def test_workflows_wire_the_switch_and_full_ci(self):
        wired = {
            "cmux-next-guards.yml": ["tooling-tests"],
            # ci/steps.toml's tooling-tests-N, the job's tt- steps on a feat-cmux-next pull request.
            "pr-pipeline.yml": ["tooling-tests"],
            "cloud-journey-pr.yml": ["journey-staging"],
            "cmux-next.yml": ["cmux-next fast tier (cargo)", "cmux-next generated files"],
        }
        for name, jobs in wired.items():
            with open(os.path.join(WORKFLOWS, name), encoding="utf-8") as fh:
                text = fh.read()
            self.assertIn("scripts/ci/base_red_skip.py decide", text, name)
            for job in jobs:
                self.assertIn(f'--job "{job}"', text, name)
                if job == "cmux-next fast tier (cargo)":  # decide-many: the job reads its own name in the list
                    self.assertIn(f"outputs.base_red_jobs || '[]'), '{job}')", text, name)
            self.assertIn("format('{0}', vars.CI_SKIP_WHILE_BASE_RED) != '0'", text, name)
            self.assertIn("'full-ci'", text, name)
        with open(os.path.join(WORKFLOWS, "cmux-next-ios-kit.yml"), encoding="utf-8") as fh:
            self.assertNotIn("base_red_skip.py", fh.read(), "Leo wants every PR to get a proper kit run")

    # One writer per shared answer: the base push run's saved verdict answers with no API read.
    def entry(self, tmp, name="v.json", **kw):
        e = {"v": 1, "workflow": "w.yml", "job": "kit", "red": True, "url": "run/9", "created_at": "2026-11-23T22:30:00Z"}
        e.update(kw)
        path = os.path.join(tmp, name)
        with open(path, "w", encoding="utf-8") as fh:
            json.dump(e, fh)
        return path

    def no_read(self, path):
        raise AssertionError(f"read {path} on a cache hit")

    def test_a_fresh_cached_verdict_answers_with_no_read(self):
        with tempfile.TemporaryDirectory() as tmp:
            out = brs.decide(args(cached=[self.entry(tmp)]), PR, now=NOW, read=self.no_read)
            self.assertEqual(out, ["base_red=true", "base_run=run/9"])
            out = brs.decide(args(cached=[self.entry(tmp, red=False)]), PR, now=NOW, read=self.no_read)
            self.assertEqual(out, ["base_red=false"])

    def test_a_cached_red_is_still_audited(self):
        with tempfile.TemporaryDirectory() as tmp:
            out = brs.decide(args(audit_percent=100, cached=[self.entry(tmp)]), PR, now=NOW, read=self.no_read)
            self.assertEqual(out, ["base_red=false", "base_run=run/9"])

    def test_push_runs_never_skip_on_a_cached_red(self):
        with tempfile.TemporaryDirectory() as tmp:
            env = dict(PR, GITHUB_EVENT_NAME="push")
            self.assertEqual(brs.decide(args(cached=[self.entry(tmp)]), env, now=NOW, read=self.no_read),
                             ["base_red=false"])

    def test_stale_foreign_or_broken_cache_reads_the_api(self):
        api = reader([(3, [("kit", "success")])])
        with tempfile.TemporaryDirectory() as tmp:
            broken = os.path.join(tmp, "broken.json")
            with open(broken, "w", encoding="utf-8") as fh:
                fh.write("{not json")
            for bad in (self.entry(tmp, created_at="2026-11-23T20:00:00Z"),  # past --cached-max-age-hours (2)
                        self.entry(tmp, created_at="2026-11-24T02:00:00Z"),  # from the future
                        self.entry(tmp, workflow="other.yml"), self.entry(tmp, job="other"),
                        self.entry(tmp, v=2), self.entry(tmp, red="yes"), self.entry(tmp, created_at="nope"),
                        os.path.join(tmp, "missing.json"), broken):
                self.assertEqual(brs.decide(args(cached=[bad]), PR, now=NOW, read=api), ["base_red=false"], bad)
            # --max-age-hours under the cache bound bounds the cache too, and so does --cached-max-age-hours.
            old = self.entry(tmp, created_at="2026-11-23T22:00:00Z")
            self.assertEqual(brs.decide(args(cached=[old], max_age_hours=0.5), PR, now=NOW, read=api),
                             ["base_red=false"])
            self.assertEqual(brs.decide(args(cached=[old], cached_max_age_hours=0.5), PR, now=NOW, read=api),
                             ["base_red=false"])

    def test_decide_many_reads_only_when_the_cache_misses_a_job(self):
        paths = []

        def api(path):
            paths.append(path)
            return reader([(3, [("a", "failure"), ("b", "failure")])])(path)
        with tempfile.TemporaryDirectory() as tmp:
            a = self.entry(tmp, "a.json", job="a", red=False)
            b = self.entry(tmp, "b.json", job="b")
            out = brs.decide_many(args(job=["a", "b"], cached=[a, b]), PR, now=NOW, read=self.no_read)
            self.assertEqual(out, ['red_jobs=["b"]'])
            out = brs.decide_many(args(job=["a", "b"], cached=[a]), PR, now=NOW, read=api)
            self.assertEqual(out, ['red_jobs=["b"]'], "a's cached green holds; b is read")
            self.assertTrue(paths)

    def test_record_writes_a_decided_result_only(self):
        env = {"GITHUB_REPOSITORY": "o/r", "GITHUB_RUN_ID": "9", "GITHUB_SERVER_URL": "https://github.com"}
        with tempfile.TemporaryDirectory() as tmp:
            out = os.path.join(tmp, "d", "v.json")
            for result in ("skipped", "cancelled", ""):
                brs.record(argparse.Namespace(workflow="w.yml", job="kit", result=result, out=out), env, NOW)
                self.assertFalse(os.path.exists(out), result)
            brs.record(argparse.Namespace(workflow="w.yml", job="kit", result="failure", out=out), env, NOW)
            with open(out, encoding="utf-8") as fh:
                e = json.load(fh)
            self.assertEqual(e, {"v": 1, "workflow": "w.yml", "job": "kit", "red": True,
                                 "url": "https://github.com/o/r/actions/runs/9", "created_at": "2026-11-23T23:00:00Z"})
            self.assertEqual(brs.decide(args(cached=[out]), PR, now=NOW, read=self.no_read)[0], "base_red=true")

    def test_tooling_tests_has_one_writer_and_its_readers_restore_it(self):
        with open(os.path.join(WORKFLOWS, "cmux-next-guards.yml"), encoding="utf-8") as fh:
            guards = fh.read()
        self.assertIn("base_red_skip.py record --workflow cmux-next-guards.yml --job tooling-tests", guards)
        self.assertIn("key: base-red-v1-cmux-next-guards-tooling-tests-${{ github.run_id }}-${{ github.run_attempt }}",
                      guards)
        for name in ("cmux-next-guards.yml", "pr-pipeline.yml", "cmux-next-pr-pipeline-linux-batch.yml"):
            with open(os.path.join(WORKFLOWS, name), encoding="utf-8") as fh:
                text = fh.read()
            self.assertIn("restore-keys: base-red-v1-cmux-next-guards-tooling-tests-", text, name)
            self.assertIn("--cached .base-red-verdict/tooling-tests.json", text, name)

    def test_base_verdicts_fetches_multiple_events_concurrently_and_rotates_tokens_once(self):
        import concurrent.futures
        import threading
        barrier = threading.Barrier(2, timeout=5.0)

        def fake_read(path):
            if "event=push" in path:
                barrier.wait()
                return {"workflow_runs": [{"id": 10, "created_at": "2026-11-23T22:50:00Z", "html_url": "u/10"}]}
            if "event=workflow_dispatch" in path:
                barrier.wait()
                return {"workflow_runs": [{"id": 11, "created_at": "2026-11-23T22:55:00Z",
                                           "display_title": "cmux-next base tier", "html_url": "u/11"}]}
            if "/runs/11/jobs" in path:
                return {"jobs": [{"name": "gen", "conclusion": "failure", "html_url": "u/11/j"}]}
            return {"jobs": [{"name": "gen", "conclusion": "success", "html_url": "u/10/j"}]}

        got = brs.base_verdicts(
            "o/r", "w.yml", ["gen"], "feat-cmux-next", 5, fake_read, now=NOW,
            events=("push", "workflow_dispatch"), dispatch_title="cmux-next base tier",
        )
        self.assertEqual(got, {"gen": (True, "u/11/j")})

        # Concurrent 403s on token 0 advance token_reader only once so fallback token 1 is used.
        rot_barrier = threading.Barrier(2, timeout=5.0)
        seen = []
        lock = threading.Lock()

        def fake_get(path, token, deadline):
            with lock:
                seen.append(token)
            if token == "t0":
                rot_barrier.wait()
                raise brs.Refused("403")
            return {"path": path}

        tr = brs.token_reader(["t0", "t1"], brs.deadline_http.Deadline(30.0), get=fake_get)
        with concurrent.futures.ThreadPoolExecutor(max_workers=2) as ex:
            res = list(ex.map(tr, ["/a", "/b"]))
        self.assertEqual(res, [{"path": "/a"}, {"path": "/b"}])
        self.assertEqual(seen.count("t0"), 2)
        self.assertEqual(seen.count("t1"), 2)


if __name__ == "__main__":
    unittest.main()
