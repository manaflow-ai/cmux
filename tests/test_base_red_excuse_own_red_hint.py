"""base_red_excuse names a change's own failing test in a refusal for a log it cannot place (cmux-infra#2226, 2026-12-08:
the refusal said only that the log "does not map one to one onto its steps"). The hint is message text; it excuses nothing."""
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts" / "ci"))
import base_red_excuse as bre  # noqa: E402

LOG = ("job\tsweeps\t2026-12-08T16:00:00.0000000Z ##[error]tools/test_notice.py: FAILED: boom\n"
       "job\ttests\t2026-12-08T16:00:01.0000000Z tools/test_own.py: FAILED: 1 new failing test(s) "
       "(failing at head, not at the merge base): OwnTests.test_real\n")


class OwnRedHint(unittest.TestCase):
    def test_names_the_runners_own_new_failure_only(self):
        hint = bre.own_red_hint(LOG)
        self.assertIn("tools/test_own.py: 1 new failing test(s)", hint)
        self.assertIn("OwnTests.test_real", hint)
        self.assertNotIn("test_notice", hint)

    def test_none_without_one(self):
        self.assertIsNone(bre.own_red_hint("nothing here\n"))

    def test_an_unplaced_refusal_carries_it_and_stays_a_refusal(self):
        @bre.one_judgement
        def judge():
            bre.JUDGEMENT_READS.get()[bre.OWN_RED_HINTS] = {"tests": bre.own_red_hint(LOG)}
            raise bre.Refused(f"not excused: 'tests': {bre.UNPLACED_WHY} (x)")
        with self.assertRaises(bre.Refused) as caught:
            judge()
        self.assertIn("OwnTests.test_real", str(caught.exception))


if __name__ == "__main__":
    unittest.main()
