#!/usr/bin/env python3
"""The nightly-next canary's mode toggle and its one-week auto flip
(scripts/ci/nightly_next_canary_mode.py), and that both canaries use it."""
from __future__ import annotations

import datetime as dt
import importlib.util
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import unittest

import yaml

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "tests"))
from nightly_workflow_text import nightly_text  # noqa: E402

SCRIPT =ROOT / "scripts/ci/nightly_next_canary_mode.py"
spec = importlib.util.spec_from_file_location("canary_mode", SCRIPT)
mode = importlib.util.module_from_spec(spec)
sys.modules["canary_mode"] = mode
spec.loader.exec_module(mode)

sys.path.insert(0, str(ROOT / "scripts/ci"))
import nightly_next_canary_latency as latency  # noqa: E402

UTC = dt.timezone.utc
AFTER = "2026-10-27T16:00:00Z"
FLIP = dt.datetime(2026, 10, 27, 16, tzinfo=UTC)


def at(days: float) -> dt.datetime:
    return FLIP + dt.timedelta(days=days)


def never_read(_since):
    raise AssertionError("the report week must not be read")


def entries(*items):
    return lambda _since: list(items)


class ToggleTests(unittest.TestCase):
    def test_explicit_values_win_and_read_nothing(self):
        for value in ("report", "enforce", "off", " Enforce "):
            got, why = mode.resolve(value, AFTER, at(30), never_read)
            self.assertEqual(got, value.strip().lower())
            self.assertIn("NIGHTLY_NEXT_CANARY=", why)

    def test_unknown_value_is_refused(self):
        with self.assertRaises(mode.BadValue):
            mode.resolve("enfroce", AFTER, at(1), never_read)

    def test_never_keeps_report(self):
        self.assertEqual(mode.resolve("", "never", at(100), never_read)[0], "report")


class AutoFlipTests(unittest.TestCase):
    def test_before_the_date_reports(self):
        for value in ("", "auto"):
            got, why = mode.resolve(value, AFTER, at(-0.01), never_read)
            self.assertEqual(got, "report")
            self.assertIn("until 2026-10-27T16:00Z", why)

    def test_after_a_clean_week_enforces(self):
        older = (at(-8), "cmux NEXT build 1 failed the canary twice: run")  # before the week
        later = (at(1), "cmux NEXT build 3 failed the canary twice: run")   # after the flip
        chatter = (at(-2), "looked at it, flake")                            # not a failure entry
        got, why = mode.resolve("", AFTER, at(2), entries(older, later, chatter))
        self.assertEqual(got, "enforce", why)

    def test_a_failure_in_the_report_week_holds_report(self):
        bad = (at(-3), "cmux NEXT build 3947430561301 failed the canary twice: https://x")
        got, why = mode.resolve("auto", AFTER, at(5), entries(bad))
        self.assertEqual(got, "report")
        self.assertIn("1 build(s)", why)
        self.assertIn("set NIGHTLY_NEXT_CANARY=enforce", why)

    def test_the_decision_does_not_flap_later(self):
        bad = (at(-3), "cmux NEXT build 9 failed the canary twice")
        for later in (1, 10, 100):
            self.assertEqual(mode.resolve("", AFTER, at(later), entries(bad))[0], "report")

    def test_a_read_failure_stays_in_report(self):
        def broken(_since):
            raise OSError("HTTP 502")
        got, why = mode.resolve("", AFTER, at(1), broken)
        self.assertEqual(got, "report")
        self.assertIn("HTTP 502", why)

    def test_default_date_is_used_when_empty(self):
        default = mode.parse_when("")
        self.assertEqual(default, mode.parse_when(mode.DEFAULT_ENFORCE_AFTER))
        self.assertEqual(mode.resolve("", "", default - dt.timedelta(minutes=1), never_read)[0], "report")

    def test_date_only_values_are_utc_midnight(self):
        self.assertEqual(mode.parse_when("2026-11-01"), dt.datetime(2026, 11, 1, tzinfo=UTC))
        with self.assertRaises(mode.BadValue):
            mode.parse_when("next week")


class CliTests(unittest.TestCase):
    def run_cli(self, *args):
        return subprocess.run([sys.executable, str(SCRIPT), "resolve", *args],
                              capture_output=True, text=True, env={"PATH": "/usr/bin:/bin"}, stdin=subprocess.DEVNULL)

    def test_prints_github_outputs(self):
        out = self.run_cli("--value", "", "--enforce-after", AFTER, "--now", "2026-10-21T00:00:00Z")
        self.assertEqual(out.returncode, 0, out.stderr)
        self.assertRegex(out.stdout, r"(?m)^mode=report$")
        self.assertRegex(out.stdout, r"(?m)^why=auto: report until ")

    def test_typo_exits_2(self):
        self.assertEqual(self.run_cli("--value", "on").returncode, 2)


