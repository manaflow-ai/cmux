"""The screen stream eval measures only on a Mac that can hold its encode budget.

The eval's pin is a preference: after pin_fallback_after (10 min) the controller moves the
step to any worker carrying the step's labels. Run 48535175239 (2026-12-10) moved twice and
ended on a 10-core Mac, which read encode p50 8.086 ms over its 8 ms budget (it read 8.11 ms
in 46369404573), where 12-core Macs read 6.7 to 7.3 ms. So the step asks for the cores-12
label, and a fallback can never land the measurement on a smaller Mac.
"""

from pathlib import Path
import json
import os
import re
import subprocess
import sys
import tempfile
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


def run_until_submit(workers, targets, *, fail_filtered=False, status=0, worker=""):
    """The eval step's shell from checking the named worker to its submit, against a client that lists `workers`
    (None: the list cannot be read). Returns (exit code, output, whether it went on to a Mac)."""
    text = WORKFLOW.read_text()
    start = text.index('          if [ -n "$WORKER" ]; then\n')
    end = text.index("          target=()\n", start)
    # GitHub strips the block scalar's own 10 spaces; the python bodies inside rely on it.
    body = "\n".join(line[10:] if line.startswith(" " * 10) else line for line in text[start:end].splitlines())
    with tempfile.TemporaryDirectory() as tmp:
        listing = Path(tmp) / "workers.json"
        client = Path(tmp) / "cmux-ci"
        if workers is None:
            client.write_text("#!/bin/bash\nexit 3\n")
        else:
            listing.write_text(json.dumps(workers))
            filtered = Path(tmp) / "gui.json"
            gui = workers
            if isinstance(workers, dict):
                gui = {k: w for k, w in workers.items() if isinstance(w, dict)
                       and isinstance(w.get("labels"), (str, list)) and "gui-session-v1" in w["labels"]}
            filtered.write_text(json.dumps(gui))
            lookup = "exit 3" if fail_filtered else f'cat "{filtered}"'
            client.write_text(f'#!/bin/bash\nif [[ "$*" == *"--label"* ]]; then {lookup}; '
                              f'else cat "{listing}"; fi\nexit {status}\n')
        client.chmod(0o755)
        summary = Path(tmp) / "summary"
        script = f'set -uo pipefail\nclient="{client}"; TARGETS="{targets}"\n{body}\necho "GOES ON"\n'
        done = subprocess.run(["bash", "-c", script], capture_output=True, text=True,
                              env={**os.environ, "WORKER": worker, "GITHUB_STEP_SUMMARY": str(summary)})
        said = summary.read_text() if summary.exists() else ""
        return done.returncode, done.stdout + said, "GOES ON" in done.stdout


