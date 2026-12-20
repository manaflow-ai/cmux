# SPDX-License-Identifier: MIT
"""The repeat metric must preserve tool identity across mixed-engine traces."""
import sys
import unittest
from pathlib import Path

if __package__:
    from .metrics import annotate_repeats, trial_summary
else:  # Changed-test CI runs this file directly.
    sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
    from cueval.metrics import annotate_repeats, trial_summary


def call(name, **args):
    return {"name": name, "args": args}


class RepeatMetricsTests(unittest.TestCase):
    def repeats(self, calls):
        annotate_repeats(calls)
        return [c.get("repeat", False) for c in calls]

    def test_same_driver_repeat_through_observation(self):
        calls = [call("cmux.cu_click", window_id="1", element_id="2"),
                 call("cmux.cu_get_ui_tree", window_id="1"),
                 call("mcp__cmux__cu_click", element_id="2", window_id="1")]
        self.assertEqual(self.repeats(calls), [False, False, True])
        self.assertEqual(trial_summary(calls, [])["repeats"], 1)

    def test_driver_and_target_identity(self):
        calls = [call("cmux.cu_click", window_id="1"),
                 call("cua_driver.click", window_id="1"),
                 call("cua_driver.click", window_id="1", machine="other"),
                 call("cua_driver.click", window_id="1", machine="other"),
                 call("cua_driver.click", window_id="2", machine="other")]
        self.assertEqual(self.repeats(calls), [False, False, False, True, False])

    def test_opaque_and_browser_calls_break_repeat_chain(self):
        calls = [call("cmux.cu_click", window_id="1"), call("cmux.cmux_exec"),
                 call("cmux.cu_click", window_id="1"), call("cmux.browser_repl_eval"),
                 call("cmux.cu_click", window_id="1"), call("unknown.unknown"),
                 call("cmux.cu_click", window_id="1")]
        self.assertEqual(self.repeats(calls), [False] * len(calls))

    def test_other_driver_observation_breaks_repeat_chain(self):
        calls = [call("cmux.cu_click", window_id="1"),
                 call("cua_driver.get_ui_tree", window_id="1"),
                 call("cmux.cu_click", window_id="1")]
        self.assertEqual(self.repeats(calls), [False] * len(calls))

    def test_scripted_unqualified_calls_remain_supported(self):
        calls = [call("click", window_id="1"), call("screenshot", window_id="1"),
                 call("click", window_id="1")]
        self.assertEqual(self.repeats(calls), [False, False, True])

    def test_reannotation_clears_stale_nonacting_flag(self):
        calls = [dict(call("cmux.browser_repl_eval"), repeat=True)]
        self.assertEqual(self.repeats(calls), [False])
        self.assertEqual(trial_summary(calls, [])["repeats"], 0)


if __name__ == "__main__":
    unittest.main()