class FeltLatencyTests(unittest.TestCase):
    # The five measured (prime excluded) first-frame marks in the fleet host launch-ready fixture.
    def setUp(self):
        log = ROOT / "scripts/bench/tests/fixtures/launch/launch-ready-nightly.log"
        launches = [json.loads(line.split(" ", 2)[2]) for line in log.read_text().splitlines()
                    if line.startswith("LR-RUN head ")]
        frames = [r["marks"]["first_window_frame_committed"] for r in launches if r["label"] != "prime"]
        self.rounds = [{"kind": "warm", "front": "terminal", "input": "in_app", "failures": [], "first_frame_ms": frame,
                        "marks": {"terminal.probe_key_typed": frame + 2, "terminal_input_accepted": frame + 6,
                                  "terminal_echo": frame + 2 + echo}} for frame, echo in zip(frames, (18, 20, 21, 19, 22))]
        self.run_url = "https://github.com/manaflow-ai/cmux/actions/runs/555"
        self.previous = {"build": "100", "commit": "a" * 40, "canaryRun": self.run_url, "canaryAttempt": 1,
                         "latency": self.receipt(self.rounds, "100")}

    def receipt(self, rounds, build="101", outcome="success", verdict="pass", workspaces=3, smoke_failures=()):
        data = {"rounds": rounds, "verdict": verdict, "seed": {"workspaces": workspaces, "chats": 1}}
        readings, error = latency.samples(data, outcome, smoke_failures)
        return {"profile": latency.PROFILE, "build": build, "source_commit": "b" * 40, "machine": "fixture",
                "canaryRun": self.run_url, "canaryAttempt": 1, "samples": readings, "measurement_error": error}

    def test_same_build_and_independent_positive_controls(self):
        self.assertEqual(latency.judge(self.receipt(self.rounds), self.previous)["verdict"], "pass")
        for metric in latency.FLOORS_MS:
            with self.subTest(metric=metric):
                rounds = json.loads(json.dumps(self.rounds))
                for row in rounds:
                    if metric == "first_frame_ms":
                        row["first_frame_ms"] += 500
                        row["marks"] = {name: timestamp + 500 for name, timestamp in row["marks"].items()}
                    else:
                        row["marks"]["terminal_echo"] += 500
                result = latency.judge(self.receipt(rounds), self.previous)
                self.assertEqual(result["verdict"], "fail")
                self.assertEqual(result["metrics"][metric]["delta_ms"], 500)
                other = next(name for name in latency.FLOORS_MS if name != metric)
                self.assertEqual(result["metrics"][other]["verdict"], "pass")

    def test_echo_is_key_to_echo_and_a_missing_key_never_means_zero(self):
        self.assertEqual(self.receipt(self.rounds)["samples"]["typing_echo_ms"], [18, 20, 21, 19, 22])
        self.rounds[0]["marks"].pop("terminal.probe_key_typed")
        result = latency.judge(self.receipt(self.rounds), self.previous)
        self.assertEqual(result["verdict"], "unavailable")
        self.assertEqual(result["metrics"]["first_frame_ms"]["verdict"], "pass")

    def test_floor_relative_noise_and_strict_boundary(self):
        def compare(base, current):
            self.previous["latency"]["samples"]["first_frame_ms"] = base
            reading = self.receipt(self.rounds)
            reading["samples"]["first_frame_ms"] = current
            return latency.judge(reading, self.previous)["metrics"]["first_frame_ms"]

        self.assertEqual(compare([100] * 5, [250] * 5)["verdict"], "pass")
        self.assertEqual(compare([1000] * 5, [1251] * 5)["verdict"], "fail")
        row = compare([600, 800, 1000, 1200, 1400], [1300] * 5)
        self.assertEqual((row["threshold_ms"], row["verdict"]), (600, "pass"))
        self.assertEqual(compare([100] * 5, [100, 100, 100, 100, 3000])["verdict"], "pass")

    def test_first_good_without_samples_and_incomparable_machine(self):
        current = self.receipt(self.rounds)
        for base in (None, {"build": "100", "commit": "a" * 40}):
            self.assertEqual(latency.judge(current, base)["verdict"], "unavailable")
        self.previous["latency"]["machine"] = "other"
        self.assertEqual(latency.judge(current, self.previous)["verdict"], "unavailable")

    def test_round_failure_and_bad_input(self):
        def compare(**kwargs):
            report = self.receipt(self.rounds, **kwargs)
            return latency.judge(report, self.previous)

        self.assertEqual(compare(outcome="failure")["verdict"], "unavailable")
        self.assertEqual(compare(workspaces=1)["verdict"], "unavailable")
        self.rounds[0]["failures"] = ["the app typed no key: no window"]
        input_failure = ["round 1: the app typed no key: no window"]
        self.assertEqual(compare(outcome="failure", smoke_failures=input_failure + ["crash report"])["verdict"], "unavailable")
        mixed = compare(outcome="failure", verdict="fail", smoke_failures=input_failure)["metrics"]
        self.assertEqual(mixed["first_frame_ms"]["verdict"], "pass")
        self.assertEqual(mixed["typing_echo_ms"]["verdict"], "unavailable")
        self.rounds[0]["failures"] = ["the app exited (status 1)"]
        failed = compare()["metrics"]
        self.assertTrue(all(row["verdict"] == "unavailable" for row in failed.values()))
        self.rounds[0] = None
        self.assertEqual(compare()["verdict"], "unavailable")

    def test_only_matching_measurements_reach_the_durable_verdict(self):
        current = self.receipt(self.rounds)
        doc = {"verdict": "pass", "build": current["build"], "commit": "a" * 40,
               "canaryRun": self.run_url, "canaryAttempt": 1}
        with tempfile.TemporaryDirectory() as tmp:
            verdict, report = Path(tmp) / "verdict.json", Path(tmp) / "report.json"
            for change in ({}, {"source_commit": "bad-sha"}, {"build": "999"}, {"canaryRun": "another"}, {"canaryAttempt": 2}):
                with self.subTest(change=change):
                    verdict.write_text(json.dumps(doc))
                    report.write_text(json.dumps({**latency.judge(current, self.previous), **change}))
                    latency.attach(verdict, report)
                    saved = json.loads(verdict.read_text())
                    self.assertEqual(saved["verdict"], "pass")
                    self.assertEqual(saved["latency"]["verdict"], "unavailable" if change else "pass")

    def test_unreadable_harness_output_still_produces_an_advisory(self):
        with tempfile.TemporaryDirectory() as tmp:
            tti, output = Path(tmp) / "tti.json", Path(tmp) / "latency.json"
            tti.write_text("{")
            run = subprocess.run(
                [sys.executable, "-I", str(ROOT / "scripts/ci/nightly_next_canary_latency.py"), "report",
                 "--build", "101", "--source-commit", "b" * 40, "--run-url", self.run_url, "--attempt", "2",
                 "--machine", "fixture", "--harness-outcome", "failure", "--tti", str(tti), "--out", str(output)],
                capture_output=True, text=True, check=True, stdin=subprocess.DEVNULL)
            self.assertIn("::warning", run.stdout)
            self.assertEqual(json.loads(output.read_text())["verdict"], "unavailable")