class NoMacForTheIPhoneViewer(unittest.TestCase):
    MAC = {"mac-a": {"labels": GRANTED, "state": "online"}}
    PHONE_MAC = {"mac-b": {"labels": GRANTED + ["simulator"], "state": "online"}}

    def test_it_says_so_and_ends_with_no_verdict(self):
        code, said, went_on = run_until_submit(self.MAC, "iphone-sim")
        self.assertEqual((code, went_on), (0, False), said)
        self.assertIn("::warning title=screen stream eval::not measured", said)
        self.assertIn("Not measured, no verdict", said)

    def test_a_mac_with_every_label_is_measured_on(self):
        code, said, went_on = run_until_submit(self.PHONE_MAC, "iphone-sim")
        self.assertEqual((code, went_on), (0, True), said)
        self.assertIn("mac-b", said)

    def test_an_unreadable_worker_list_is_no_proof_of_no_mac(self):
        for workers in (None, {}):
            self.assertTrue(run_until_submit(workers, "iphone-sim")[2], workers)

    def test_filtered_lookup_failure_cannot_hide_an_eligible_mac(self):
        code, said, went_on = run_until_submit(self.PHONE_MAC, "iphone-sim", fail_filtered=True)
        self.assertEqual((code, went_on), (0, True), said)
        self.assertIn("mac-b", said)

    def test_only_a_successful_worker_map_can_establish_no_mac(self):
        for workers, status in ((self.MAC, 3), (["invalid"], 0)):
            with self.subTest(workers=workers, status=status):
                self.assertTrue(run_until_submit(workers, "iphone-sim", status=status)[2])

    def assert_submit_fallback(self, workers, worker=""):
        code, said, went_on = run_until_submit(workers, "iphone-sim", worker=worker)
        self.assertEqual((code, went_on), (0, True), said)
        self.assertNotIn("no verdict", said)
        self.assertEqual(said, run_until_submit(None, "iphone-sim", worker=worker)[1])

    def test_an_error_object_is_not_a_worker_list(self):
        self.assert_submit_fallback({"error": {"code": "unavailable"}})

    def test_malformed_online_records_keep_the_submit_fallback(self):
        self.assert_submit_fallback({"": {"labels": GRANTED}})
        self.assert_submit_fallback({"mac-a": {"state": None, "labels": GRANTED}})
        self.assert_submit_fallback({"mac-a": {"pool": ["invalid"], "labels": GRANTED}})

    def test_every_worker_needs_a_list_of_string_labels(self):
        for row in ({"state": "online"}, {"labels": None}, {"labels": 1}, {"labels": ["measure", 12]}, None):
            with self.subTest(row=row):
                self.assert_submit_fallback({"mac-a": row})
                self.assert_submit_fallback({**self.MAC, "mac-b": row})

    def test_a_string_cannot_supply_labels_by_substring(self):
        workers = {"mac-a": {"labels": " ".join(GRANTED + ["simulator"])}}
        for worker in ("", "mac-a"):
            with self.subTest(worker=worker):
                self.assert_submit_fallback(workers, worker=worker)

    def test_offline_and_reserved_workers_do_not_hide_an_eligible_mac(self):
        labels = GRANTED + ["simulator"]
        workers = {"mac-1": {"state": "offline", "labels": labels},
                   "mac-2": {"pool": "reserved", "labels": labels}, **self.PHONE_MAC}
        self.assertEqual(resolve(workers, "iphone-sim"), "mac-b")

    def test_a_valid_named_worker_keeps_its_pin(self):
        code, said, went_on = run_until_submit(self.PHONE_MAC, "iphone-sim", worker="mac-b")
        self.assertEqual((code, went_on), (0, True), said)
        self.assertNotIn("resolving a granted worker", said)
        self.assertNotIn("resolved the granted worker", said)

    def test_a_simulator_without_a_gui_session_is_ineligible(self):
        workers = {"mac-c": {"labels": ["simulator", "measure", "cores-12", "screen-eval-granted"]}}
        self.assertFalse(run_until_submit(workers, "iphone-sim")[2])

    def test_a_run_with_rd_keeps_its_budget_gate(self):
        self.assertTrue(run_until_submit(self.MAC, "rd,iphone-sim")[2])
        self.assertTrue(run_until_submit({"mac-c": {"labels": ["measure"]}}, "rd,webrtc")[2])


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


    def test_screen_stream_eval_builds_preflight_before_grants_and_heavy_tools_after(self) -> None:
        harness = (Path(__file__).resolve().parents[1] / "scripts/measure/screen-stream-eval.sh").read_text()
        lines = harness.splitlines()
        preflight_idx = next(i for i, l in enumerate(lines) if 'swiftc -O -o "$EVAL_BIN/screen-eval-preflight"' in l)
        grants_idx = next(i for i, l in enumerate(lines) if 'SCREEN-STREAM-EVAL-GRANTS' in l)
        granted_step_idx = next(i for i, l in enumerate(lines) if 'if [[ -n "$granted_step" ]]; then' in l)
        heavy_idx = next(i for i, l in enumerate(lines) if 'for tool in scene ocr marker-locate; do' in l)
        self.assertLess(preflight_idx, grants_idx, "preflight must compile before grant check")
        self.assertLess(grants_idx, heavy_idx, "heavy Swift tools must compile after grant check")
        self.assertLess(granted_step_idx, heavy_idx, "granted-step= must not compile unused scene/ocr/marker tools")


if __name__ == "__main__":
    unittest.main()
