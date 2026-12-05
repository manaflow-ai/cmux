#!/usr/bin/env python3
"""scripts/ci/fast_gates_runner.py and its wiring: pr-router.yml picks the fast gates' Linux label once per head from
the controller's cached summary, and only the gate jobs that never ask the controller read it."""
from __future__ import annotations

import importlib.util
import io
import json
import os
import re
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
SPEC = importlib.util.spec_from_file_location("fast_gates_runner", ROOT / "scripts/ci/fast_gates_runner.py")
fgr = importlib.util.module_from_spec(SPEC)
sys.modules["fast_gates_runner"] = fgr
SPEC.loader.exec_module(fgr)

REPO = "manaflow-ai/cmux"
OVER = "blacksmith-4vcpu-ubuntu-2404"


def summary(owned_queued: int, over_queued: int = 0, over_running: int = 0, age: object = 0, extra=()) -> dict:
    rows = [
        {"repo": REPO, "labels": ["cmux-linux"], "queued": owned_queued, "in_progress": 19},
        {"repo": REPO, "labels": ["cmux-linux", "cmux-has-netem"], "queued": 500, "in_progress": 2},
        {"repo": REPO, "labels": [OVER], "queued": over_queued, "in_progress": over_running},
        # Another repository's jobs on the overflow label are not this repository's load.
        {"repo": "manaflow-ai/cmuxterm-hq", "labels": [OVER], "queued": 13, "in_progress": 60},
        *extra,
    ]
    return {"source_age_s": age, "rows": rows}


class Decide(unittest.TestCase):
    def test_long_queue_under_cap_moves(self):
        label, why = fgr.decide(summary(777, 1, 4), OVER, REPO)
        self.assertEqual(label, OVER, why)
        self.assertIn("777 queued on cmux-linux", why)
        self.assertIn("5 of manaflow-ai/cmux's jobs", why)

    def test_switch_off_keeps_owned(self):
        self.assertEqual(fgr.decide(summary(777), "", REPO)[0], "")
        self.assertEqual(fgr.decide(summary(777), "  ", REPO)[0], "")

    def test_short_queue_keeps_owned(self):
        self.assertEqual(fgr.decide(summary(fgr.QUEUE_FLOOR), OVER, REPO)[0], "")
        self.assertEqual(fgr.decide(summary(fgr.QUEUE_FLOOR + 1), OVER, REPO)[0], OVER)

    def test_capability_labels_do_not_count_as_owned_queue(self):
        # 500 queued on cmux-linux + cmux-has-netem: the overflow cannot take those, so they do not open it.
        self.assertEqual(fgr.decide(summary(10), OVER, REPO)[0], "")

    def test_cap_counts_queued_and_running(self):
        self.assertEqual(fgr.decide(summary(777, 10, fgr.CAP - 10), OVER, REPO)[0], "")
        self.assertEqual(fgr.decide(summary(777, 10, fgr.CAP - 11), OVER, REPO)[0], OVER)

    def test_owned_queue_sums_repositories(self):
        hq = {"repo": "manaflow-ai/cmuxterm-hq", "labels": ["cmux-linux"], "queued": 150, "in_progress": 0}
        self.assertEqual(fgr.decide(summary(100, extra=[hq]), OVER, REPO)[0], OVER)

    def test_stale_or_bad_summary_keeps_owned(self):
        self.assertEqual(fgr.decide(summary(777, age=fgr.MAX_AGE_S + 1), OVER, REPO)[0], "")
        self.assertEqual(fgr.decide(summary(777, age=None), OVER, REPO)[0], "")
        self.assertEqual(fgr.decide(summary(777, age=True), OVER, REPO)[0], "")
        self.assertEqual(fgr.decide(None, OVER, REPO)[0], "")
        self.assertEqual(fgr.decide({"source_age_s": 0, "rows": "x"}, OVER, REPO)[0], "")
        bad = {"source_age_s": 0, "rows": [{"repo": REPO, "labels": ["cmux-linux"], "queued": "lots"}, 7]}
        self.assertEqual(fgr.decide(bad, OVER, REPO)[0], "")


