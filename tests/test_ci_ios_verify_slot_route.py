#!/usr/bin/env python3
"""`cmux ios verify` runs a test shard on an ios-live slot first (no fleet queue) and falls back to the fleet.

Leo, 2026-11-29, asked for a much faster iOS dev loop ("IMPROVE ALL OF THEM"). The fleet `simulator` queue held `test` steps 215 min p50 while
ios-live slots on the same Macs sat free. A slot result is the step's verdict; no free slot, or a slot that gave no
result line, sends the shard to the fleet as before; pinned runs and pair-e2e never take a slot.
"""
import subprocess
import sys
import tempfile
import unittest
import zipfile
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts" / "ci"))
import ios_verify  # noqa: E402

STEP = {"name": "sim 1/2: test only=A ui=B", "mode": "test", "worker": None,
        "args": ["test", "only=A", "ui=B", "video"]}
HEAD = "a" * 40


def done_line(rc: int, dest: str) -> str:
    return (f"ios-live: test 20261129T020000Z-1 on cmux31/2 at {HEAD[:12]}: test only=A\n"
            f"ios-live: test 20261129T020000Z-1 exit {rc}; waited 0.1 s for the slot, ran 412.0 s; "
            f"end to end 430.2 s; evidence: {dest}\n")


class SlotRoute(unittest.TestCase):
    def run_slot(self, take_rc=0, stream_out=None, stream_rc=0):
        calls = []

        def run(cmd, **kw):
            calls.append(cmd)
            return subprocess.CompletedProcess(cmd, take_rc if cmd[1:3] == ["lease", "take"] else 0, "", "no slot")

        def stream(cmd, tag, env=None, timeout=None):
            calls.append(cmd)
            self.bound = timeout
            self.assertTrue(env["IOS_LIVE_OWNER"].startswith("ios-verify/7/"))
            return stream_rc, stream_out or ""
        with mock.patch.object(ios_verify.subprocess, "run", run), mock.patch.object(ios_verify, "stream", stream):
            return ios_verify.slot_step(dict(STEP), HEAD, 7), calls

    def test_slot_pass_is_the_verdict_and_reads_local_evidence(self):
        with tempfile.TemporaryDirectory() as d:
            rel = Path(d) / "artifacts" / "ios-live-test" / "x"
            rel.mkdir(parents=True)
            with zipfile.ZipFile(rel / "evidence.zip", "w") as z:
                z.writestr("screens/home.png", b"png")
            with mock.patch.object(ios_verify, "REPO_ROOT", Path(d)):
                run, calls = self.run_slot(stream_out=done_line(0, "artifacts/ios-live-test/x"))
            self.assertEqual(run["result"], "pass")
            self.assertEqual(run["route"], "ios-live slot")
            self.assertIsNone(run["step"])
            self.assertEqual(run["worker"], "cmux31")
            self.assertTrue(run["evidence"].endswith("evidence.zip"))
            got = ios_verify.extract(Path(run["evidence"]), Path(d) / "out")
            self.assertEqual([p.name for p in got], ["home.png"])
        test_cmd = next(c for c in calls if "test" in c[1:2])
        self.assertEqual(test_cmd[1:4], ["test", "--ref", HEAD])
        self.assertEqual(test_cmd[4:], STEP["args"])
        self.assertTrue(any(c[1:3] == ["lease", "drop"] for c in calls), "the slot is freed after the run")

    def test_slot_test_failure_fails_not_falls_back(self):
        run, _ = self.run_slot(stream_out=done_line(1, "artifacts/none"))
        self.assertEqual(run["result"], "fail")
        self.assertEqual(run["exit"], 1)

    def test_slot_test_past_its_bound_falls_back(self):
        run, calls = self.run_slot(stream_out="ios-live: test 20261129T020000Z-1 on cmux31/2 at x: test\n",
                                   stream_rc=124)
        self.assertIsNone(run)
        self.assertEqual(self.bound, ios_verify.SLOT_TEST_S)
        self.assertEqual(calls[-1][1:3], ["lease", "drop"])

    def test_lease_drop_timeout_keeps_the_verdict(self):
        # 2026-12-01, cmux#71236: `ios-live lease drop` ran past its 300 s timeout after the test finished, the
        # exception escaped the finally, and the whole proof died with no verdict posted.
        def run(cmd, **kw):
            if cmd[1:3] == ["lease", "drop"]:
                raise subprocess.TimeoutExpired(cmd, 300)
            return subprocess.CompletedProcess(cmd, 0, "", "")

        def stream(cmd, tag, env=None, timeout=None):
            return 0, done_line(1, "artifacts/none")
        with mock.patch.object(ios_verify.subprocess, "run", run), mock.patch.object(ios_verify, "stream", stream):
            got = ios_verify.slot_step(dict(STEP), HEAD, 7)
        self.assertEqual(got["result"], "fail")
        self.assertEqual(got["exit"], 1)

    def test_slot_bound_stops_before_the_job_deadline(self):
        with mock.patch.dict(ios_verify.os.environ, {"JOB_END_EPOCH": "10000"}):
            self.assertEqual(ios_verify.slot_bound(now=10000 - 1200), 1200 - ios_verify.SLOT_LEAVE_S)
            self.assertEqual(ios_verify.slot_bound(now=0), ios_verify.SLOT_TEST_S)
        with mock.patch.dict(ios_verify.os.environ, {"JOB_END_EPOCH": ""}):
            self.assertEqual(ios_verify.slot_bound(), ios_verify.SLOT_TEST_S)

    def test_no_time_left_skips_the_slot(self):
        with mock.patch.object(ios_verify, "slot_bound", lambda: 30):
            run, calls = self.run_slot(stream_out=done_line(0, "x"))
        self.assertIsNone(run)
        self.assertEqual(calls, [])

    def test_stream_kills_the_group_at_its_timeout(self):
        with tempfile.TemporaryDirectory() as d:
            pid = Path(d) / "child.pid"
            t0 = ios_verify.time.monotonic()
            code, _ = ios_verify.stream(["sh", "-c", f"sleep 30 & echo $! > {pid}; echo started; wait"], "t",
                                        timeout=1)
            self.assertEqual(code, 124)
            self.assertLess(ios_verify.time.monotonic() - t0, 10)
            child = int(pid.read_text())
            for _ in range(50):
                try:
                    ios_verify.os.kill(child, 0)
                except ProcessLookupError:
                    break
                ios_verify.time.sleep(0.1)
            else:
                self.fail("the timed-out command's child kept running")
        self.assertEqual(ios_verify.stream(["sh", "-c", "exit 3"], "t", timeout=30)[0], 3)

    def test_no_free_slot_falls_back(self):
        run, calls = self.run_slot(take_rc=1)
        self.assertIsNone(run)
        self.assertFalse(any("test" in c[1:2] for c in calls))

    def test_no_result_line_falls_back(self):
        run, calls = self.run_slot(stream_out="ios-live: test-start failed on cmux31/2\n", stream_rc=1)
        self.assertIsNone(run)
        self.assertTrue(any(c[1:3] == ["lease", "drop"] for c in calls))

    def test_pair_e2e_never_takes_a_slot(self):
        self.assertIsNone(ios_verify.slot_step({**STEP, "mode": "pair-e2e"}, HEAD, 7))

    def test_run_step_routes(self):
        fleet = {"result": "pass", "tail": "", "via": "fleet"}
        slot = {"result": "pass", "route": "ios-live slot"}
        with mock.patch.object(ios_verify, "dispatch_step", lambda *a: dict(fleet)), \
                mock.patch.object(ios_verify, "slot_step", lambda *a: dict(slot)):
            self.assertEqual(ios_verify.run_step(dict(STEP), HEAD, 7, False, via="auto")["route"], "ios-live slot")
            self.assertEqual(ios_verify.run_step(dict(STEP), HEAD, 7, False, via="fleet")["via"], "fleet")
            pinned = {**STEP, "worker": "cmux28"}
            self.assertEqual(ios_verify.run_step(pinned, HEAD, 7, False, via="auto")["via"], "fleet")
            self.assertEqual(ios_verify.run_step(dict(STEP), HEAD, 7, True, via="slot")["via"], "fleet")
        with mock.patch.object(ios_verify, "dispatch_step", lambda *a: dict(fleet)), \
                mock.patch.object(ios_verify, "slot_step", lambda *a: None):
            self.assertEqual(ios_verify.run_step(dict(STEP), HEAD, 7, False, via="auto")["via"], "fleet")

    def test_via_mode(self):
        self.assertEqual(ios_verify.via_mode(None, {}), "auto")
        self.assertEqual(ios_verify.via_mode(None, {"CMUX_IOS_VERIFY_VIA": "fleet"}), "fleet")
        self.assertEqual(ios_verify.via_mode("slot", {"CMUX_IOS_VERIFY_VIA": "fleet"}), "slot")
        self.assertEqual(ios_verify.via_mode(None, {"CMUX_IOS_VERIFY_VIA": "bogus"}), "auto")

    def test_public_record_drops_the_local_evidence_path(self):
        runs = ios_verify.public_runs([{"name": "x", "evidence": "/Users/me/x.zip", "worker": "cmux31", "tail": "t"}])
        self.assertEqual(runs, [{"name": "x"}])


if __name__ == "__main__":
    unittest.main()
