"""The screen stream eval measures only on a Mac that can hold its encode budget.

The eval's pin is a preference: after pin_fallback_after (10 min) the controller moves the
step to any worker carrying the step's labels. Run 48535175239 (2026-12-10) moved twice and
ended on a 10-core Mac, which read encode p50 8.086 ms over its 8 ms budget; the twin run
48535180314 on the same commit passed. The 12-core Macs read 6.7 to 7.3 ms. So the step asks
for the cores-12 label, and a fallback can never land the measurement on a smaller Mac.
"""

from pathlib import Path
import re
import unittest

WORKFLOW = Path(__file__).resolve().parents[1] / ".github/workflows/screen-stream-eval.yml"


class ScreenStreamEvalHostClass(unittest.TestCase):
    def test_eval_step_requires_the_measured_host_class(self):
        text = WORKFLOW.read_text()
        run = re.search(r'"\$client" run --class exclusive --measurement[^\n]*', text)
        self.assertIsNotNone(run, "the eval's fleet run line moved; update this test")
        labels = set(re.findall(r"--label ([\w-]+)", run.group(0)))
        self.assertIn(
            "cores-12",
            labels,
            "a pin fallback may move the eval to a 10-core Mac that reads encode over budget",
        )


if __name__ == "__main__":
    unittest.main()
