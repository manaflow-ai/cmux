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
        # Run 49122283696 (2026-12-13): the resolver took bench-mac-a (least loaded), the step then
        # asked for its bench label too, so only bench-mac-a could ever run it while split-spring
        # steps queued there: "1 online worker(s) can run [bench ...]: 1 busy". The pin fallback
        # could not move it to the other granted Macs, which lack bench.
        workers = {
            "bench-mac-a": {"state": "online", "labels": GRANTED + ["bench"],
                             "telemetry": {"load1": 2.7, "cpu_cores": 12}},
            "granted-mac-a": {"state": "online", "labels": GRANTED,
                                       "telemetry": {"load1": 35.7, "cpu_cores": 12}},
            "granted-mac-b": {"state": "online", "labels": GRANTED, "claim_paused": "runner_job",
                       "telemetry": {"load1": 4.6, "cpu_cores": 12}},
        }
        self.assertEqual(resolve(workers), "granted-mac-a")

    def test_a_bench_only_mac_still_runs_it_when_it_is_the_only_granted_one(self):
        workers = {
            "bench-mac-a": {"state": "online", "labels": GRANTED + ["bench"]},
            "bench-mac-b": {"state": "online", "labels": ["bench", "cores-12"]},
        }
        self.assertEqual(resolve(workers), "bench-mac-a")


def verdict_source(text):
    """The eval step's tail: from reading the step id out of the client's log to `exit "$status"`."""
    tail = text.split('step="$(grep -o -E', 1)
    assert len(tail) == 2, "the eval's verdict tail moved; update this test"
    body = 'step="$(grep -o -E' + tail[1].split('exit "$status"', 1)[0] + 'exit "$status"'
    return textwrap.dedent("          " + body)


def judge(tmp, client_log, status):
    """Run the verdict tail on a client log with a stub client that brings no results.json back."""
    log = Path(tmp) / "client.log"
    log.write_text(client_log)
    (Path(tmp) / "out").mkdir()
    prelude = textwrap.dedent(f"""\
        set -uo pipefail
        log={log}; status={status}; follower=""; out={tmp}/out; gate_py=/nonexistent
        client=true; RUNNER_TEMP={tmp}; GITHUB_STEP_SUMMARY={tmp}/summary; QUEUE_TIMEOUT=600
        WORKER=""; GITHUB_RUN_ID=1; TARGETS=webrtc
        """)
    return subprocess.run(["bash", "-c", prelude + verdict_source(WORKFLOW.read_text())],
                          capture_output=True, text=True)


NO_WORKER = (
    "cmux-ci: step e8e40057aa11bb22cc33dd44 (exclusive)\n"
    "cmux-ci: step e8e40057aa11bb22cc33dd44 failed on no worker: no cores-12+gui-session-v1+measure+"
    "screen-eval-granted worker: no live worker has advertised labels\n"
)


class ScreenStreamEvalVerdict(unittest.TestCase):
    def test_a_step_no_worker_could_take_is_an_infra_fault(self):
        # Run 49099851670 (2026-12-13): the controller had no live worker with the step's labels; the
        # client printed "failed on no worker", nothing was measured, and the job read as a code red
        # ("no results.json came back"), which base-red watching then blamed on the commits.
        import tempfile
        with tempfile.TemporaryDirectory() as tmp:
            done = judge(tmp, NO_WORKER, 1)
        self.assertIn("::error title=infra fault::", done.stdout)
        self.assertIn("failed on no worker", done.stdout)
        self.assertNotIn("title=screen stream eval::no results.json", done.stdout)
        self.assertEqual(done.returncode, 3, done.stdout + done.stderr)

    def test_a_step_that_ran_and_brought_nothing_back_stays_a_failure_of_the_eval(self):
        import tempfile
        log = "cmux-ci: step e8e40057aa11bb22cc33dd44 (exclusive)\ncmux-ci: step e8e40057aa11bb22cc33dd44 done on mac-a\n"
        with tempfile.TemporaryDirectory() as tmp:
            done = judge(tmp, log, 0)
        self.assertIn("::error title=screen stream eval::no results.json came back", done.stdout)
        self.assertNotIn("infra fault", done.stdout)
        self.assertEqual(done.returncode, 2, done.stdout + done.stderr)


if __name__ == "__main__":
    unittest.main()
