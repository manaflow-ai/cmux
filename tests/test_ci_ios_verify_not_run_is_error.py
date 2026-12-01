#!/usr/bin/env python3
"""A simulator step the controller never took is `error` (did not run), not a test `fail`. cmux#65607's two
ios-flows proofs posted "AppReviewGateUITests failed" after 24 s and 58 s with no step id, so its lane chased a UI
test red that never ran; the gate now posts `error` with the reason and the rerun, and a placed step that exits
non-zero still fails."""
import sys
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts" / "ci"))
import ios_verify  # noqa: E402
import proof_record  # noqa: E402

STEP = {"name": "sim 1/1: test ui=AppReviewGateUITests", "mode": "test", "worker": None,
        "args": ["test", "ui=AppReviewGateUITests", "video"]}


def dispatch(code: int, text: str) -> dict:
    with mock.patch.object(ios_verify, "stream", return_value=(code, text)), \
            mock.patch.object(ios_verify, "xcode_label", return_value=""), \
            mock.patch.object(ios_verify, "sign_in", return_value=""):
        return ios_verify.dispatch_step(dict(STEP), "a" * 40, 65607, False)


def record(runs: list[dict], unjustified: list[str] | None = None) -> dict:
    return {"verdict": ios_verify.verdict(runs, []), "runs": ios_verify.public_runs(runs),
            "visual": {"unjustified": unjustified or []}, "selection": {"flows": ["smoke-launch-sign-in"]}}


class NotRunIsError(unittest.TestCase):
    def test_no_step_id_and_nonzero_exit_is_error_with_reason(self):
        run = dispatch(1, "cmux-ci: submitting\ncmux-ci: controller HTTP 409: no simulator host free\n")
        self.assertEqual(run["result"], "error")
        self.assertIsNone(run["step"])
        self.assertIn("HTTP 409", run["reason"])
        self.assertIn("reason", ios_verify.public_runs([run])[0])

    def test_placed_step_that_exits_nonzero_still_fails(self):
        run = dispatch(65, "cmux-ci: step 9134055714bfcf4134ffdc90 running\n** TEST FAILED **\n")
        self.assertEqual(run["result"], "fail")
        self.assertEqual(run["step"], "9134055714bfcf4134ffdc90")
        self.assertNotIn("reason", run)

    def test_pass_stays_pass(self):
        self.assertEqual(dispatch(0, "cmux-ci: step 694304f17866e34a2c99d717 done\n")["result"], "pass")

    def test_not_run_record_still_blocks_but_gate_says_did_not_run(self):
        rec = record([dispatch(1, "cmux-ci: controller HTTP 409: no simulator host free\n")])
        self.assertEqual(rec["verdict"], "fail")
        state, desc = proof_record.gate(rec, "ios-flows")
        self.assertEqual(state, "error")
        self.assertIn("did not run", desc)
        self.assertIn("rerun `cmux ios verify`", desc)
        self.assertLessEqual(len("Build passed; " + desc), 140)

    def test_a_real_fail_beside_a_not_run_is_failure(self):
        rec = record([dispatch(1, "HTTP 409\n"), dispatch(65, "cmux-ci: step 59effba3facdca001abdaf0e\n")])
        state, desc = proof_record.gate(rec, "ios-flows")
        self.assertEqual(state, "failure")
        self.assertIn("failed", desc)

    def test_unjustified_screens_beside_a_not_run_is_failure(self):
        rec = record([dispatch(1, "HTTP 409\n")], unjustified=["x.png"])
        self.assertEqual(proof_record.gate(rec, "ios-flows")[0], "failure")


if __name__ == "__main__":
    unittest.main()
