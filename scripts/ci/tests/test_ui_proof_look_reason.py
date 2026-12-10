"""ui_proof_verdict.look_reason names why a look stopped, not a step that only reported it (#78469, 2026-12-09:
the fleet refused to build a head that did not compile, and the status said the pictures were not unpacked)."""
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import ui_proof_verdict  # noqa: E402


class LookReasonTests(unittest.TestCase):
    def test_a_failed_stage_names_the_workers_stop(self) -> None:
        stop = ("hot-verify-ci: the look stopped on cmux38 with no receipt: app build: cmux-ci: controller HTTP 409: "
                "commit 477c0f87fa23 does not compile")
        why = ui_proof_verdict.look_reason({"TAR": "true", "STAGE_OUTCOME": "failure", "STOP": stop})
        self.assertTrue(why.startswith("the look stopped on cmux38"), why)
        self.assertIn("does not compile", why)

    def test_a_failed_stage_with_no_stop_keeps_the_old_reason(self) -> None:
        why = ui_proof_verdict.look_reason({"TAR": "true", "STAGE_OUTCOME": "failure"})
        self.assertEqual(why, "the look's pictures were not unpacked")

    def test_a_long_stop_is_cut(self) -> None:
        why = ui_proof_verdict.look_reason({"STAGE_OUTCOME": "failure", "STOP": "x" * 900})
        self.assertEqual(len(why), 400)


if __name__ == "__main__":
    unittest.main()
