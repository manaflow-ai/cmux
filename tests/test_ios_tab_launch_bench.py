#!/usr/bin/env python3
"""The iPhone tab-launch bench fails a launch past its budget.

Feeds scripts/cmux-next/ios-tab-launch-bench.py console logs shaped as the app's
TabLaunchTrace writes them (`launch-trace <id> <kind> <step> +<ms>`) and checks its
verdict against scripts/cmux-next/ios-tab-launch-budgets.json: within budget exits 0,
a send-to-agent-read past 3 s or a launch that never bound exits 1, no launch exits 2.
"""
from __future__ import annotations

import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/cmux-next/ios-tab-launch-bench.py"
BUDGETS = ROOT / "scripts/cmux-next/ios-tab-launch-budgets.json"


def agent(launch: str, *, bound: int, send: int, read: int) -> list[str]:
    return [
        f"launch-trace {launch} agent pick +0",
        f"launch-trace {launch} agent visible +40",
        f"launch-trace {launch} agent mac_created +{bound - 30}",
        f"launch-trace {launch} agent bound +{bound}",
        f"launch-trace {launch} agent send +{send}",
        f"launch-trace {launch} agent prompt_written +{send + 200}",
        f"launch-trace {launch} agent agent_read +{read}",
    ]


def terminal(launch: str, *, output: int) -> list[str]:
    return [
        f"launch-trace {launch} terminal pick +0",
        f"launch-trace {launch} terminal visible +30",
        f"launch-trace {launch} terminal bound +{output - 50}",
        f"launch-trace {launch} terminal terminal_output +{output}",
    ]


def browser(launch: str, *, bound: int) -> list[str]:
    return [
        f"launch-trace {launch} browser pick +0",
        f"launch-trace {launch} browser visible +20",
        f"launch-trace {launch} browser bound +{bound}",
    ]


class TabLaunchBenchBudgetTest(unittest.TestCase):
    def run_bench(self, lines: list[str], *extra: str, ended: bool = True) -> subprocess.CompletedProcess:
        with tempfile.TemporaryDirectory() as tmp:
            log = Path(tmp) / "phone.console.log"
            # Console noise around the trace lines, as devicectl prints them.
            tail = ["newtab-probe end"] if ended else []
            log.write_text("\n".join(["2026-12-15 app started", *lines, *tail]) + "\n")
            return subprocess.run([sys.executable, "-I", str(SCRIPT), "--parse", str(log), "--budgets", str(BUDGETS),
                                   *extra], capture_output=True, text=True, timeout=60)

    def test_budgets_cover_every_kind(self) -> None:
        kinds = json.loads(BUDGETS.read_text())["kinds"]
        self.assertEqual(kinds["agent"]["send_to_agent_read"], 3000)
        for kind in ("agent", "terminal", "browser"):
            self.assertIn("pick_to_visible", kinds[kind])

    def test_launches_within_budget_pass(self) -> None:
        lines = [*agent("a1", bound=600, send=2000, read=3800), *agent("a2", bound=700, send=2000, read=4100),
                 *terminal("t1", output=400), *browser("b1", bound=200)]
        done = self.run_bench(lines)
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        self.assertIn("send_to_agent_read", done.stdout)

    def test_slow_first_message_fails(self) -> None:
        # Send to the agent reading it: 4.5 s, past the 3 s target.
        lines = [*agent("a1", bound=600, send=2000, read=6500), *agent("a2", bound=600, send=2000, read=6400)]
        done = self.run_bench(lines)
        self.assertEqual(done.returncode, 1, done.stdout + done.stderr)
        self.assertIn("agent send_to_agent_read", done.stdout + done.stderr)

    def test_a_launch_that_never_binds_fails(self) -> None:
        lines = ["launch-trace t1 terminal pick +0", "launch-trace t1 terminal visible +30"]
        done = self.run_bench(lines)
        self.assertEqual(done.returncode, 1, done.stdout + done.stderr)
        self.assertIn("never reached", done.stdout + done.stderr)

    def test_one_launch_that_never_reads_fails(self) -> None:
        # Two launches read in time; the third never does: the median alone would pass.
        lines = [*agent("a1", bound=600, send=2000, read=3800), *agent("a2", bound=600, send=2000, read=3900),
                 *agent("a3", bound=600, send=2000, read=0)[:-1]]
        done = self.run_bench(lines)
        self.assertEqual(done.returncode, 1, done.stdout + done.stderr)
        self.assertIn("1 of 3 launches never reached it", done.stdout + done.stderr)

    def test_a_requested_kind_that_never_launched_fails(self) -> None:
        # The terminal and browser launched within budget; the agent probe opened no tab at all.
        lines = [*terminal("t1", output=400), *browser("b1", bound=200)]
        done = self.run_bench(lines, "--kinds", "agent,terminal,browser:https://example.com/", "--repeat", "1")
        self.assertEqual(done.returncode, 1, done.stdout + done.stderr)
        self.assertIn("agent: 0 of 1 launches ran", done.stdout + done.stderr)

    def test_fewer_launches_than_asked_fail(self) -> None:
        lines = [*terminal("t1", output=400)]
        done = self.run_bench(lines, "--kinds", "terminal", "--repeat", "3")
        self.assertEqual(done.returncode, 1, done.stdout + done.stderr)
        self.assertIn("terminal: 1 of 3 launches ran", done.stdout + done.stderr)

    def test_a_probe_that_never_ended_fails(self) -> None:
        # Launches within budget, but the run timed out before the probe's end line.
        lines = [*terminal("t1", output=400), *browser("b1", bound=200)]
        done = self.run_bench(lines, ended=False)
        self.assertEqual(done.returncode, 1, done.stdout + done.stderr)
        self.assertIn("never logged its end", done.stdout + done.stderr)

    def test_no_launch_is_no_data(self) -> None:
        done = self.run_bench(["nothing traced"])
        self.assertEqual(done.returncode, 2, done.stdout + done.stderr)


if __name__ == "__main__":
    unittest.main()
