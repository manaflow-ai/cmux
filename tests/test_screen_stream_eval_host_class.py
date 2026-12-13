"""The screen stream eval measures only on a Mac that can hold its encode budget.

The eval's pin is a preference: after pin_fallback_after (10 min) the controller moves the
step to any worker carrying the step's labels. Run 48535175239 (2026-12-10) moved twice and
ended on a 10-core Mac, which read encode p50 8.086 ms over its 8 ms budget (it read 8.11 ms
in 46369404573), where 12-core Macs read 6.7 to 7.3 ms. So the step asks for the cores-12
label, and a fallback can never land the measurement on a smaller Mac.
"""

from pathlib import Path
import json
import re
import subprocess
import sys
import textwrap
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


def resolver_source(text):
    """The empty-worker resolver: the python block after `if [ -z "$WORKER" ]; then`."""
    tail = text.split('if [ -z "$WORKER" ]; then', 1)[1]
    body = re.search(r"python3 -I -c '\n(.*?)\n\s*' \"\$TARGETS\"", tail, re.S)
    assert body, "the eval's resolver moved; update this test"
    return textwrap.dedent(body.group(1))


def resolve(workers, targets="rd,webrtc"):
    done = subprocess.run(
        [sys.executable, "-I", "-c", resolver_source(WORKFLOW.read_text()), targets],
        input=json.dumps(workers), capture_output=True, text=True, check=True,
    )
    return done.stdout.strip()


GRANTED = ["measure", "gui-session-v1", "cores-12", "screen-eval-granted"]


class ScreenStreamEvalResolver(unittest.TestCase):
    def test_a_bench_only_mac_is_resolved_last(self):
        # Run 49122283696 (2026-12-13): the resolver took cmux18-bench (least loaded), the step then
        # asked for its bench label too, so only cmux18-bench could ever run it while split-spring
        # steps queued there: "1 online worker(s) can run [bench ...]: 1 busy". The pin fallback
        # could not move it to the other granted Macs, which lack bench.
        workers = {
            "cmux18-bench": {"state": "online", "labels": GRANTED + ["bench"],
                             "telemetry": {"load1": 2.7, "cpu_cores": 12}},
            "cmuxs-Mac-mini-4.local": {"state": "online", "labels": GRANTED,
                                       "telemetry": {"load1": 35.7, "cpu_cores": 12}},
            "cmux19": {"state": "online", "labels": GRANTED, "claim_paused": "runner_job",
                       "telemetry": {"load1": 4.6, "cpu_cores": 12}},
        }
        self.assertEqual(resolve(workers), "cmuxs-Mac-mini-4.local")

    def test_a_bench_only_mac_still_runs_it_when_it_is_the_only_granted_one(self):
        workers = {
            "cmux18-bench": {"state": "online", "labels": GRANTED + ["bench"]},
            "cmux20-bench": {"state": "online", "labels": ["bench", "cores-12"]},
        }
        self.assertEqual(resolve(workers), "cmux18-bench")


if __name__ == "__main__":
    unittest.main()