class WiringTests(unittest.TestCase):
    canary = (ROOT / ".github/workflows/nightly-next-canary.yml").read_text()
    nightly = nightly_text()

    def test_post_publication_verifier_uses_the_compatibility_mode(self):
        self.assertIn("scripts/ci/nightly_next_canary_mode.py resolve", self.canary)
        self.assertIn("NIGHTLY_NEXT_CANARY_ENFORCE_AFTER: ${{ vars.NIGHTLY_NEXT_CANARY_ENFORCE_AFTER }}", self.canary)
        self.assertNotIn("smoke-signed-app-cli.sh", self.canary)
        self.assertNotIn("nightly-next-rollback.yml", self.canary)

    def test_pre_publication_runtime_canary_is_removed(self):
        block = self.nightly[self.nightly.index("  verify-signed-nightly:"):]
        block = block[:block.index("\n  verify-final-dmg-nightly:")] if "\n  verify-final-dmg-nightly:" in block else block
        self.assertNotIn("nightly_next_canary_mode.py resolve", block)
        self.assertNotIn("smoke-signed-app-cli.sh", block)
        self.assertNotIn("smoke-launch-macos-app.sh", block)
        self.assertNotIn("issues: read", block)
        self.assertIn("verify-diff-sidecar-artifact.sh", block)




if __name__ == "__main__":
    unittest.main()