class Pick(unittest.TestCase):
    def run_pick(self, env: dict, body):
        out = tempfile.NamedTemporaryFile("r", delete=False)
        out.close()
        self.addCleanup(os.unlink, out.name)

        def fake_urlopen(url, timeout):
            self.assertTrue(url.endswith("/v1/github/actions/summary"), url)
            self.assertLessEqual(timeout, 10)
            if isinstance(body, BaseException):
                raise body
            resp = mock.MagicMock()
            resp.__enter__.return_value.read.side_effect = lambda n: body[:n]
            return resp

        calls = mock.MagicMock(side_effect=fake_urlopen)
        full = {"GITHUB_OUTPUT": out.name, "GITHUB_REPOSITORY": REPO, **env}
        with mock.patch.dict(os.environ, full, clear=True), mock.patch.object(fgr.urllib.request, "urlopen", calls), \
                mock.patch("sys.stdout", new=io.StringIO()):
            self.assertEqual(fgr.main(["x", "pick"]), 0)
        return Path(out.name).read_text(), calls.call_count

    def test_writes_the_label(self):
        text, n = self.run_pick({"OVERFLOW_LABEL": OVER, "CONTROLLER": "http://controller:1/"},
                                json.dumps(summary(777)).encode())
        self.assertEqual((text, n), (f"linux={OVER}\n", 1))

    def test_switch_off_reads_nothing(self):
        text, n = self.run_pick({"OVERFLOW_LABEL": "", "CONTROLLER": "http://controller:1"}, b"{}")
        self.assertEqual((text, n), ("linux=\n", 0))

    def test_unreachable_or_garbage_controller_is_no(self):
        for body in (OSError("refused"), TimeoutError(), b"not json", b"[1,2]", b"x" * (fgr.MAX_BYTES + 2)):
            with self.subTest(body=repr(body)[:30]):
                text, _ = self.run_pick({"OVERFLOW_LABEL": OVER, "CONTROLLER": "http://controller:1"}, body)
                self.assertEqual(text, "linux=\n")

    def test_no_controller_url_is_no(self):
        text, n = self.run_pick({"OVERFLOW_LABEL": OVER, "CONTROLLER": ""}, b"{}")
        self.assertEqual((text, n), ("linux=\n", 0))


def jobs_runs_on(path: Path) -> dict[str, str]:
    out, job = {}, None
    for line in path.read_text().splitlines():
        m = re.match(r"^  ([a-z0-9_-]+):\s*$", line)
        if m:
            job = m.group(1)
        m = re.match(r"^    runs-on:\s*(.*)$", line)
        if m and job:
            out[job] = m.group(1)
    return out


class Wiring(unittest.TestCase):
    ROUTER = (ROOT / ".github/workflows/pr-router.yml").read_text()
    GATES = ROOT / ".github/workflows/cmux-next-fast-gates.yml"

    def test_router_picks_once_and_passes_it(self):
        self.assertIn("scripts/ci/fast_gates_runner.py\n", self.ROUTER, "the route job's sparse checkout carries it")
        self.assertIn("run: python3 -I scripts/ci/fast_gates_runner.py pick", self.ROUTER)
        self.assertIn("OVERFLOW_LABEL: ${{ vars.CI_OVERFLOW_LINUX }}", self.ROUTER)
        self.assertIn("fast_gates_linux: ${{ steps.fast-gates-runner.outputs.linux }}", self.ROUTER)
        self.assertIn("linux_runner: ${{ needs.route.outputs.fast_gates_linux }}", self.ROUTER)
        step = self.ROUTER.split("id: fast-gates-runner", 1)[1].split("\n      - ", 1)[0]
        self.assertIn("continue-on-error: true", step, "a failed pick never fails the route")

    def test_only_jobs_that_never_ask_the_controller_move(self):
        runs_on = jobs_runs_on(self.GATES)
        tail = "|| inputs.linux_runner || 'cmux-linux' }}"
        moved = {job for job, value in runs_on.items() if value.endswith(tail)}
        self.assertEqual(moved, {"fast-gates", "compile-route", "static-checks", "compile-rust", "compile-ios-rust",
                                 "cargo-locks", "compile-ts", "panic-ratchet"})
        # Each of these asks the controller on the tailnet or holds a write token: the owned pool only.
        for job in ("resolve", "compile-swift", "compile-swift-tests", "post", "merged-past-red", "lane-receipt-audit"):
            with self.subTest(job=job):
                self.assertNotIn("inputs.linux_runner", runs_on[job])
        fork_first = ("${{ github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || github.event_name == "
                      "'pull_request' && github.event.pull_request.head.repo.full_name != github.repository && "
                      "'ubuntu-24.04' || inputs.linux_runner")
        for job in moved:
            with self.subTest(job=job):
                # The fork branches still come first: a fork never reaches the input.
                self.assertTrue(runs_on[job].startswith(fork_first), runs_on[job])


if __name__ == "__main__":
    unittest.main()
