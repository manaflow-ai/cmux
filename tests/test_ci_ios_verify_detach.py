#!/usr/bin/env python3
"""IOS_VERIFY_DETACH=1: a step without --sign-in goes `cmux-ci run --report-check NAME --detach` and the verify
exits DETACHED_EXIT with nothing posted, instead of holding a mac-gateway runner on the simulator queue. A resumed
verify (cmux-next-ios-verify-auto.yml#resume, on the step's check run) reads the step by its key: a finished one is its
verdict, an open one is never sent again, a cancelled one is sent under a new key."""
import json
import sys
import unittest

import yaml
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))
import ios_verify  # noqa: E402

STEP = {"name": "1/2: kit", "mode": "test", "worker": None, "args": []}
HEAD = "a" * 40
RECEIPT = json.dumps({"id": "b" * 24, "log_url": "u", "report_check": {"repo": "r", "head_sha": HEAD, "name": "n"}})


def key(attempt="1"):
    return ios_verify.step_key(STEP, HEAD, 1, False, attempt)


def dispatch(jobs, out=(0, RECEIPT + "\n"), env=None, detaches=True, step=STEP):
    seen = []

    def stream(cmd, tag, env=None):
        seen.append(cmd)
        return out
    env = {"IOS_VERIFY_DETACH": "1", "IOS_VERIFY_QUEUE_TIMEOUT_S": "3600"} if env is None else env
    with mock.patch.dict(ios_verify.os.environ, env, clear=False), \
            mock.patch.object(ios_verify, "stream", stream), \
            mock.patch.object(ios_verify, "xcode_label", lambda: None), \
            mock.patch.object(ios_verify, "client_detaches", lambda: detaches), \
            mock.patch.object(ios_verify, "head_jobs", lambda head: jobs):
        run = ios_verify.dispatch_step(dict(step), HEAD, 1, False)
    return run, seen


