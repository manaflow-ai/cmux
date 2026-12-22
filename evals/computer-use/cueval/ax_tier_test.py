# SPDX-License-Identifier: MIT
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from cueval import ax_ocr, ax_summary, ax_tier  # noqa: E402

PRESS = ax_tier.Task("press", None, {"save": 1})


def judge(counts, said=True, leaks="", task=PRESS):
    return ax_tier.judge(task, None, task.expect, {"counts": counts, "values": {}}, {"said_ok": said}, leaks)


class JudgeTests(unittest.TestCase):
    def test_the_app_decides_not_the_reply(self):
        self.assertTrue(judge({"save": 1})["ok"])
        lied = judge({}, said=True)
        self.assertEqual((lied["ok"], lied["false_success"], lied["false_error"]), (False, True, False))
        denied = judge({"save": 1}, said=False)
        self.assertEqual((denied["ok"], denied["false_success"], denied["false_error"]), (True, False, True))

    def test_twice_elsewhere_or_leaked_is_a_failure(self):
        self.assertEqual(judge({"save": 2})["double"], {"save": 2})
        self.assertEqual(judge({"save": 1, "flag": 1})["wrong"], {"flag": 1})
        for bad in (judge({"save": 2}), judge({"save": 1, "flag": 1}), judge({"save": 1}, leaks="x")):
            self.assertFalse(bad["ok"])


class OcrMatchTests(unittest.TestCase):
    def look(self, frame):
        return {"window": [100, 50, 400, 300], "scale": 2.0, "nodes": [{"h": 1, "pid": 7, "AXRole": "AXButton", "AXTitle": "Save", "frame": frame}],
                "words": {"boxes": [{"text": "Save", "box": [40, 20, 80, 40]}]}}

    def test_a_box_matches_the_element_under_it(self):
        found = ax_ocr.match(self.look([120, 60, 40, 20]), set())[0]
        self.assertEqual((found["at"], found["match"]["error"]), ([140.0, 70.0], 0.0))

    def test_an_element_that_moved_on_is_no_match_but_its_distance_is_kept(self):
        found = ax_ocr.match(self.look([120, 95, 40, 20]), set())[0]
        self.assertIsNone(found["match"])
        self.assertEqual(found["same_text"]["dy"], 35.0)


class SummaryTests(unittest.TestCase):
    def test_newcombe_matches_the_published_example(self):  # 56/70 and 48/80, Newcombe 1998, method 10
        d, low, high = ax_summary.newcombe(56, 70, 48, 80)
        self.assertEqual([round(v, 4) for v in (d, low, high)], [0.2, 0.0524, 0.3339])

    def test_failures_are_named_for_what_fails(self):
        cell = lambda ok: {"n": 12, "ok": ok}
        self.assertEqual([ax_summary.failure_kind(cell(a), cell(b)) for a, b in ((3, 12), (0, 0), (12, 12), (11, 6))], ["pane", "tool", None, "tool"])

    def test_invalid_trials_stay_out_of_the_score(self):
        row = lambda cond, ok, **more: {"client": "ax", "condition": cond, "task": "press", "ok": ok, "total_ms": 1.0, **more}
        got = ax_summary.summarize([row("direct", True), row("direct", False, invalid="alert"), row("standalone", True)])["ax"]["totals"]["all"]
        self.assertEqual((got["direct"]["n"], got["direct"]["ok"], got["direct"]["invalid"]), (1, 1, 1))


if __name__ == "__main__":
    unittest.main()