class Detach(unittest.TestCase):
    def test_new_step_is_sent_detached_without_a_queue_bound(self):
        run, seen = dispatch([])
        cmd = seen[0]
        self.assertIn("--detach", cmd)
        self.assertEqual(cmd[cmd.index("--report-check") + 1], "cmux ios verify step 1/2: kit")
        self.assertNotIn("--queue-timeout", cmd)
        self.assertEqual(cmd[cmd.index("--key") + 1], key())
        self.assertEqual((run["result"], run["step"]), ("detached", "b" * 24))

    def test_controller_without_check_runs_waits_and_its_exit_is_the_verdict(self):
        self.assertEqual(dispatch([], out=(0, "cmux-ci: step c0ffee12 (simulator)\n"))[0]["result"], "pass")
        self.assertEqual(dispatch([], out=(1, "cmux-ci: step c0ffee12 (simulator)\nboom\n"))[0]["result"], "fail")
        # No step id: the controller never took it (run_result), so it is not a test red.
        self.assertEqual(dispatch([], out=(1, "boom\n"))[0]["result"], "error")

    def test_open_step_is_not_sent_again(self):
        run, seen = dispatch([{"id": "j1", "step_key": key(), "state": "queued"}])
        self.assertEqual((run["result"], run["step"], seen), ("detached", "j1", []))

    def test_finished_step_is_the_verdict(self):
        ok, seen = dispatch([{"id": "j1", "step_key": key(), "state": "done", "exit_code": 0, "worker": "m4"}])
        self.assertEqual((ok["result"], ok["worker"], seen), ("pass", "m4", []))
        bad = dispatch([{"id": "j1", "step_key": key(), "state": "done", "exit_code": 1}])[0]
        self.assertEqual(bad["result"], "fail")

    def test_newest_job_at_the_key_counts(self):
        jobs = [{"id": "old", "step_key": key(), "state": "done", "exit_code": 1, "created_at": "2026-11-29T01:00:00Z"},
                {"id": "new", "step_key": key(), "state": "running", "created_at": "2026-11-29T02:00:00Z"}]
        self.assertEqual(dispatch(jobs)[0]["step"], "new")

    def test_cancelled_step_is_sent_under_a_new_key(self):
        run, seen = dispatch([{"id": "j1", "step_key": key(), "state": "cancelled"}])
        self.assertEqual(seen[0][seen[0].index("--key") + 1], key("1-resubmit1"))
        self.assertEqual(run["result"], "detached")

    def test_resubmits_are_bounded(self):
        jobs = [{"id": f"j{n}", "step_key": key("1" if n == 0 else f"1-resubmit{n}"), "state": "cancelled"}
                for n in range(ios_verify.RESUBMITS + 1)]
        run, seen = dispatch(jobs)
        self.assertEqual((run["result"], seen), ("fail", []))

    def test_off_old_client_unread_jobs_or_sign_in_keep_the_waiting_path(self):
        cases = [dict(env={"IOS_VERIFY_DETACH": "0", "IOS_VERIFY_QUEUE_TIMEOUT_S": "3600"}),
                 dict(detaches=False), dict(jobs=None)]
        for case in cases:
            jobs = case.pop("jobs", [])
            with self.subTest(case=case), mock.patch.object(ios_verify, "sign_in",
                                                            lambda s: "agent" if s["mode"] == "pair-e2e" else None):
                run, seen = dispatch(jobs, out=(75, "still queued\n"), **case)
                self.assertNotIn("--detach", seen[0])
                self.assertIn("--queue-timeout", seen[0])
                self.assertEqual(run["result"], "queued")

    def test_sign_in_step_waits_to_the_end_as_the_base_does(self):
        # cmux-ci refuses --detach with --sign-in (the session needs this client), and a signed-in step takes no
        # --queue-timeout (#65950): it is followed to its verdict.
        with mock.patch.object(ios_verify, "sign_in", lambda s: "agent" if s["mode"] == "pair-e2e" else None):
            run, seen = dispatch([], out=(0, "ok\n"), step={**STEP, "mode": "pair-e2e"})
        self.assertNotIn("--detach", seen[0])
        self.assertNotIn("--queue-timeout", seen[0])
        self.assertIn("--sign-in", seen[0])
        self.assertEqual(run["result"], "pass")

    def test_check_names_are_allowed(self):
        for name in ("1/2: kit", "pair e2e #3 [sim]", "x" * 200, "!!!"):
            self.assertRegex(ios_verify.report_check_name({"name": name}), ios_verify.REPORT_CHECK_NAME)
            self.assertTrue(ios_verify.report_check_name({"name": name}).startswith(ios_verify.REPORT_CHECK_PREFIX))

    def test_receipt_is_read_from_mixed_output(self):
        text = "cmux-ci: step x detached\n" + RECEIPT + "\n"
        self.assertEqual(ios_verify.detach_receipt(text)["id"], "b" * 24)
        self.assertIsNone(ios_verify.detach_receipt("{not json\n"))


class Workflows(unittest.TestCase):
    def test_auto_detaches_and_76_is_green(self):
        text = (ROOT / ".github/workflows/cmux-next-ios-verify-auto.yml").read_text()
        self.assertIn('IOS_VERIFY_DETACH: "1"', text)
        self.assertIn('[[ "$rc" == 76 ]]', text)
        self.assertEqual(ios_verify.DETACHED_EXIT, 76)

    def test_resume_matches_the_check_name_and_dispatches_verify(self):
        # cmux-next-ios-verify-resume.yml folded into the verify workflow as its resume job (CI v2 row 3).
        wf = yaml.safe_load((ROOT / ".github/workflows/cmux-next-ios-verify-auto.yml").read_text())
        self.assertIn("check_run", wf.get(True) or wf.get("on"))
        self.assertIn("github.event_name == 'check_run'", wf["jobs"]["resume"]["if"])
        text = yaml.safe_dump(wf["jobs"]["resume"], width=10**6)
        self.assertIn(f"startsWith(github.event.check_run.name, '{ios_verify.REPORT_CHECK_PREFIX}')", text)
        self.assertIn("gh workflow run cmux-next-ios-verify-auto.yml", text)
        self.assertIn("--ref feat-cmux-next", text)


if __name__ == "__main__":
    unittest.main()
