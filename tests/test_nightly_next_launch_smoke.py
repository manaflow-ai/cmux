#!/usr/bin/env python3
"""The cmux NEXT fresh-home launch smoke: a pre-publish gate in nightly.yml, and a post-publish backstop.

Leo, 2026-10-29, on build 4091813159501, which Sparkle downloaded and the post-publish smoke pulled
afterwards: "Just don't have that be the downloading thing." So nightly.yml smokes the exact DMG it
would publish before any appcast names it (scripts/ci/nightly-steps/launch-smoke-gate.sh, in
verify-final-dmg-nightly and verify-recovered-nightly-next): a crash on both attempts fails the verify
job, and publish-nightly, which needs that job's success, puts nothing of the build on the feed.

Leo, 2026-10-23: "we want no smoke tests. No smoke tests, okay? Or at least, like, you know,
previously we had the daemon with a smoke test literally block the entire nightly release, right?
Like, that's unacceptable." So only a crash with the app's own launch evidence holds a build: a
cannot-run (no GUI session, a harness or infrastructure error before launch, a hung attempt) passes
the gate, and the post-publish smoke (nightly-next-launch-smoke.yml) acts after the fact:

  - pass does nothing; cannot-run (no Mac, an infrastructure or harness error before launch, or a
    check cut short) does nothing and never rolls back;
  - a crash with concrete app evidence on both attempts rolls the feed back through
    nightly-next-rollback.yml (dispatched, no second copy of its logic), only while the build is
    still the feed's newest, so a second report of the same build does nothing and a rollback never
    goes past the kept good build; a live app that never renders Home is a failed smoke and cannot
    trigger rollback;
  - nothing waits on the post-publish workflow: no nightly.yml job needs it or reads its result.
"""
from __future__ import annotations

import contextlib
from concurrent.futures import ThreadPoolExecutor
import functools
import io
import importlib.util
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

import yaml

ROOT = Path(__file__).resolve().parents[1]

sys.path.insert(0, str(Path(__file__).resolve().parent))
import workflow_jobs  # noqa: E402
WORKFLOW = ROOT / ".github" / "workflows" / "nightly-next-launch-smoke.yml"
NIGHTLY = ROOT / ".github" / "workflows" / "nightly.yml"
GATE = ROOT / "scripts" / "ci" / "nightly-steps" / "launch-smoke-gate.sh"


_YAML_LOADER = getattr(yaml, "CSafeLoader", yaml.SafeLoader)


def _clone_yaml(value):
    t = type(value)
    if t is dict:
        return {k: _clone_yaml(v) for k, v in value.items()}
    if t is list:
        return [_clone_yaml(v) for v in value]
    return value


@functools.lru_cache(maxsize=16)
def _load_yaml_cached(path_str: str, mtime_ns: int, size: int):
    del mtime_ns, size
    return yaml.load(Path(path_str).read_text(encoding="utf-8"), Loader=_YAML_LOADER)


def _load_yaml(path: Path):
    st = path.stat()
    return _clone_yaml(_load_yaml_cached(str(path), st.st_mtime_ns, st.st_size))


def load(name: str, path: Path):
    # One module object per file (tests/test_script_module_loads.py): reuse what another test registered.
    if name in sys.modules:
        return sys.modules[name]
    spec = importlib.util.spec_from_file_location(name, path)
    module = importlib.util.module_from_spec(spec)
    sys.modules[name] = module
    spec.loader.exec_module(module)
    return module


smoke = load("nightly_next_launch_smoke", ROOT / "scripts" / "ci" / "nightly_next_launch_smoke.py")
rollback = load("nightly_next_feed_rollback", ROOT / "scripts" / "ci" / "nightly_next_feed_rollback.py")
BASE = "https://files-next.cmux.com/nightly-next"


def feed(*builds: int, channel: dict | None = None) -> str:
    channel = channel or {}
    items = "".join(
        f"<item><title>{b}</title><sparkle:version>{b}</sparkle:version>"
        + (f"<sparkle:channel>{channel[b]}</sparkle:channel>" if b in channel else "")
        + f'<enclosure url="{BASE}/cmux-nightly-next-macos-arm64-{b}.dmg" length="5" sparkle:edSignature="s"/></item>'
        for b in builds)
    return ('<?xml version="1.0"?><rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">'
            f"<channel>{items}</channel></rss>")


RAN = {"verdict": "fail", "pid": 4242, "exit": -11,
       "failures": ["the app exited (signal 11) 2.8s after launch"]}
PASSED = {"verdict": "pass", "pid": 4242}
NO_LAUNCH = {"verdict": "cannot-run", "failures": ["this process is in a Background session, not Aqua (no GUI)"]}
NO_HOME = {"verdict": "fail", "pid": 4242, "exit": None,
           "failures": ["Home did not render within 90s"]}
# The app stayed up with Home shown and said two times that its daemon is not connected (the harness's word).
DAEMON_DOWN = {"verdict": "fail", "pid": 4242, "exit": None, "crash_reports": [], "run_exceptions": [],
               "daemon_down": "the app's daemon (cmux-tui) was not connected when the watch ended (disconnected) "
                              "and at the next read (disconnected)"}
DAEMON_DOWN["failures"] = [DAEMON_DOWN["daemon_down"]]
# The harness's reports when both homes are asked (--arms empty,seeded; fresh_home_launch_smoke.py run_seeded).
# The app ended from the seeded home: the report describes that launch (`arm`), the empty home's pass stays in `arms`.
SEEDED_CRASH = {"verdict": "fail", "pid": 4343, "exit": -11, "arm": "seeded", "crash_reports": ["cmux NIGHTLY.ips"],
                "failures": ["seeded home: the app exited (signal 11) 2.6s after launch"],
                "arms": {"empty": {"verdict": "pass", "exit": None},
                         "seeded": {"verdict": "fail", "exit": -11, "pid": 4343}}}
# The app stayed up in the seeded home and never showed Home: a failed run, with no end of the app in it.
SEEDED_NO_HOME = {"verdict": "fail", "pid": 4343, "exit": None, "arm": "seeded", "crash_reports": [],
                  "run_exceptions": [], "failures": ["seeded home: Home did not render within 45s"],
                  "arms": {"empty": {"verdict": "pass", "exit": None}, "seeded": {"verdict": "fail", "exit": None}}}
BOTH_HOMES = {**PASSED, "arm": "empty", "arms": {"empty": {"verdict": "pass"}, "seeded": {"verdict": "pass"}}}


def seeded_unchecked(verdict: str, reason: str) -> dict:
    """A pass of the empty home whose seeded home has no verdict of its own (not-run or cannot-run)."""
    return {**PASSED, "arm": "empty",
            "arms": {"empty": {"verdict": "pass"}, "seeded": {"verdict": verdict, "reason": reason}}}


# A fault of the seed tool, as run_seeded keeps it: the exception's type and text, and no launch.
SEED_FAULT = seeded_unchecked("cannot-run", "PermissionError: [Errno 13] Permission denied: '/tmp/cmux-fresh-x/seeded/h'")
SEED_NOT_READ = seeded_unchecked("not-run", "its cookie sync did not read\nthe seeded store")


class VerdictTests(unittest.TestCase):
    def test_a_pass_on_either_attempt_passes(self) -> None:
        self.assertEqual(smoke.verdict([(0, PASSED)]), smoke.PASS)
        self.assertEqual(smoke.verdict([(1, RAN), (0, PASSED)]), smoke.PASS)

    def test_a_crash_needs_both_attempts_to_crash_with_the_app_launched(self) -> None:
        self.assertEqual(smoke.verdict([(1, RAN), (1, RAN)]), smoke.CRASH)

    def test_what_could_not_run_is_cannot_run(self) -> None:
        self.assertEqual(smoke.verdict([]), smoke.CANNOT_RUN)  # no Mac, the download failed
        self.assertEqual(smoke.verdict([(3, NO_LAUNCH)]), smoke.CANNOT_RUN)  # no GUI session, a signing keychain
        self.assertEqual(smoke.verdict([(2, {})]), smoke.CANNOT_RUN)  # a harness usage error
        self.assertEqual(smoke.verdict([(1, RAN), (3, NO_LAUNCH)]), smoke.CANNOT_RUN)
        self.assertEqual(smoke.verdict([(1, RAN)]), smoke.CANNOT_RUN)  # cut short after one crash

    def test_a_live_app_that_never_renders_home_is_not_a_launch_crash(self) -> None:
        self.assertEqual(smoke.attempt_result(1, NO_HOME), smoke.CANNOT_RUN)
        self.assertEqual(smoke.verdict([(1, NO_HOME), (1, NO_HOME)]), smoke.CANNOT_RUN)
        self.assertEqual(smoke.verdict([(1, RAN), (1, NO_HOME)]), smoke.CANNOT_RUN)
        self.assertEqual(smoke.decide(feed(200, 150), 200,
                                      smoke.verdict([(1, NO_HOME), (1, NO_HOME)]))["action"], "none")

    def test_a_nonzero_exit_or_crash_artifact_is_concrete_crash_evidence(self) -> None:
        self.assertEqual(smoke.attempt_result(1, RAN), smoke.CRASH)
        report = {"verdict": "fail", "pid": 4242, "exit": None, "crash_reports": ["cmux.ips"]}
        self.assertEqual(smoke.attempt_result(1, report), smoke.CRASH)
        report = {"verdict": "fail", "pid": 4242, "exit": None, "run_exceptions": ["run.exception"]}
        self.assertEqual(smoke.attempt_result(1, report), smoke.CRASH)

    def test_a_daemon_that_was_down_at_the_end_of_the_watch_holds_as_a_crash_holds(self) -> None:
        # A build that shows Home with a dead daemon cannot be used. For the publish gate (daemon=True, its
        # --daemon) it is evidence of the app as its end is, with the same rule: one attempt holds nothing, both
        # attempts hold the build.
        self.assertEqual(smoke.attempt_result(1, DAEMON_DOWN, True), smoke.CRASH)
        self.assertEqual(smoke.attempt_result(124, DAEMON_DOWN, True), smoke.CRASH)
        self.assertEqual(smoke.verdict([(1, DAEMON_DOWN)], daemon=True), smoke.CANNOT_RUN)
        self.assertEqual(smoke.verdict([(1, DAEMON_DOWN), (1, DAEMON_DOWN)], daemon=True), smoke.CRASH)
        self.assertEqual(smoke.verdict([(1, RAN), (124, DAEMON_DOWN)], daemon=True), smoke.CRASH)
        self.assertEqual(smoke.verdict([(1, DAEMON_DOWN), (0, PASSED)], daemon=True), smoke.PASS)
        self.assertEqual(smoke.verdict([(1, DAEMON_DOWN), (1, NO_HOME)], daemon=True), smoke.CANNOT_RUN)
        self.assertEqual(smoke.verdict([(1, DAEMON_DOWN), (3, NO_LAUNCH)], daemon=True), smoke.CANNOT_RUN)
        # Only with the harness's verdict and its launch: the word alone is no evidence.
        for report in ({**DAEMON_DOWN, "verdict": "pass"}, {**DAEMON_DOWN, "pid": None},
                       {k: v for k, v in DAEMON_DOWN.items() if k != "verdict"}, {**DAEMON_DOWN, "daemon_down": None},
                       {**DAEMON_DOWN, "daemon_down": ""}):
            self.assertEqual(smoke.attempt_result(1, report, True), smoke.CANNOT_RUN, report)
            self.assertEqual(smoke.attempt_result(124, report, True), smoke.CANNOT_RUN, report)
        for status in (0, 2, 3, 143, 137, -1):
            self.assertEqual(smoke.attempt_result(status, DAEMON_DOWN, True), smoke.CANNOT_RUN, status)

    def test_a_pass_with_the_daemon_of_another_launch_is_no_pass_for_the_gate(self) -> None:
        # The daemon's socket is the account's, by session, not the home's: a launch can get the daemon of an
        # installed build of its channel. The harness then marks the read; for the gate that asked (--daemon) the
        # daemon was not judged, which is cannot-run (a warning), never a pass and never a hold.
        other = {"state": "connected", "failure": None, "of_launch": False}
        mine = {"state": "connected", "failure": None}
        empty = {**PASSED, "daemon": [other]}
        seeded = {**PASSED, "daemon": [mine], "arms": {"empty": {"verdict": "pass"},
                                                      "seeded": {"verdict": "pass", "daemon": [other]}}}
        for report in (empty, seeded, {**PASSED, "daemon": [{"state": "disconnected", "failure": None}, other]}):
            self.assertEqual(smoke.attempt_result(0, report, True), smoke.CANNOT_RUN, report)
            self.assertEqual(smoke.verdict([(0, report)], daemon=True), smoke.CANNOT_RUN, report)
            self.assertEqual(smoke.verdict([(1, DAEMON_DOWN), (0, report)], daemon=True), smoke.CANNOT_RUN, report)
            # The post-publish smoke does not ask: its verdict is the one of before.
            self.assertEqual(smoke.attempt_result(0, report), smoke.PASS, report)
        for report in ({**PASSED, "daemon": [mine]}, {**PASSED, "daemon": None}, {**PASSED, "daemon": "connected"},
                       {**PASSED, "daemon": [{"state": None, "failure": None}], "arms": {"seeded": "not-run"}}):
            self.assertEqual(smoke.attempt_result(0, report, True), smoke.PASS, report)
        # A crash stays a crash: the mark changes a pass only.
        self.assertEqual(smoke.verdict([(1, {**RAN, "daemon": [other]})] * 2, daemon=True), smoke.CRASH)

    def test_the_post_publish_smoke_never_rolls_a_build_back_for_its_daemon(self) -> None:
        # The daemon check is the publish gate's alone (FABLE LEAD, 2026-11-12: a feed rollback and an issue
        # "crashed at launch" are acts on a published nightly, and a daemon that is down after the gate passed the
        # same build is more probably the host's). The post-publish smoke asks for its verdict with no --daemon:
        # a report that says `daemon_down` is for it what it was before the check, never a crash.
        self.assertEqual(smoke.attempt_result(1, DAEMON_DOWN), smoke.CANNOT_RUN)
        self.assertEqual(smoke.attempt_result(124, DAEMON_DOWN), smoke.CANNOT_RUN)
        self.assertEqual(smoke.verdict([(1, DAEMON_DOWN), (1, DAEMON_DOWN)]), smoke.CANNOT_RUN)
        self.assertEqual(smoke.verdict([(1, RAN), (1, DAEMON_DOWN)]), smoke.CANNOT_RUN)
        with tempfile.TemporaryDirectory() as tmp:
            for n in (1, 2):
                (Path(tmp) / f"attempt-{n}").mkdir()
                (Path(tmp) / f"attempt-{n}" / "report.json").write_text(json.dumps(DAEMON_DOWN))
                (Path(tmp) / f"status-{n}").write_text("1\n")

            def said(*extra: str) -> str:
                return subprocess.run([sys.executable, smoke.__file__, *extra], capture_output=True, text=True,
                                      check=True, stdin=subprocess.DEVNULL).stdout.strip()

            self.assertEqual(said("verdict", "--dir", tmp), smoke.CANNOT_RUN)
            self.assertEqual(said("attempt", "--dir", tmp, "--number", "2"), smoke.CANNOT_RUN)
            self.assertEqual(said("verdict", "--dir", tmp, "--daemon"), smoke.CRASH)
            self.assertEqual(said("attempt", "--dir", tmp, "--number", "2", "--daemon"), smoke.CRASH)
        # Who asks: the gate script, in its harness call and its 2 reads; no other caller of the 2 scripts.
        ci = ROOT / "scripts" / "ci"
        gate = GATE.read_text()
        self.assertIn('attempt --dir "$dir" --number "$attempt" --daemon 2>/dev/null', gate)
        self.assertIn('verdict --dir "$dir" --daemon)"', gate)
        for other in (ROOT / ".github" / "workflows" / "nightly-next-launch-smoke.yml",
                      ROOT / ".github" / "workflows" / "stable-next.yml", ci / "stable-next-smoke.sh",
                      ci / "stable_next_ui_journey.py"):
            self.assertNotIn("--daemon", other.read_text(), other.name)

    def test_a_clean_exit_or_missing_app_evidence_is_not_a_launch_crash(self) -> None:
        report = {"verdict": "fail", "pid": 4242, "exit": 0, "failures": ["Home did not render"]}
        self.assertEqual(smoke.attempt_result(1, report), smoke.CANNOT_RUN)
        report = {"verdict": "fail", "pid": 4242, "failures": ["the harness failed"]}
        self.assertEqual(smoke.attempt_result(1, report), smoke.CANNOT_RUN)

    def test_a_sigterm_from_another_process_is_not_a_launch_crash(self) -> None:
        # Runs 45505381963, 45516460614 and 45522946100 (2026-11-24/25): on one signing Mac the app was ended by
        # SIGTERM 0.1-0.4 s after launch on both attempts, with no crash report and no run.exception, and the
        # gate held three NEXT nightlies as crashes. A crash ends an app by SIGSEGV, SIGBUS, SIGILL, SIGTRAP,
        # SIGABRT or the crash watcher's SIGKILL; SIGTERM is always another process's kill.
        killed = {"verdict": "fail", "pid": 4242, "exit": -15, "crash_reports": [], "run_exceptions": [],
                  "failures": ["the app exited (signal 15) 1.8s after launch"]}
        self.assertEqual(smoke.attempt_result(1, killed), smoke.CANNOT_RUN)
        self.assertEqual(smoke.attempt_result(124, killed), smoke.CANNOT_RUN)
        self.assertEqual(smoke.verdict([(1, killed), (1, killed)]), smoke.CANNOT_RUN)
        seeded = {**killed, "arm": "seeded", "arms": {"empty": {"verdict": "pass"},
                                                      "seeded": {"verdict": "fail", "exit": -15}}}
        self.assertEqual(smoke.attempt_result(1, seeded), smoke.CANNOT_RUN)
        # A crash artifact still decides, whatever signal ended the app.
        self.assertEqual(smoke.attempt_result(1, {**killed, "crash_reports": ["cmux.ips"]}), smoke.CRASH)
        self.assertEqual(smoke.attempt_result(1, {**killed, "run_exceptions": ["run.exception"]}), smoke.CRASH)
        # Every other signal is still the app's own end.
        for signal_number in (6, 9, 10, 11, 4, 5):
            self.assertEqual(smoke.attempt_result(1, {**killed, "exit": -signal_number}), smoke.CRASH, signal_number)

    def test_exit_1_without_the_harness_evidence_of_a_launch_is_not_a_crash(self) -> None:
        # The console-session hop failing, or an uncaught setup error: exit 1, no report or no pid.
        self.assertEqual(smoke.verdict([(1, {}), (1, {})]), smoke.CANNOT_RUN)
        self.assertEqual(smoke.verdict([(1, {"verdict": "fail"}), (1, {"verdict": "fail"})]), smoke.CANNOT_RUN)
        self.assertEqual(smoke.verdict([(0, {})]), smoke.CANNOT_RUN)

    def test_an_attempt_that_the_gate_cut_is_read_by_its_report(self) -> None:
        # launch-smoke-gate.sh writes status 124 for an attempt that its watchdog stopped. The harness writes its
        # verdict before it keeps the evidence, so a report that says the app ended is a crash at the cut too:
        # read as cannot-run, a build that crashed in both attempts was published (cannot-run never holds).
        self.assertEqual(smoke.CUT, 124)
        self.assertIn(f"status={smoke.CUT}\n", GATE.read_text())
        self.assertEqual(smoke.attempt_result(124, RAN), smoke.CRASH)
        seeded = {"verdict": "fail", "pid": 4243, "exit": -11, "arm": "seeded", "crash_reports": [],
                  "failures": ["seeded home: the app exited (signal 11) 2.6s after launch"]}
        self.assertEqual(smoke.attempt_result(124, seeded), smoke.CRASH)
        self.assertEqual(smoke.verdict([(124, RAN), (124, seeded)]), smoke.CRASH)
        self.assertEqual(smoke.verdict([(1, RAN), (124, RAN)]), smoke.CRASH)
        self.assertEqual(smoke.verdict([(124, RAN), (1, RAN)]), smoke.CRASH)
        self.assertEqual(smoke.verdict([(124, RAN)]), smoke.CANNOT_RUN)  # one crash is never a hold
        self.assertEqual(smoke.verdict([(124, RAN), (0, PASSED)]), smoke.PASS)

    def test_a_cut_attempt_with_no_evidence_of_the_apps_end_is_cannot_run(self) -> None:
        # The cut alone says nothing of the app: no report, a report with no verdict yet (the cut came while the
        # app was watched), a live app with no Home, and a pass that the cut did not let end.
        for report in ({}, {"pid": 4242}, {"verdict": "fail", "pid": 4242}, NO_HOME, NO_LAUNCH, PASSED,
                       {"verdict": "fail", "exit": -11}, {"verdict": "pass", "pid": 4242, "exit": -11},
                       {"verdict": "fail", "pid": 4242, "exit": 0}):
            self.assertEqual(smoke.attempt_result(124, report), smoke.CANNOT_RUN, report)
            self.assertEqual(smoke.verdict([(124, report), (124, report)]), smoke.CANNOT_RUN, report)
        self.assertEqual(smoke.verdict([(124, RAN), (124, NO_HOME)]), smoke.CANNOT_RUN)
        # Only the gate's own cut: a harness that a signal ended with no watchdog (143, 137) is as before.
        for status in (143, 137, 2, 3, -1):
            self.assertEqual(smoke.attempt_result(status, RAN), smoke.CANNOT_RUN, status)

    def test_attempts_are_read_from_the_runs_directory(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            for n, (status, report) in enumerate([(1, RAN), (1, None)], start=1):
                (root / f"status-{n}").write_text(f"{status}\n")
                (root / f"attempt-{n}").mkdir()
                if report is not None:
                    (root / f"attempt-{n}" / "report.json").write_text(json.dumps(report))
            self.assertEqual(smoke.read_attempts(root), [(1, RAN), (1, {})])
            self.assertEqual(smoke.verdict(smoke.read_attempts(root)), smoke.CANNOT_RUN)


class DecideTests(unittest.TestCase):
    def test_a_pass_does_nothing(self) -> None:
        self.assertEqual(smoke.decide(feed(200, 150), 200, smoke.PASS)["action"], "none")

    def test_a_smoke_that_cannot_run_never_rolls_back(self) -> None:
        self.assertEqual(smoke.decide(feed(200, 150), 200, smoke.CANNOT_RUN)["action"], "none")

    def test_a_crash_of_the_newest_build_rolls_back_to_the_kept_build(self) -> None:
        decision = smoke.decide(feed(200, 150), 200, smoke.CRASH)
        self.assertEqual(decision["action"], "rollback")
        self.assertEqual(decision["serving"], 150)

    def test_a_second_crash_report_of_the_same_build_does_not_roll_back_twice(self) -> None:
        live = feed(200, 150)
        self.assertEqual(smoke.decide(live, 200, smoke.CRASH)["action"], "rollback")
        # nightly-next-rollback.yml's own plan, as the dispatched rollback writes it.
        pulled, summary = rollback.plan(live, bad="200")
        self.assertEqual(summary["serving"], "150")
        again = smoke.decide(pulled, 200, smoke.CRASH)
        self.assertEqual(again["action"], "none")
        self.assertIn("no longer on the feed", again["why"])

    def test_the_rollback_never_pulls_a_build_published_after_the_crash_was_judged(self) -> None:
        # The smoke judged 200 the newest; 250 landed before the rollback read the feed.
        live = feed(250, 200, 150)
        pulled, summary = rollback.plan(live, bad="200", if_newest="200")
        self.assertFalse(summary["changed"])
        self.assertEqual(pulled, live)
        # Still the newest: the pull goes ahead.
        _, summary = rollback.plan(feed(200, 150), bad="200", if_newest="200")
        self.assertEqual((summary["changed"], summary["serving"]), (True, "150"))

    def test_a_rollback_never_goes_past_the_kept_good_build(self) -> None:
        # The kept build is never pulled: once 200 is gone, a crash report of 150's successor is
        # stale, and a crash of the only build left pulls nothing.
        self.assertEqual(smoke.decide(feed(150), 150, smoke.CRASH)["action"], "none")
        # A newer build on the feed: rolling back 200 would pull 250 too, so nothing happens.
        self.assertEqual(smoke.decide(feed(250, 200, 150), 200, smoke.CRASH)["action"], "none")

    def test_only_a_build_nightly_apps_are_offered_is_served_instead(self) -> None:
        live = feed(200, 180, channel={180: "cmux-next-dev"})
        self.assertEqual(smoke.decide(live, 200, smoke.CRASH)["action"], "none")
        live = feed(200, 180, 150, channel={180: "cmux-next-dev", 150: "cmux-next"})
        self.assertEqual(smoke.decide(live, 200, smoke.CRASH)["serving"], 150)

    def test_a_stable_ring_build_is_served_instead(self) -> None:
        # Nightly apps accept cmux-next-stable, so the stable build before a crashed newest one is served.
        live = feed(200, 180, channel={200: "cmux-next", 180: "cmux-next-stable"})
        decision = smoke.decide(live, 200, smoke.CRASH)
        self.assertEqual(decision["action"], "rollback")
        self.assertEqual(decision["serving"], 180)

    def test_a_crash_rolls_back_on_the_one_feeds_shape(self) -> None:
        # The cmux NIGHTLY feed (nightly-next/): every item tagged cmux-next, the new build and the
        # one before it (publish-next-feed-keep-nightly.sh with the ring off).
        live = feed(4191131679101, 4190094575701,
                    channel={4191131679101: "cmux-next", 4190094575701: "cmux-next"})
        decision = smoke.decide(live, 4191131679101, smoke.CRASH)
        self.assertEqual(decision["action"], "rollback")
        self.assertEqual(decision["serving"], 4190094575701)
        # One item (the bare feed before the earlier build was kept) has nothing to serve instead.
        alone = feed(4191131679101, channel={4191131679101: "cmux-next"})
        self.assertEqual(smoke.decide(alone, 4191131679101, smoke.CRASH)["action"], "none")

    def test_the_nightly_channels_match_what_nightly_apps_accept(self) -> None:
        live_check = load("nightly_next_live_feed_check", ROOT / "scripts" / "ci" / "nightly_next_live_feed_check.py")
        self.assertEqual(set(smoke.NIGHTLY_CHANNELS) - {None}, set(live_check.NIGHTLY_ACCEPTED))


class EvidenceTests(unittest.TestCase):
    def test_the_issue_body_carries_the_failures_crash_and_log_tail(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            ips = Path(tmp) / "cmux-2026-10-27-224207.ips"
            ips.write_text(json.dumps({"app_name": "cmux", "app_version": "1.0.0", "build_version": "4062224162001"})
                           + "\n" + json.dumps({"exception": {"type": "EXC_BAD_ACCESS", "signal": "SIGSEGV"},
                                                "termination": {"namespace": "SIGNAL", "indicator": "Segmentation fault: 11"}}))
            report = {"failures": ["the app exited (signal 11) 2.8s after launch"],
                      "system_log_errors": ["cmux[1:2] *** Assertion failure in <private>, NSStackView.m:873"]}
            log = "\n".join(f"line {n}" for n in range(100))
            body = smoke.evidence(report, log, [ips])
        self.assertIn("the app exited (signal 11)", body)
        self.assertIn("NSStackView.m:873", body)
        self.assertIn("EXC_BAD_ACCESS SIGSEGV", body)
        self.assertIn("line 99", body)
        self.assertNotIn("line 50\n", body)


class DmgDigestTests(unittest.TestCase):
    """The smoke checks the downloaded DMG's bytes against the feed item's edSignature
    (nightly_next_artifact_check.py), not only its byte length."""

    def test_pick_names_the_items_ed_signature(self) -> None:
        text = feed(300, 200, channel={300: "cmux-next-dev"})
        self.assertEqual(smoke.pick(text), (200, f"{BASE}/cmux-nightly-next-macos-arm64-200.dmg", "5", "s"))
        unsigned = text.replace(' sparkle:edSignature="s"', "")
        self.assertEqual(smoke.pick(unsigned)[3], "")

    def test_the_download_step_verifies_the_bytes(self) -> None:
        jobs = _load_yaml(WORKFLOW)["jobs"]
        self.assertEqual(jobs["pick"]["outputs"]["ed_signature"], "${{ steps.feed.outputs.ed_signature }}")
        self.assertEqual(workflow_jobs.resolve(jobs["smoke"]).env["DMG_ED_SIGNATURE"], "${{ needs.pick.outputs.ed_signature }}")
        sparse = jobs["smoke"]["steps"][0]["with"]["sparse-checkout"].split()
        self.assertIn("scripts/ci/nightly_next_artifact_check.py", sparse)
        self.assertIn("scripts/ci/release-signer/verify_appcast_item.py", sparse)
        download = next(step for step in jobs["smoke"]["steps"] if step.get("id") == "dmg")["run"]
        self.assertIn("nightly_next_artifact_check.py dmg", download)
        self.assertIn('--ed-signature "$DMG_ED_SIGNATURE"', download)
        self.assertIn('--length "$DMG_LENGTH"', download)


SMOKE_REFERENCES = ("nightly-next launch smoke", "nightly-next-launch-smoke")


def names_post_publish_smoke(text: str) -> bool:
    # Only a YAML scalar can name a dependency. Ignore YAML comments, while
    # still inspecting keys, values and the full contents of run: blocks.
    if not any(name in text for name in SMOKE_REFERENCES):
        return False
    return any(isinstance(event, yaml.events.ScalarEvent)
               and any(name in event.value for name in SMOKE_REFERENCES)
               for event in yaml.parse(text, Loader=getattr(yaml, "CSafeLoader", yaml.SafeLoader)))


class SmokeReferenceTests(unittest.TestCase):
    def test_yaml_comments_are_not_dependencies(self) -> None:
        self.assertFalse(names_post_publish_smoke(
            'name: other\n# placement is like nightly-next-launch-smoke.yml\n'
            'jobs: {pick: {runs-on: ubuntu-24.04}} # nightly-next launch smoke\n'))

    def test_actual_yaml_and_embedded_script_references_are_detected(self) -> None:
        for text in (
            'on: {workflow_run: {workflows: ["nightly-next launch smoke"]}}\n',
            'jobs: {smoke: {uses: ./.github/workflows/nightly-next-launch-smoke.yml}}\n',
            'jobs:\n  wait:\n    steps:\n      - run: |\n          gh run list -w nightly-next-launch-smoke.yml\n',
            'nightly-next-launch-smoke: value\n',
        ):
            with self.subTest(text=text):
                self.assertTrue(names_post_publish_smoke(text))


class NothingWaitsOnTheSmokeTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.text = WORKFLOW.read_text(encoding="utf-8")
        cls.workflow = _load_yaml(WORKFLOW)
        cls.jobs = cls.workflow["jobs"]
        cls.nightly_text = NIGHTLY.read_text(encoding="utf-8")
        cls.nightly = _load_yaml(NIGHTLY)

    def test_the_publish_job_never_needs_the_smoke(self) -> None:
        publish = self.nightly["jobs"]["publish-nightly"]
        needs = publish.get("needs") or []
        needs = [needs] if isinstance(needs, str) else needs
        for need in needs:
            # launch-smoke-nightly is the pre-publish gate's parallel half (tests/test_nightly_signer_jobs.py
            # ParallelLaunchSmoke), not this post-publish smoke.
            if need == "launch-smoke-nightly":
                continue
            self.assertNotRegex(need, r"smoke", f"publish-nightly needs {need}")
        self.assertNotIn("nightly-next-launch-smoke", self.nightly_text)
        self.assertNotIn("fresh_home_launch_smoke", self.nightly_text)

    def test_no_workflow_waits_on_or_triggers_from_the_smoke(self) -> None:
        # The owned-pool rescue only re-runs a refused smoke job; it gates nothing.
        watchers = {WORKFLOW.name, "ci-owned-pool-rescue.yml"}
        for path in (ROOT / ".github" / "workflows").glob("*.yml"):
            if path.name in watchers:
                continue
            text = path.read_text(encoding="utf-8")
            self.assertFalse(names_post_publish_smoke(text), f"{path.name} names the smoke workflow")

    def test_the_smoke_runs_after_publication_from_the_feed(self) -> None:
        triggers = self.workflow.get("on") or self.workflow.get(True)
        self.assertEqual(set(triggers), {"schedule", "workflow_dispatch", "pull_request"})
        self.assertIn("files-next.cmux.com/nightly-next/appcast-arm64.xml", self.text)

    def test_a_crash_rolls_back_through_nightly_next_rollback(self) -> None:
        crashed = self.jobs["crashed"]
        self.assertIn("needs.smoke.outputs.verdict == 'crash'", crashed["if"])
        self.assertIn("github.event_name != 'pull_request'", crashed["if"])
        run = "\n".join(step.get("run", "") for step in crashed["steps"])
        self.assertIn("gh workflow run nightly-next-rollback.yml", run)
        self.assertIn('-f bad_build="$BUILD" -f if_newest="$BUILD"', run)
        # Every rollback dispatch carries if_newest: one without it would pull a build published
        # while the rollback waited in a queue. A target that predates the input fails the step.
        joined = re.sub(r"\\\n\s*", " ", self.text)
        dispatches = re.findall(r"gh workflow run nightly-next-rollback\.yml[^\n]*", joined)
        self.assertTrue(dispatches)
        for dispatch in dispatches:
            self.assertIn("if_newest", dispatch, dispatch)
        self.assertNotIn("unexpected inputs", self.text)
        self.assertEqual(crashed["concurrency"]["cancel-in-progress"], False)
        self.assertIn("needs.pick.outputs.build", crashed["concurrency"]["group"])
        self.assertIn("--state all", run)
        self.assertIn("nightly_next_launch_smoke.py decide", run)
        # No second copy of the rollback's logic: nothing here writes the feed.
        self.assertNotRegex(self.text, r"upload-r2-object|R2_ENDPOINT|nightly_next_feed_rollback")

    def test_tooling_comes_from_feat_cmux_next_except_a_pull_request_into_it(self) -> None:
        self.assertEqual(self.workflow["env"]["TOOLING_REF"],
                         "${{ github.event_name == 'pull_request' && github.base_ref == 'feat-cmux-next' "
                         "&& github.sha || 'feat-cmux-next' }}")
        for name in ("smoke", "crashed"):
            checkout = self.jobs[name]["steps"][0]
            self.assertEqual(checkout["with"]["ref"], "${{ env.TOOLING_REF }}", name)

    def test_a_tooling_ref_without_the_tooling_judges_nothing(self) -> None:
        # A pull request into main runs before feat-cmux-next has the tooling: no verdict, so
        # nothing rolls back, nothing is cached, and the step does not fail.
        record = next(s for s in self.jobs["smoke"]["steps"] if s.get("name") == "Record the verdict")
        run = record["run"]
        guard = run.index("if [ ! -f scripts/ci/nightly_next_launch_smoke.py ]; then")
        self.assertLess(guard, run.index("nightly_next_launch_smoke.py verdict"))
        self.assertIn("exit 0", run[guard:run.index("fi", guard)])

    def test_a_cannot_run_is_retried_within_the_hour(self) -> None:
        # A pass is cached per build; a cannot-run only under a key for the pick's UTC hour, so
        # one transient infrastructure failure never stops a build from being smoked again.
        record = self.jobs["record"]
        key = record["steps"][-1]["with"]["key"]
        self.assertEqual(key, "${{ env.SMOKE_CACHE_PREFIX }}${{ needs.pick.outputs.build }}"
                              "${{ needs.smoke.outputs.verdict == 'cannot-run' && "
                              "format('-cannot-run-{0}', needs.pick.outputs.hour) || '' }}")
        steps = {step.get("id"): step for step in self.jobs["pick"]["steps"]}
        self.assertEqual(steps["seen"]["with"]["key"],
                         "${{ env.SMOKE_CACHE_PREFIX }}${{ steps.feed.outputs.build }}")
        self.assertEqual(steps["seen-hour"]["with"]["key"],
                         "${{ env.SMOKE_CACHE_PREFIX }}${{ steps.feed.outputs.build }}"
                         "-cannot-run-${{ steps.hour.outputs.hour }}")
        self.assertIn("date -u +%Y%m%d%H", steps["hour"]["run"])
        self.assertEqual(self.jobs["pick"]["outputs"]["hour"], "${{ steps.hour.outputs.hour }}")

    def test_a_crash_is_never_marked_smoked_so_a_failed_rollback_is_retried(self) -> None:
        record = self.jobs["record"]
        self.assertNotIn("crash'", record["if"].replace("'pass'", "").replace("'cannot-run'", ""))
        self.assertIn("needs.smoke.outputs.verdict == 'pass'", record["if"])
        self.assertIn("needs.smoke.outputs.verdict == 'cannot-run'", record["if"])

    def test_no_secrets_no_environment_and_only_the_rollbacks_permissions(self) -> None:
        # Older product pins perform placement in pick with a read-only App
        # token. Current pins route via mac-gui and no longer mint that token.
        pick = self.jobs["pick"]
        pick_steps = {step.get("id"): step for step in pick["steps"]}
        legacy_placement = "place" in pick_steps
        mints = [step for step in pick["steps"] if workflow_jobs.secret_names(step)]
        self.assertEqual(workflow_jobs.secret_names(self.workflow.get("env", {})), set())
        if legacy_placement:
            self.assertEqual([step.get("id") for step in mints], ["route-token"])
            self.assertIn("github.event_name != 'pull_request'", mints[0]["if"])
            self.assertEqual({key: value for key, value in mints[0]["with"].items() if key.startswith("permission-")},
                             {"permission-administration": "read", "permission-organization-self-hosted-runners": "read"})
            self.assertEqual(workflow_jobs.secret_names(pick), workflow_jobs.secret_names(mints[0]))
        else:
            self.assertEqual(workflow_jobs.secret_names(pick), set())
            self.assertNotIn("route-token", pick_steps)
            self.assertNotIn("runner", pick.get("outputs", {}))
        for name, job in self.jobs.items():
            if name != "pick":
                self.assertEqual(workflow_jobs.secret_names(job), set(), name)
        allowed = {"actions": "write", "contents": "read", "issues": "write"}
        self.assertEqual(self.workflow.get("permissions"), {})
        for name, job in self.jobs.items():
            if name == "pick":
                if legacy_placement:
                    self.assertEqual(workflow_jobs.resolve(job).environment,
                                     {"name": "${{ github.event_name != 'pull_request' && 'ci-routing-agent' || '' }}"})
                else:
                    self.assertIsNone(workflow_jobs.resolve(job).environment, name)
                # Pick has its own exact read-only permissions assertion below.
                continue
            self.assertIsNone(workflow_jobs.resolve(job).environment, name)
            for scope, level in (job.get("permissions") or {}).items():
                self.assertEqual(allowed.get(scope), level, f"{name}: {scope}: {level}")
        self.assertEqual(self.jobs["smoke"]["permissions"], {"contents": "read"})
        self.assertEqual(self.jobs["pick"]["permissions"], {"actions": "read"})
        self.assertEqual(pick_steps["in-flight"]["env"]["GH_TOKEN"], "${{ github.token }}")
        if legacy_placement:
            self.assertEqual(pick_steps["place"]["env"]["SNAPSHOT_TOKEN"], "${{ github.token }}")

    def test_it_never_cancels_and_its_mac_job_routes_owned_first(self) -> None:
        self.assertNotRegex(self.text, r"cancel-in-progress:\s*true")
        # Only a pull request's run is replaced by a newer push; a schedule or dispatch never is.
        self.assertEqual(self.workflow["concurrency"]["cancel-in-progress"], "${{ github.event_name == 'pull_request' }}")
        # A schedule or dispatch run is alone in its group, so a waiting one is never replaced.
        self.assertEqual(self.workflow["concurrency"]["group"],
                         "nightly-next-launch-smoke-${{ github.event_name == 'pull_request' && "
                         "format('pr-{0}', github.event.pull_request.number) || github.run_id }}")
        cells = workflow_jobs.runs_on_cells(self.jobs["smoke"])
        self.assertIsNotNone(cells, "smoke: runs-on has a matrix value nothing resolves")
        self.assertEqual(len(cells), 1, cells)
        runs_on = cells[0]
        self.assertTrue(runs_on.rstrip(" }").endswith("vars.CI_SIDE_LANE_RUNNER || fromJSON(vars.RUNNER_POOLS).macos_26"))
        self.assertLess(runs_on.index("CI_SIDE_LANE_RUNNER"), runs_on.rindex("fromJSON(vars.RUNNER_POOLS).macos_26"))
        for label in re.findall(r"'(macos-[^']+)'", runs_on):
            self.assertIn(f"github.repository_owner != 'manaflow-ai' && '{label}'", runs_on)


class InFlightTests(unittest.TestCase):
    """One smoke per build: a tick skips a build whose smoke another run has queued or running."""

    RUNS = [
        {"id": 5, "status": "queued", "event": "schedule"},       # this tick
        {"id": 4, "status": "queued", "event": "schedule"},       # smoke 200 waits for a Mac
        {"id": 3, "status": "in_progress", "event": "pull_request"},
        {"id": 2, "status": "completed", "event": "schedule"},
    ]
    JOBS = {
        4: [{"name": "pick", "conclusion": "success"}, {"name": "smoke 200", "status": "queued", "conclusion": None}],
        3: [{"name": "smoke 300", "status": "queued", "conclusion": None}],
        2: [{"name": "smoke 100", "status": "completed", "conclusion": "success"}],
        5: [{"name": "smoke 200", "status": "queued", "conclusion": None}],
    }

    def jobs_of(self, run: int) -> list[dict]:
        return self.JOBS.get(run, [])

    def test_a_queued_smoke_of_the_build_holds_it(self) -> None:
        self.assertEqual(smoke.in_flight(self.RUNS, self.jobs_of, 200, own_run=5), 4)
        self.assertEqual(smoke.in_flight(self.RUNS, self.jobs_of, "200", own_run=5), 4)

    def test_its_own_run_a_completed_run_and_another_build_hold_nothing(self) -> None:
        self.assertIsNone(smoke.in_flight(self.RUNS[1:], self.jobs_of, 200, own_run=4))  # only itself has one
        self.assertIsNone(smoke.in_flight(self.RUNS, self.jobs_of, 100, own_run=5))
        self.assertEqual(smoke.in_flight(self.RUNS, self.jobs_of, 300, own_run=5), 3)  # a pull request's smoke holds it
        self.assertIsNone(smoke.in_flight(self.RUNS, self.jobs_of, 400, own_run=5))

    def test_a_skipped_smoke_holds_nothing(self) -> None:
        runs = [{"id": 7, "status": "in_progress", "event": "schedule"}]
        skipped = {7: [{"name": "smoke 200", "status": "completed", "conclusion": "skipped"}]}
        self.assertIsNone(smoke.in_flight(runs, lambda run: skipped[run], 200, own_run=8))

    def test_a_smoke_done_while_its_run_still_records_holds_the_build(self) -> None:
        # The verdict is cached by the run's record job after the smoke: until the run completes,
        # a tick would not yet see the cache, so the build stays held.
        runs = [{"id": 7, "status": "in_progress", "event": "schedule"}]
        done = {7: [{"name": "smoke 200", "status": "completed", "conclusion": "success"}]}
        self.assertEqual(smoke.in_flight(runs, lambda run: done[run], 200, own_run=8), 7)

    def test_in_flight_short_circuits_newest_and_parallelizes_remaining_active_runs(self) -> None:
        import threading

        # 1. When the newest active run holds the build, older runs are not queried.
        seen_fast: list[int] = []
        runs = [
            {"id": 10, "status": "queued", "event": "schedule"},
            {"id": 9, "status": "queued", "event": "schedule"},
            {"id": 8, "status": "in_progress", "event": "schedule"},
        ]

        def fast_jobs(rid: int) -> list[dict]:
            seen_fast.append(rid)
            return [{"name": "smoke 200", "status": "queued", "conclusion": None}]

        self.assertEqual(smoke.in_flight(runs, fast_jobs, 200, own_run=11), 10)
        self.assertEqual(seen_fast, [10])

        # 2. When the newest active run is for another build, remaining active runs are checked concurrently.
        barrier = threading.Barrier(2, timeout=5.0)

        def parallel_jobs(rid: int) -> list[dict]:
            if rid in (9, 8):
                barrier.wait()
            if rid == 8:
                return [{"name": "smoke 200", "status": "in_progress", "conclusion": None}]
            return [{"name": "smoke 999", "status": "queued", "conclusion": None}]

        self.assertEqual(smoke.in_flight(runs, parallel_jobs, 200, own_run=11), 8)

    def test_a_scheduled_tick_starts_no_second_smoke(self) -> None:
        jobs = _load_yaml(WORKFLOW)["jobs"]
        steps = {step.get("id"): step for step in jobs["pick"]["steps"]}
        self.assertIn("nightly_next_launch_smoke.py in-flight", steps["in-flight"]["run"])
        self.assertEqual(jobs["pick"]["outputs"]["in_flight"], "${{ steps.in-flight.outputs.in_flight }}")
        self.assertIn("(github.event_name != 'schedule' || needs.pick.outputs.in_flight == '')", jobs["smoke"]["if"])
        if "place" in steps:
            self.assertIn("(github.event_name != 'schedule' || steps.in-flight.outputs.in_flight == '')",
                          steps["place"]["if"])
        else:
            needs = jobs["smoke"]["needs"]
            self.assertEqual([needs] if isinstance(needs, str) else needs, ["pick"])
            self.assertNotIn("runner", jobs["pick"].get("outputs", {}))
        # The job name is what in_flight() matches.
        self.assertEqual(jobs["smoke"]["name"], "smoke ${{ needs.pick.outputs.build }}")
        self.assertEqual(smoke.smoke_job(200), "smoke 200")

    def test_a_failed_read_is_unknown_and_warns_durably(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            summary = Path(tmp) / "summary.md"
            stdout, stderr = io.StringIO(), io.StringIO()
            with mock.patch.object(smoke, "read_in_flight", side_effect=TimeoutError("API timeout")), \
                 mock.patch.dict(os.environ, {"GITHUB_REPOSITORY": "manaflow-ai/cmux", "GITHUB_STEP_SUMMARY": str(summary)}, clear=False), \
                 contextlib.redirect_stdout(stdout), contextlib.redirect_stderr(stderr):
                self.assertEqual(smoke.main(["in-flight", "--build", "200"]), 0)
            self.assertEqual(stdout.getvalue().strip(), "in_flight=unknown")
            self.assertIn("::warning", stderr.getvalue())
            self.assertIn("in-flight state unknown", summary.read_text(encoding="utf-8"))
            self.assertIn("next scheduled tick", summary.read_text(encoding="utf-8"))

    def test_a_refused_token_falls_back_to_an_anonymous_read(self) -> None:
        import urllib.error
        from email.message import Message
        seen: list[str] = []

        class Answer(io.BytesIO):
            def __enter__(self): return self
            def __exit__(self, *_): return False

        def urlopen(request, timeout=0):
            token = request.headers.get("Authorization", "")
            seen.append(token)
            if token == "Bearer job":
                headers = Message(); headers["x-ratelimit-remaining"] = "0"
                raise urllib.error.HTTPError(request.full_url, 403, "Forbidden", headers,
                                             io.BytesIO(b'{"message": "API rate limit exceeded"}'))
            if "/runs?" in request.full_url:
                return Answer(json.dumps({"workflow_runs": [{"id": 7, "status": "in_progress"}]}).encode())
            return Answer(json.dumps({"jobs": [{"name": "smoke 200", "conclusion": None}]}).encode())

        env = {"GITHUB_REPOSITORY": "manaflow-ai/cmux", "GITHUB_RUN_ID": "9", "GH_TOKEN": "job"}
        with mock.patch.object(smoke.urllib.request, "urlopen", side_effect=urlopen):
            self.assertEqual(smoke.read_in_flight(200, env), 7)
        self.assertEqual(seen[0], "Bearer job")
        self.assertEqual(set(seen[1:]), {""})

    def test_every_read_refused_names_why(self) -> None:
        import urllib.error
        from email.message import Message

        def urlopen(request, timeout=0):
            headers = Message(); headers["x-ratelimit-remaining"] = "0"
            raise urllib.error.HTTPError(request.full_url, 403, "Forbidden", headers,
                                         io.BytesIO(b'{"message": "API rate limit exceeded for installation"}'))

        env = {"GITHUB_REPOSITORY": "manaflow-ai/cmux", "GH_TOKEN": "job"}
        with mock.patch.object(smoke.urllib.request, "urlopen", side_effect=urlopen):
            with self.assertRaises(RuntimeError) as caught:
                smoke.read_in_flight(200, env)
        self.assertIn("HTTP 403: API rate limit exceeded for installation: rate limit remaining 0", str(caught.exception))
        self.assertEqual(str(caught.exception).count("HTTP 403"), 2)


class PrePublishGateTests(unittest.TestCase):
    """nightly.yml smokes the DMG it would publish before an appcast names it."""

    @classmethod
    def setUpClass(cls) -> None:
        cls.jobs = _load_yaml(NIGHTLY)["jobs"]

    def smoke_step(self, job: str) -> tuple[list, int]:
        steps = self.jobs[job]["steps"]
        names = [step.get("name") for step in steps]
        self.assertEqual(names.count("Launch smoke from a fresh home"), 1, job)
        return steps, names.index("Launch smoke from a fresh home")

    def assert_gates(self, job: str, dmg: str) -> None:
        steps, index = self.smoke_step(job)
        step = steps[index]
        self.assertIn("scripts/ci/nightly-steps/launch-smoke-gate.sh", step["run"])
        self.assertIn(dmg, step["run"])
        # A crash fails the job: never continue-on-error, and it runs before the tested digests go up.
        self.assertNotIn("continue-on-error", step)
        self.assertLessEqual(int(step["timeout-minutes"]), 12)
        upload = [s.get("name") for s in steps].index("Upload tested DMG digests")
        self.assertLess(index, upload, f"{job}: the smoke must run before the tested digests upload")
        # The app runs only in a job without secrets or an environment.
        self.assertNotIn("environment", self.jobs[job])
        self.assertEqual(workflow_jobs.secret_names(self.jobs[job]), set())

    def test_this_runs_build_is_smoked_before_publish(self) -> None:
        self.assert_gates("verify-final-dmg-nightly", 'final-dmg/${CHANNEL_DMG_PREFIX}-arm64.dmg')
        steps, index = self.smoke_step("verify-final-dmg-nightly")
        condition = steps[index]["if"]
        self.assertIn("env.TRACK == 'nightly-next'", condition)
        self.assertIn("matrix.variant == 'arm64'", condition)
        # The harness comes from the workflow commit, not the build's (possibly older) checkout.
        self.assertIn(".publish-tooling/scripts/ci/nightly-steps/launch-smoke-gate.sh", steps[index]["run"])
        tooling = next(i for i, s in enumerate(steps) if s.get("with", {}).get("path") == ".publish-tooling")
        self.assertEqual(steps[tooling]["with"]["ref"], "${{ github.sha }}")
        self.assertLess(tooling, index)

    def test_a_recovered_build_is_smoked_before_publish(self) -> None:
        self.assert_gates("verify-recovered-nightly-next", 'recovered/${CHANNEL_DMG_PREFIX}-arm64.dmg')

    def test_publish_needs_both_verify_jobs_to_pass(self) -> None:
        publish = self.jobs["publish-nightly"]
        self.assertIn("verify-final-dmg-nightly", publish["needs"])
        self.assertIn("verify-recovered-nightly-next", publish["needs"])
        self.assertIn("needs.verify-final-dmg-nightly.result == 'success'", publish["if"])
        self.assertIn("needs.verify-recovered-nightly-next.result == 'success'", publish["if"])


@unittest.skipUnless(shutil.which("bash") and shutil.which("perl"), "needs bash and perl")
class GateScriptTests(unittest.TestCase):
    """launch-smoke-gate.sh against a stub harness: only a crash with launch evidence fails."""

    _OVERLAP_PASS_SOAK = (
        "import os, sys\n"
        "open(os.environ['STUB_CALLS'], 'a').write('soak ' + ' '.join(sys.argv[1:3]) + '\\n')\n"
        "print('{\"verdict\": \"pass\"}')\n"
        "sys.exit(0)\n"
    )
    _OVERLAP_FAIL_SOAK = "import sys; print('soak-hang-evidence'); sys.exit(1)\n"
    _OVERLAP_SLEEP_SOAK = "import time; time.sleep(30)\n"
    _STALE_NO_HOME = {"verdict": "fail", "pid": 9, "exit": -11, "failures": ["stale crash"]}
    _STALE_OLD_CRASH = {"verdict": "fail", "pid": 9, "exit": -11, "failures": ["the app exited (signal 11) 2.6s after launch"]}
    _STALE_OLD_PASS = {"verdict": "pass", "pid": 9}

    @staticmethod
    def _cache_key(plan: list[str], attempt_seconds: str, stale: dict | None,
                   stale_folder: bool, summary: str, soak: int | None, mounted: bool,
                   soak_code: str | None, soak_wait: str = "60") -> tuple:
        stale_key = None if stale is None else json.dumps(stale, sort_keys=True)
        return (tuple(plan), attempt_seconds, stale_key, stale_folder, summary, soak, mounted, soak_code, soak_wait)

    @staticmethod
    def _prepare_gate_dir(root: Path, plan: list[str], attempt_seconds: str = "60",
                          stale: dict | None = None, stale_folder: bool = False,
                          summary: str = "summary.md", soak: int | None = 0,
                          mounted: bool = False, soak_code: str | None = None,
                          soak_wait: str | None = None) -> tuple[list[str], dict[str, str], Path, Path, str]:
        if True:
            calls = root / "calls.log"
            ci = root / "scripts" / "ci"
            (ci / "nightly-steps").mkdir(parents=True)
            (ci / "frame-pacing").mkdir()
            (ci / "lib").mkdir()
            shutil.copy(GATE, ci / "nightly-steps" / GATE.name)
            shutil.copy(ROOT / "scripts" / "ci" / "nightly_next_launch_smoke.py", ci)
            shutil.copy(ROOT / "scripts" / "ci" / "lib" / "signing-runtime-guard.sh", ci / "lib")
            (ci / "frame-pacing" / "console-session.sh").write_text('#!/usr/bin/env bash\nexec "$@"\n')
            (ci / "frame-pacing" / "console-session.sh").chmod(0o755)
            # The stub harness: attempt N follows PLAN[N-1] (pass, crash, cannot-run or hang; seeded-crash,
            # seeded-not-run and seeded-cannot-run are what the real harness reports of its second arm). It
            # refuses a call that does not ask for both arms.
            (ci / "fresh_home_launch_smoke.py").write_text(
                "import json, os, signal, sys, time\n"
                "open(os.environ['STUB_CALLS'], 'a').write('smoke ' + ' '.join(sys.argv[1:3]) + '\\n')\n"
                "out = sys.argv[sys.argv.index('--out') + 1]\n"
                "if sys.argv[sys.argv.index('--arms') + 1:][:1] != ['empty,seeded']:\n    sys.exit(2)\n"
                "n = int(out.rsplit('-', 1)[1])\n"
                "kind = os.environ['STUB_PLAN'].split(',')[n - 1]\n"
                "if kind == 'hang':\n"
                # A harness stopped by SIGTERM cleans up, and even an exit 1 with a fail report is no crash.
                "    def stop(*_):\n"
                "        open(os.path.join(out, 'cleaned'), 'w').close()\n"
                "        open(os.path.join(out, 'report.json'), 'w').write(json.dumps({'verdict': 'fail', 'pid': 1}))\n"
                "        sys.exit(1)\n"
                "    signal.signal(signal.SIGTERM, stop)\n    time.sleep(30)\n"
                "if kind == 'stubborn':\n    signal.signal(signal.SIGTERM, signal.SIG_IGN)\n    time.sleep(30)\n"
                # What the real harness does when it is cut after its verdict (in the system log read or the wait
                # for a late report): it stops, writes the report it has and exits 128 + SIGTERM.
                "if kind in ('cut-crash', 'cut-no-home', 'cut-daemon-down'):\n"
                "    def cut(*_):\n"
                "        said = {'verdict': 'fail', 'pid': 2, 'exit': -11, 'arm': 'seeded',\n"
                "                'failures': ['seeded home: the app exited (signal 11) 2.6s after launch'],\n"
                "                'arms': {'empty': {'verdict': 'pass', 'exit': None}, 'seeded': {'verdict': 'fail', 'exit': -11}}}\n"
                "        if kind == 'cut-no-home':\n"
                "            said = {'verdict': 'fail', 'pid': 1, 'exit': None, 'failures': ['Home did not render within 90s']}\n"
                "        if kind == 'cut-daemon-down':\n"
                "            said = {'verdict': 'fail', 'pid': 1, 'exit': None, 'arm': 'empty',\n"
                "                    'daemon_down': 'not connected', 'failures': ['the daemon was not connected']}\n"
                "        open(os.path.join(out, 'report.json'), 'w').write(json.dumps(said))\n"
                "        sys.exit(143)\n"
                "    signal.signal(signal.SIGTERM, cut)\n    time.sleep(30)\n"
                # As the real harness: the daemon is read only for a caller that asks (--daemon), else a pass.
                "if 'daemon-' in kind and '--daemon' not in sys.argv:\n    kind = 'pass'\n"
                # As the real harness with --daemon: a launch that passed has its reads (the report's `daemon` is the
                # empty home's, the seeded arm has its own).
                "empty = {'verdict': 'pass', 'exit': None}\n"
                "up = [{'state': 'connected', 'failure': None}]\n"
                "silent = [{'state': None, 'failure': None}]\n"
                "report = {'pass': {'verdict': 'pass', 'pid': 1, 'arm': 'empty', 'daemon': up,"
                " 'arms': {'empty': empty, 'seeded': {'verdict': 'pass', 'daemon': up}}},"
                " 'daemon-silent': {'verdict': 'pass', 'pid': 1, 'arm': 'empty', 'daemon': silent,"
                " 'arms': {'empty': empty, 'seeded': {'verdict': 'pass', 'daemon': up}}},"
                " 'seeded-daemon-silent': {'verdict': 'pass', 'pid': 1, 'arm': 'empty', 'daemon': up,"
                " 'arms': {'empty': empty, 'seeded': {'verdict': 'pass',"
                " 'daemon': [{'state': 'disconnected', 'failure': None}] + silent}}},"
                " 'daemon-reconnected': {'verdict': 'pass', 'pid': 1, 'arm': 'empty',"
                " 'daemon': [{'state': 'disconnected', 'failure': None}] + up,"
                " 'arms': {'empty': empty, 'seeded': {'verdict': 'pass', 'daemon': up}}},"
                " 'daemon-unasked': {'verdict': 'pass', 'pid': 1, 'arm': 'empty',"
                " 'arms': {'empty': empty, 'seeded': {'verdict': 'pass'}}},"
                " 'crash': {'verdict': 'fail', 'pid': 1, 'exit': -11, 'arm': 'empty',"
                " 'failures': ['the app exited (signal 11)']},"
                " 'seeded-crash': {'verdict': 'fail', 'pid': 2, 'exit': -11, 'arm': 'seeded',"
                " 'failures': ['seeded home: the app exited (signal 11) 2.5s after launch'],"
                " 'arms': {'empty': empty, 'seeded': {'verdict': 'fail', 'exit': -11}}},"
                " 'daemon-down': {'verdict': 'fail', 'pid': 1, 'exit': None, 'arm': 'empty', 'daemon_down': 'not connected',"
                " 'failures': ['the daemon was not connected']},"
                " 'seeded-no-home': {'verdict': 'fail', 'pid': 2, 'exit': None, 'arm': 'seeded',"
                " 'failures': ['seeded home: Home did not render'],"
                " 'arms': {'empty': empty, 'seeded': {'verdict': 'fail', 'exit': None}}},"
                " 'seeded-daemon-down': {'verdict': 'fail', 'pid': 2, 'exit': None, 'arm': 'seeded',"
                " 'daemon_down': 'not connected', 'failures': ['seeded home: the daemon was not connected'],"
                " 'arms': {'empty': empty, 'seeded': {'verdict': 'fail', 'exit': None}}},"
                " 'daemon-other': {'verdict': 'pass', 'pid': 1, 'arm': 'empty',"
                " 'daemon': [{'state': 'connected', 'failure': None, 'of_launch': False}],"
                " 'arms': {'empty': empty, 'seeded': {'verdict': 'pass'}}},"
                " 'seeded-not-run': {'verdict': 'pass', 'pid': 1, 'arm': 'empty', 'daemon': up,"
                " 'arms': {'empty': empty, 'seeded': {'verdict': 'not-run', 'reason': 'its cookie sync did not read\\nthe seeded store'}}},"
                " 'seeded-cannot-run': {'verdict': 'pass', 'pid': 1, 'arm': 'empty', 'daemon': up,"
                " 'arms': {'empty': empty, 'seeded': {'verdict': 'cannot-run', 'reason': 'RuntimeError: no seed today'}}},"
                " 'cannot-run': {'verdict': 'cannot-run'}}[kind]\n"
                "open(os.path.join(out, 'report.json'), 'w').write(json.dumps(report))\n"
                "open(os.path.join(out, 'app.log'), 'w').write('log\\n')\n"
                "sys.exit({'pass': 0, 'crash': 1, 'seeded-crash': 1, 'seeded-not-run': 0, 'seeded-cannot-run': 0,"
                " 'daemon-down': 1, 'seeded-daemon-down': 1, 'daemon-other': 0, 'daemon-silent': 0,"
                " 'seeded-daemon-silent': 0, 'daemon-unasked': 0, 'daemon-reconnected': 0,"
                " 'seeded-no-home': 1, 'cannot-run': 3}[kind])\n")
            # The stub acpmux soak (acpmux_soak.py) exits SOAK; None: the tooling has no soak.
            if soak is not None:
                (ci / "acpmux_soak.py").write_text(
                    soak_code if soak_code is not None else
                    "import os, sys\n"
                    "assert sys.argv[1] in ('--dmg', '--mounted-app') and '--out' in sys.argv, sys.argv\n"
                    "open(os.environ['STUB_CALLS'], 'a').write('soak ' + ' '.join(sys.argv[1:3]) + '\\n')\n"
                    f"sys.exit({soak})\n")
            dmg = root / "app.dmg"
            dmg.write_bytes(b"dmg")
            (root / "runner").mkdir()
            if stale is not None:  # a report that an earlier run of the gate left in this RUNNER_TEMP
                for n in (1, 2):
                    (root / "runner" / "launch-smoke" / f"attempt-{n}").mkdir(parents=True)
                    (root / "runner" / "launch-smoke" / f"attempt-{n}" / "report.json").write_text(json.dumps(stale))
            if stale_folder:
                (root / "runner" / "launch-smoke" / "attempt-1" / "report.json" / "kept").mkdir(parents=True)
            env = {"PATH": os.environ["PATH"], "RUNNER_TEMP": str(root / "runner"), "STUB_PLAN": ",".join(plan),
                   "LAUNCH_SMOKE_ATTEMPT_SECONDS": attempt_seconds, "LAUNCH_SMOKE_KILL_GRACE": "1",
                   "GITHUB_STEP_SUMMARY": str(root / summary), "STUB_CALLS": str(calls),
                   "LAUNCH_SMOKE_SOAK_WAIT": soak_wait if soak_wait is not None else os.environ.get("LAUNCH_SMOKE_SOAK_WAIT", "60")}
            if mounted:
                # The job's one mount of this DMG (final-dmg-mount.sh): the stub names the app in it.
                (ci / "nightly-steps" / "final-dmg-mount.sh").write_text(
                    '[ "$1" = app ] && [ "$2" = "$STUB_DMG" ] && echo "$CMUX_FINAL_DMG_MOUNT/cmux.app"\n')
                env.update(CMUX_FINAL_DMG_MOUNT=str(root / "mnt"), STUB_DMG=str(dmg))
            return ["bash", str(ci / "nightly-steps" / GATE.name), str(dmg)], env, calls, root, summary

    @staticmethod
    def _run_prepared_gate(prepared: tuple[list[str], dict[str, str], Path, Path, str]) -> tuple[int, str, bool, list[str], Path, str]:
        cmd, env, calls, root, summary = prepared
        result = subprocess.run(cmd, env=env, capture_output=True, text=True, timeout=60, stdin=subprocess.DEVNULL)
        cleaned = (root / "runner" / "launch-smoke" / "attempt-1" / "cleaned").exists()
        call_lines = calls.read_text().splitlines() if calls.exists() else []
        summary_text = (root / summary).read_text() if (root / summary).exists() else ""
        return result.returncode, result.stdout + result.stderr, cleaned, call_lines, root, summary_text

    @classmethod
    def _exec_gate(cls, plan: list[str], attempt_seconds: str = "60", stale: dict | None = None,
                   stale_folder: bool = False, summary: str = "summary.md",
                   soak: int | None = 0, mounted: bool = False,
                   soak_code: str | None = None, soak_wait: str | None = None) -> tuple[int, str, bool, list[str], Path, str]:
        with tempfile.TemporaryDirectory() as tmp:
            prepared = cls._prepare_gate_dir(
                Path(tmp), plan, attempt_seconds, stale, stale_folder, summary, soak, mounted, soak_code, soak_wait
            )
            return cls._run_prepared_gate(prepared)

    @classmethod
    def setUpClass(cls) -> None:
        scenarios = (
            (["pass"], {}),
            (["crash", "pass"], {}),
            (["pass"], {"soak": 1}),
            (["pass"], {"soak": 3}),
            (["pass"], {"soak": None}),
            (["pass"], {"soak": 0, "mounted": True, "soak_code": cls._OVERLAP_PASS_SOAK}),
            (["pass"], {"soak": 1, "mounted": True, "soak_code": cls._OVERLAP_FAIL_SOAK}),
            (["crash", "crash"], {"soak": 0, "mounted": True, "soak_code": cls._OVERLAP_SLEEP_SOAK}),
            (["crash", "crash"], {}),
            (["seeded-crash", "seeded-crash"], {}),
            (["daemon-down", "daemon-down"], {}),
            (["seeded-daemon-down", "seeded-daemon-down"], {}),
            (["daemon-down", "crash"], {}),
            (["crash", "daemon-down"], {}),
            (["seeded-daemon-down", "daemon-down"], {}),
            (["crash", "seeded-crash"], {}),
            (["cut-daemon-down", "cut-daemon-down"], {"attempt_seconds": "1"}),
            (["cut-daemon-down", "daemon-down"], {"attempt_seconds": "1"}),
            (["cut-daemon-down", "pass"], {"attempt_seconds": "1"}),
            (["cut-daemon-down", "cut-no-home"], {"attempt_seconds": "1"}),
            (["cut-daemon-down", "hang"], {"attempt_seconds": "1"}),
            (["daemon-silent"], {}),
            (["seeded-daemon-silent"], {}),
            (["daemon-unasked"], {}),
            (["daemon-reconnected"], {}),
            (["daemon-down", "pass"], {}),
            (["seeded-not-run"], {}),
            (["seeded-cannot-run"], {}),
            (["daemon-other"], {}),
            (["seeded-not-run"], {"summary": "gone/summary.md"}),
            (["daemon-silent"], {"summary": "gone/summary.md"}),
            (["seeded-daemon-silent"], {"summary": "gone/summary.md"}),
            (["daemon-unasked"], {"summary": "gone/summary.md"}),
            (["pass"], {"summary": "gone/summary.md"}),
            (["daemon-down", "crash"], {"summary": "gone/summary.md"}),
            (["cannot-run"], {"summary": "gone/summary.md"}),
            (["daemon-other", "pass"], {}),
            (["daemon-down", "cannot-run"], {}),
            (["daemon-down"], {}),
            (["seeded-daemon-down", "seeded-not-run"], {}),
            (["seeded-crash", "pass"], {}),
            (["seeded-crash", "cannot-run"], {}),
            (["crash", "pass"], {"mounted": True}),
            (["cannot-run"], {}),
            (["crash", "cannot-run"], {}),
            (["seeded-no-home", "pass"], {"stale": cls._STALE_NO_HOME}),
            (["seeded-no-home", "seeded-crash"], {"stale": cls._STALE_NO_HOME}),
            (["hang"], {"attempt_seconds": "1"}),
            (["cut-crash", "cut-crash"], {"attempt_seconds": "1"}),
            (["cut-crash", "seeded-crash"], {"attempt_seconds": "1"}),
            (["crash", "cut-crash"], {"attempt_seconds": "1"}),
            (["cut-crash", "pass"], {"attempt_seconds": "1"}),
            (["cut-crash", "cannot-run"], {"attempt_seconds": "1"}),
            (["cut-crash", "hang"], {"attempt_seconds": "1"}),
            (["cut-crash", "cut-no-home"], {"attempt_seconds": "1"}),
            (["seeded-crash", "hang"], {"attempt_seconds": "1"}),
            (["cut-no-home", "crash"], {"attempt_seconds": "1"}),
            (["hang", "crash"], {"attempt_seconds": "1"}),
            (["stubborn", "crash"], {"attempt_seconds": "1"}),
            (["stubborn", "stubborn"], {"attempt_seconds": "1", "stale": cls._STALE_OLD_CRASH}),
            (["stubborn"], {"attempt_seconds": "1", "stale": cls._STALE_OLD_CRASH}),
            (["crash", "crash"], {"stale_folder": True}),
            (["cut-crash", "cut-crash"], {"attempt_seconds": "1", "stale": cls._STALE_OLD_PASS}),
            (["stubborn"], {"attempt_seconds": "1"}),
            (["seeded-no-home"], {"soak": 0, "mounted": True,
                                  "soak_code": "import sys, time; time.sleep(0.2); print('soak-evidence'); sys.exit(0)\n"}),
            (["seeded-no-home"], {"soak": 1, "mounted": True,
                                  "soak_code": "import sys, time; time.sleep(0.2); print('soak-evidence'); sys.exit(1)\n"}),
            (["seeded-no-home"], {"soak": 3, "mounted": True,
                                  "soak_code": "import sys, time; time.sleep(0.2); print('soak-evidence'); sys.exit(3)\n"}),
            (["seeded-no-home"], {"mounted": True, "soak_wait": "1",
                                  "soak_code": "import time; time.sleep(50)  # past the wait\n"}),
        )
        cls._gate_cache = {}
        base_dir = Path(tempfile.mkdtemp(prefix="gate-prewarm-"))
        cls.addClassCleanup(shutil.rmtree, base_dir, True)
        cpus = os.cpu_count() or 4
        # Timed scenarios wait on 1-2s stub sleeps (near-zero CPU); scheduling the longest 2-attempt
        # timed cases first across a bounded pool overlaps all stub sleeps into one wave.
        pool_workers = min(len(scenarios), min(24, max(12, cpus * 2)))

        fast_items = []
        timed_items = []
        seen_keys = set()
        for index, (plan, kwargs) in enumerate(scenarios):
            attempt_seconds = kwargs.get("attempt_seconds", "60")
            soak_wait = kwargs.get("soak_wait", "60")
            key = cls._cache_key(
                plan,
                attempt_seconds,
                kwargs.get("stale"),
                kwargs.get("stale_folder", False),
                kwargs.get("summary", "summary.md"),
                kwargs.get("soak", 0),
                kwargs.get("mounted", False),
                kwargs.get("soak_code"),
                soak_wait,
            )
            if key in seen_keys:
                continue
            seen_keys.add(key)
            scenario_root = base_dir / f"s-{index}"
            scenario_root.mkdir()
            prepared = cls._prepare_gate_dir(scenario_root, plan, **kwargs)
            is_timed = attempt_seconds != "60" or kwargs.get("soak_code") is not None
            if is_timed:
                # 2-attempt timed scenarios sleep up to 2x longer than 1-attempt ones: start them first.
                timed_items.append((0 if len(plan) >= 2 else 1, key, prepared))
            else:
                fast_items.append((key, prepared))

        timed_items.sort(key=lambda row: row[0])
        ordered_timed = [(k, p) for _, k, p in timed_items]

        def run_item(item):
            key, prepared = item
            return key, cls._run_prepared_gate(prepared)

        with ThreadPoolExecutor(max_workers=pool_workers) as pool:
            for key, outcome in pool.map(run_item, [*ordered_timed, *fast_items]):
                cls._gate_cache[key] = outcome

    def run_gate(self, plan: list[str], attempt_seconds: str = "60", stale: dict | None = None,
                 stale_folder: bool = False, summary: str = "summary.md",
                 soak: int | None = 0, mounted: bool = False,
                 soak_code: str | None = None) -> tuple[int, str, bool]:
        soak_wait = os.environ.get("LAUNCH_SMOKE_SOAK_WAIT", "60")
        key = self._cache_key(plan, attempt_seconds, stale, stale_folder, summary, soak, mounted, soak_code, soak_wait)
        outcome = self._gate_cache.get(key)
        if outcome is None:
            outcome = self._exec_gate(plan, attempt_seconds, stale, stale_folder, summary, soak, mounted, soak_code, soak_wait)
            self._gate_cache[key] = outcome
        code, output, cleaned, call_lines, root, summary_text = outcome
        self.call_lines = list(call_lines)
        self.root = root
        self.summary = summary_text
        return code, output, cleaned

    def test_a_pass_passes(self) -> None:
        self.assertEqual(self.run_gate(["pass"])[0], 0)
        self.assertEqual(self.run_gate(["crash", "pass"])[0], 0)

    def test_a_launch_that_passes_with_an_acpmux_that_stalls_under_the_soak_holds_the_build(self) -> None:
        # cmux#65717: NIGHTLY 4614691423701 launched and connected its daemon, and its acpmux deadlocked on the
        # first read of a chat with an agent message after the update's restart.
        status, output, _ = self.run_gate(["pass"], soak=1)
        self.assertEqual(status, 1, output)
        self.assertIn("acpmux soak", output)
        self.assertIn("not published", output)
        self.assertIn("stall", self.summary)

    def test_an_acpmux_soak_that_could_not_run_or_is_missing_never_holds_the_build(self) -> None:
        for soak in (3, None):
            status, output, _ = self.run_gate(["pass"], soak=soak)
            self.assertEqual(status, 0, output)
            self.assertIn("::warning title=nightly-next acpmux soak::", output)

    def test_overlap_soak_runs_beside_smoke_on_shared_mount_and_surfaces_stall_or_cleans_up_on_crash(self) -> None:
        # With a shared mount, acpmux_soak runs concurrently by default and still gates pass.
        status, output, _ = self.run_gate(
            ["pass"], soak=0, mounted=True,
            soak_code=(
                "import os, sys\n"
                "open(os.environ['STUB_CALLS'], 'a').write('soak ' + ' '.join(sys.argv[1:3]) + '\\n')\n"
                "print('{\"verdict\": \"pass\"}')\n"
                "sys.exit(0)\n"
            ),
        )
        self.assertEqual(status, 0, output)
        self.assertIn('"verdict": "pass"', output)
        self.assertIn("acpmux soak: pass", self.summary)
        app = str(self.root / "mnt" / "cmux.app")
        self.assertCountEqual(self.call_lines, [f"smoke --app {app}", f"soak --mounted-app {app}"])

        # A stalling overlapped soak still holds the build and prints its evidence.
        status, output, _ = self.run_gate(
            ["pass"], soak=1, mounted=True,
            soak_code="import sys; print('soak-hang-evidence'); sys.exit(1)\n",
        )
        self.assertEqual(status, 1, output)
        self.assertIn("soak-hang-evidence", output)
        self.assertIn("acpmux soak", output)

        # On launch smoke crash, the background soak is stopped before exit (no stray process left behind).
        status, output, _ = self.run_gate(
            ["crash", "crash"], soak=0, mounted=True,
            soak_code="import time; time.sleep(30)\n",
        )
        self.assertEqual(status, 1, output)
        self.assertIn("not published", output)

    def test_a_crash_on_both_attempts_holds_the_build(self) -> None:
        status, output, _ = self.run_gate(["crash", "crash"])
        self.assertEqual(status, 1, output)
        self.assertIn("not published", output)

    def test_a_crash_from_the_seeded_home_on_both_attempts_holds_the_build_and_names_that_home(self) -> None:
        status, output, _ = self.run_gate(["seeded-crash", "seeded-crash"])
        self.assertEqual(status, 1, output)
        self.assertIn("from a seeded home (imported-cookie sync on) on both attempts", output)
        self.assertIn("not published", output)
        self.assertNotIn("from a seeded home", self.run_gate(["crash", "crash"])[1])

    def test_a_daemon_that_is_down_on_both_attempts_holds_the_build_and_the_gate_says_so(self) -> None:
        status, output, _ = self.run_gate(["daemon-down", "daemon-down"])
        self.assertEqual(status, 1, output)
        self.assertIn("the app's daemon was not connected after launch from a fresh home on both attempts", output)
        self.assertIn("not published", output)
        self.assertNotIn("crashed at launch", output)
        self.assertIn("### Launch smoke: crash", self.summary)
        self.assertIn("the daemon was not connected", self.summary)
        status, output, _ = self.run_gate(["seeded-daemon-down", "seeded-daemon-down"])
        self.assertEqual(status, 1, output)
        self.assertIn("the app's daemon was not connected after launch from a seeded home (imported-cookie sync on) "
                      "on both attempts", output)

    def test_a_held_build_whose_2_attempts_failed_in_2_ways_is_told_each_attempts_own_cause(self) -> None:
        # The error line took its cause from the last attempt and said "on both attempts": for a daemon that was
        # down and then a crash it said "crashed at launch ... on both attempts", which was not true. A person who
        # reads a held nightly gets each attempt's cause and home.
        down, crash = "the app's daemon was not connected after launch", "the app crashed at launch"
        fresh, seeded = "from a fresh home", "from a seeded home (imported-cookie sync on)"
        for plan, first, second in ((["daemon-down", "crash"], f"{down} {fresh}", f"{crash} {fresh}"),
                                    (["crash", "daemon-down"], f"{crash} {fresh}", f"{down} {fresh}"),
                                    (["seeded-daemon-down", "daemon-down"], f"{down} {seeded}", f"{down} {fresh}"),
                                    (["crash", "seeded-crash"], f"{crash} {fresh}", f"{crash} {seeded}")):
            status, output, _ = self.run_gate(plan)
            self.assertEqual(status, 1, (plan, output))
            self.assertIn(f"::error title=nightly-next launch smoke::{first} on attempt 1, and {second} on attempt 2; "
                          "this build is not published", output, plan)
            self.assertNotIn("on both attempts", output, plan)
        # The same cause in the same home stays one sentence.
        self.assertIn(f"::error title=nightly-next launch smoke::{crash} from a fresh home on both attempts; "
                      "this build is not published", self.run_gate(["crash", "crash"])[1])

    def test_a_daemon_that_a_cut_attempt_saw_down_holds_as_a_cut_crash_holds(self) -> None:
        # The gate reads a cut attempt with --daemon too (its `attempt` call): without it a cut attempt whose report
        # says `daemon_down` ends the check, and a build with a dead daemon and slow evidence is published.
        status, output, _ = self.run_gate(["cut-daemon-down", "cut-daemon-down"], attempt_seconds="1")
        self.assertEqual(status, 1, output)
        self.assertIn("launch smoke attempt 2: exit 124", output)
        self.assertIn("the app's daemon was not connected after launch from a fresh home on both attempts", output)
        status, output, _ = self.run_gate(["cut-daemon-down", "daemon-down"], attempt_seconds="1")
        self.assertEqual(status, 1, output)
        for plan in (["cut-daemon-down", "pass"], ["cut-daemon-down", "cut-no-home"], ["cut-daemon-down", "hang"]):
            status, output, _ = self.run_gate(plan, attempt_seconds="1")
            self.assertEqual(status, 0, (plan, output))
            self.assertIn("launch smoke attempt 2: exit", output, plan)

    def test_a_pass_whose_daemon_was_not_judged_says_so_and_holds_nothing(self) -> None:
        # A read with no state (no answer, no field) is not judged, and the harness passes the launch. The gate
        # printed "launch smoke passed" and no more: if the app renames the field, the check is off and nobody
        # sees it. Said as the seeded home's arm is said: a warning and a summary line, never a hold.
        why = "(the app gave no connected state when it was asked)"
        for kind, where in (("daemon-silent", "in the empty home"), ("seeded-daemon-silent", "in the seeded home"),
                            ("daemon-unasked", "in the empty home and in the seeded home")):
            status, output, _ = self.run_gate([kind])
            self.assertEqual(status, 0, (kind, output))
            self.assertIn("launch smoke passed", output, kind)
            self.assertIn(f"::warning title=nightly-next launch smoke::the daemon was not judged {where} {why}; "
                          "the app launched and the build is not held", output, kind)
            self.assertIn("### Launch smoke: pass", self.summary, kind)
            self.assertIn(f"Daemon: the daemon was not judged {where} {why}. The app launched; the build is not held.",
                          self.summary, kind)
        # A launch whose reads end "connected" says nothing of it (the LAST read counts: a daemon that was
        # connected again at the second read was judged); nor does a seeded home that did not pass (it has its
        # own line), a daemon of another launch (its own warning) or a held build.
        for plan in (["pass"], ["daemon-reconnected"], ["daemon-down", "pass"], ["seeded-not-run"],
                     ["seeded-cannot-run"], ["daemon-other"], ["daemon-down", "daemon-down"]):
            _, output, _ = self.run_gate(plan)
            self.assertNotIn("the daemon was not judged", output + self.summary, plan)

    def test_a_pass_stays_a_pass_when_the_job_summary_cannot_be_written(self) -> None:
        # The pass branch ended with a write to the job summary. When that write fails (a runner fault: the file's
        # folder is gone), its status was the script's: exit 1 with "launch smoke passed" and no error line, which
        # holds a build that passed. Before the daemon line it was the seeded home's line that did so.
        for kind in ("seeded-not-run", "daemon-silent", "seeded-daemon-silent", "daemon-unasked", "pass"):
            with self.subTest(kind=kind):
                status, output, _ = self.run_gate([kind], summary="gone/summary.md")
                self.assertEqual(status, 0, output)
                self.assertIn("launch smoke passed", output)
        # What is held stays held, and what could not run stays a warning.
        status, output, _ = self.run_gate(["daemon-down", "crash"], summary="gone/summary.md")
        self.assertEqual(status, 1, output)
        self.assertIn("this build is not published", output)
        status, output, _ = self.run_gate(["cannot-run"], summary="gone/summary.md")
        self.assertEqual(status, 0, output)
        self.assertIn("::warning", output)

    def test_a_pass_with_the_daemon_of_another_launch_is_a_warning_and_never_a_pass(self) -> None:
        status, output, _ = self.run_gate(["daemon-other", "pass"])
        self.assertEqual(status, 0, output)
        self.assertNotIn("launch smoke attempt 2", output)  # as each cannot-run: no second attempt
        self.assertIn("::warning title=nightly-next launch smoke::the app launched, but the daemon that it used was "
                      "not of this launch (another build of its session is live on this account), so its daemon was "
                      "not judged; the build is not held", output)
        self.assertNotIn("launch smoke passed", output)
        self.assertIn("### Launch smoke: cannot-run", self.summary)

    def test_a_daemon_that_is_down_on_one_attempt_never_holds_the_build(self) -> None:
        for plan in (["daemon-down", "pass"], ["daemon-down", "cannot-run"], ["daemon-down"],
                     ["seeded-daemon-down", "seeded-not-run"], ["crash", "pass"]):
            status, output, _ = self.run_gate(plan)
            self.assertEqual(status, 0, (plan, output))
            self.assertNotIn("not published", output, plan)

    def test_one_seeded_crash_or_a_seeded_home_that_did_not_run_never_holds_the_build(self) -> None:
        self.assertEqual(self.run_gate(["seeded-crash", "pass"])[0], 0)
        self.assertEqual(self.run_gate(["seeded-crash", "cannot-run"])[0], 0)
        status, output, _ = self.run_gate(["seeded-not-run"])
        self.assertEqual(status, 0, output)
        self.assertIn("launch smoke passed", output)

    def test_a_pass_with_a_seeded_home_that_was_not_checked_says_so_and_holds_nothing(self) -> None:
        said = "the seeded home (imported-cookie sync on) was not checked"
        for kind, why in (("seeded-not-run", "(not-run: its cookie sync did not read the seeded store)"),
                          ("seeded-cannot-run", "(cannot-run: RuntimeError: no seed today)")):
            status, output, _ = self.run_gate([kind])
            self.assertEqual(status, 0, output)
            self.assertIn(f"::warning title=nightly-next launch smoke::{said} {why}; the empty home passed and "
                          "the build is not held", output)
            self.assertIn("### Launch smoke: pass", self.summary)
            self.assertIn(f"Seeded home: {said} {why}. The empty home passed; the build is not held.", self.summary)
        # A pass of both homes says nothing of it; nor does a crash.
        for plan in (["pass"], ["seeded-crash", "pass"], ["crash", "crash"], ["seeded-crash", "seeded-crash"]):
            _, output, _ = self.run_gate(plan)
            self.assertNotIn("was not checked", output + self.summary, plan)

    def test_the_gate_asks_the_harness_for_both_homes_in_its_one_call(self) -> None:
        text = GATE.read_text()
        self.assertEqual(text.count("fresh_home_launch_smoke.py\" \\\n"), 1)  # one call: no second launch step
        self.assertIn('"${source_args[@]}" --out "$out" --arms empty,seeded --daemon &', text)
        self.assertIn('source_args=(--dmg "$dmg")', text)

    def test_the_job_s_one_mount_of_the_dmg_is_read_and_never_attached_again(self) -> None:
        # Without a shared mount the harness and the soak attach the DMG themselves, as before.
        self.assertEqual(self.run_gate(["pass"])[0], 0)
        dmg = str(self.root / "app.dmg")
        self.assertEqual(self.call_lines, [f"smoke --dmg {dmg}", f"soak --dmg {dmg}"])
        # With one, both copy the app out of it (run 47706480801: a second attach beside the smoke's was refused).
        self.assertEqual(self.run_gate(["crash", "pass"], mounted=True)[0], 0)
        app = str(self.root / "mnt" / "cmux.app")
        self.assertCountEqual(self.call_lines, [f"smoke --app {app}", f"smoke --app {app}", f"soak --mounted-app {app}"])

    def test_what_could_not_run_never_holds_the_build(self) -> None:
        status, output, _ = self.run_gate(["cannot-run"])
        self.assertEqual(status, 0, output)
        self.assertIn("::warning", output)
        self.assertEqual(self.run_gate(["crash", "cannot-run"])[0], 0)

    def test_a_smoke_with_no_verdict_says_why_and_keeps_the_soaks_result(self) -> None:
        # 2026-12-19 to 25: every Nightly was cannot-run, the warning did not say why, and the soak was stopped with
        # its result dropped.
        for code, said in ((0, "acpmux soak: pass"), (1, "acpmux soak: **stall**"),
                           (3, "acpmux soak: could not run (exit 3)")):
            with self.subTest(code=code):
                status, output, _ = self.run_gate(
                    ["seeded-no-home"], soak=code, mounted=True,
                    soak_code=f"import sys, time; time.sleep(0.2); print('soak-evidence'); sys.exit({code})\n")
                self.assertEqual(status, 0, output)  # said, never held
                warning = next(line for line in output.splitlines() if line.startswith("::warning"))
                for text in (warning, self.summary):
                    self.assertIn("seeded home: Home did not render", text)
                    self.assertIn(said, text)
                self.assertIn("soak-evidence", output)
        status, output, _ = self.run_gate(["cannot-run"])  # no shared mount: no soak was started beside the smoke
        self.assertEqual(status, 0, output)
        self.assertIn("acpmux soak: not run", self.summary)

    def test_a_soak_that_does_not_end_is_stopped_and_said(self) -> None:
        with mock.patch.dict(os.environ, {"LAUNCH_SMOKE_SOAK_WAIT": "1"}):
            status, output, _ = self.run_gate(
                ["seeded-no-home"], mounted=True, soak_code="import time; time.sleep(50)  # past the wait\n")
        self.assertEqual(status, 0, output)
        self.assertIn("acpmux soak: no result (still running 1s after the smoke, stopped)", self.summary)

    def test_a_seeded_launch_without_home_does_not_retry_or_report_stale_evidence(self) -> None:
        stale = {"verdict": "fail", "pid": 9, "exit": -11, "failures": ["stale crash"]}
        for second in ("pass", "seeded-crash"):
            with self.subTest(second=second):
                status, output, _ = self.run_gate(["seeded-no-home", second], stale=stale)
                self.assertEqual(status, 0, output)
                self.assertIn("launch smoke attempt 1: exit 1", output)
                self.assertNotIn("launch smoke attempt 2:", output)
                self.assertIn("### Launch smoke: cannot-run", self.summary)
                self.assertIn("seeded home: Home did not render", self.summary)
                self.assertNotIn("stale crash", self.summary)

    def test_a_hung_attempt_is_stopped_with_sigterm_so_the_harness_cleans_up(self) -> None:
        status, output, cleaned = self.run_gate(["hang"], attempt_seconds="1")
        self.assertEqual(status, 0, output)
        self.assertTrue(cleaned, "the harness got SIGTERM and ran its cleanup")
        self.assertIn("still running after 1s", output)
        self.assertIn("::warning", output)

    def test_a_crash_that_both_cut_attempts_saw_holds_the_build(self) -> None:
        # The hole: an attempt that is cut after the harness saw the app end was cannot-run, so the gate made no
        # second attempt and the build was published. Now it is a crash of that attempt, as its report says.
        status, output, _ = self.run_gate(["cut-crash", "cut-crash"], attempt_seconds="1")
        self.assertEqual(status, 1, output)
        self.assertIn("launch smoke attempt 1: still running after 1s, stopped", output)
        self.assertIn("launch smoke attempt 2: exit 124", output)
        self.assertIn("from a seeded home (imported-cookie sync on) on both attempts", output)
        self.assertIn("not published", output)
        self.assertIn("### Launch smoke: crash", self.summary)
        for plan in (["cut-crash", "seeded-crash"], ["crash", "cut-crash"]):
            status, output, _ = self.run_gate(plan, attempt_seconds="1")
            self.assertEqual(status, 1, (plan, output))

    def test_one_cut_crash_or_a_cut_with_no_crash_never_holds_the_build(self) -> None:
        for plan in (["cut-crash", "pass"], ["cut-crash", "cannot-run"], ["cut-crash", "hang"],
                     ["cut-crash", "cut-no-home"], ["seeded-crash", "hang"]):
            status, output, _ = self.run_gate(plan, attempt_seconds="1")
            self.assertEqual(status, 0, (plan, output))
            self.assertIn("launch smoke attempt 2: exit", output, plan)
        # A cut with no crash in its report ends the check, as before: no second attempt.
        for plan in (["cut-no-home", "crash"], ["hang", "crash"], ["stubborn", "crash"]):
            status, output, _ = self.run_gate(plan, attempt_seconds="1")
            self.assertEqual(status, 0, (plan, output))
            self.assertNotIn("launch smoke attempt 2", output, plan)
            self.assertIn("::warning", output, plan)

    def test_a_report_that_an_earlier_run_left_is_never_this_attempts_report(self) -> None:
        # A cut attempt is read by its report, so the report must be THIS attempt's. A harness that is killed
        # writes none: an old report in the attempt's folder (a crash of another run) must not hold this build.
        old = {"verdict": "fail", "pid": 9, "exit": -11, "failures": ["the app exited (signal 11) 2.6s after launch"]}
        for plan in (["stubborn", "stubborn"], ["stubborn"]):
            status, output, _ = self.run_gate(plan, attempt_seconds="1", stale=old)
            self.assertEqual(status, 0, (plan, output))
            self.assertIn("launch smoke attempt 1: exit 124", output)
            self.assertNotIn("launch smoke attempt 2", output)
            self.assertNotIn("not published", output)
            self.assertIn("### Launch smoke: cannot-run", self.summary)
        # An old report that cannot be removed (here: a folder with that name) ends the check with no launch.
        status, output, root = self.run_gate(["crash", "crash"], stale_folder=True)
        self.assertEqual(status, 0, output)
        self.assertIn("cannot be removed", output)
        self.assertNotIn("launch smoke attempt 1: exit", output)
        self.assertIn("### Launch smoke: cannot-run", self.summary)
        # A report that this attempt wrote is still read, in a folder that had an old one.
        status, output, _ = self.run_gate(["cut-crash", "cut-crash"], attempt_seconds="1", stale={"verdict": "pass", "pid": 9})
        self.assertEqual(status, 1, output)

    def test_a_harness_that_ignores_sigterm_is_killed_and_never_holds_the_build(self) -> None:
        status, output, _ = self.run_gate(["stubborn"], attempt_seconds="1")
        self.assertEqual(status, 0, output)
        self.assertIn("::warning", output)


class PostPublishSeededHomeTests(unittest.TestCase):
    """The post-publish smoke launches the build from a seeded home too. Nightly 4294166855401 crashed at launch
    only from a home with imported cookies; the smoke launched a build from an empty home only, so it could not
    see that crash."""

    @classmethod
    def setUpClass(cls) -> None:
        cls.text = WORKFLOW.read_text(encoding="utf-8")
        cls.steps = {step.get("name"): step for step in _load_yaml(WORKFLOW)["jobs"]["smoke"]["steps"]}

    def test_the_smoke_asks_the_harness_for_both_homes_in_its_one_call_and_never_for_the_daemon(self) -> None:
        launch = self.steps["Launch the app from a fresh home"]["run"]
        self.assertEqual(self.text.count("fresh_home_launch_smoke.py\" \\\n"), 1)  # one call: no second launch step
        self.assertIn('--dmg "$RUNNER_TEMP/smoke.dmg" --out "$out" --arms empty,seeded || status=$?\n', launch)
        self.assertNotIn("--daemon", self.text)

    def test_a_crash_from_the_seeded_home_on_both_attempts_is_a_crash(self) -> None:
        # The rule of the empty home: the app's own end in both attempts, with the launched pid. It is the crash
        # that reached a person, so the feed rolls back for it as for any launch crash.
        self.assertEqual(smoke.attempt_result(1, SEEDED_CRASH), smoke.CRASH)
        self.assertEqual(smoke.verdict([(1, SEEDED_CRASH), (1, SEEDED_CRASH)]), smoke.CRASH)
        self.assertEqual(smoke.verdict([(1, RAN), (1, SEEDED_CRASH)]), smoke.CRASH)
        self.assertEqual(smoke.decide(feed(3, 2), 3, smoke.verdict([(1, SEEDED_CRASH)] * 2))["action"], "rollback")
        # One crash holds nothing, and a live app with no Home in the seeded home is no crash.
        self.assertEqual(smoke.verdict([(1, SEEDED_CRASH), (0, BOTH_HOMES)]), smoke.PASS)
        self.assertEqual(smoke.verdict([(1, SEEDED_CRASH)]), smoke.CANNOT_RUN)
        self.assertEqual(smoke.verdict([(1, SEEDED_NO_HOME), (1, SEEDED_NO_HOME)]), smoke.CANNOT_RUN)
        self.assertEqual(smoke.verdict([(1, SEEDED_CRASH), (1, SEEDED_NO_HOME)]), smoke.CANNOT_RUN)

    def test_a_fault_of_the_seed_tool_is_never_a_crash(self) -> None:
        # The guard against a wrong rollback: a seed that cannot be made, a folder that is not writable or a launch
        # that cannot start leaves the arm cannot-run and the empty home's pass (the harness's own tests have the
        # faults). Whatever the 2 attempts were, the verdict is a pass, with the note.
        for attempts in ([(0, SEED_FAULT)], [(0, SEED_FAULT), (0, SEED_FAULT)], [(1, SEEDED_CRASH), (0, SEED_FAULT)],
                         [(1, RAN), (0, SEED_NOT_READ)]):
            self.assertEqual(smoke.verdict(attempts), smoke.PASS, attempts)
            self.assertEqual(smoke.decide(feed(3, 2), 3, smoke.verdict(attempts))["action"], "none", attempts)
            self.assertIn("the seeded home (imported-cookie sync on) was not checked (", smoke.seeded_note(attempts))
        # The harness never says it so, but a seed fault with a failed exit is still no crash: its verdict is not
        # a failure and it has no pid.
        fault = {"verdict": "cannot-run", "arm": "seeded", "exit": 1, "failures": ["PermissionError: the seed"]}
        self.assertEqual(smoke.verdict([(1, fault), (1, fault)]), smoke.CANNOT_RUN)
        self.assertEqual(smoke.verdict([(3, fault), (3, fault)]), smoke.CANNOT_RUN)

    def test_the_note_is_one_line_about_the_attempt_that_passed(self) -> None:
        self.assertEqual(
            smoke.seeded_note([(0, SEED_FAULT)]),
            "the seeded home (imported-cookie sync on) was not checked (cannot-run: PermissionError: [Errno 13] "
            "Permission denied: '/tmp/cmux-fresh-x/seeded/h'); the empty home passed and the build stays on the feed")
        self.assertEqual(
            smoke.seeded_note([(1, SEEDED_CRASH), (0, SEED_NOT_READ)]),
            "the seeded home (imported-cookie sync on) was not checked (not-run: its cookie sync did not read the "
            "seeded store); the empty home passed and the build stays on the feed")
        # A harness that was not asked for the second home, or wrote no `arms`, did not check it either.
        for report in (PASSED, {**PASSED, "arms": None}, {**PASSED, "arms": {"seeded": "pass"}}, {**PASSED, "arms": []}):
            self.assertIn("(not-run: the harness gave no reason)", smoke.seeded_note([(0, report)]), report)
        # A reason of many lines or of any length stays one bounded line: the workflow puts it in a `::warning`.
        long = smoke.seeded_note([(0, seeded_unchecked("cannot-run", "RuntimeError: a\r\n::error::b\n\x1b[31m\x00"
                                                       + "x" * 5000))])
        self.assertTrue(long.isprintable(), long)
        self.assertIn("(cannot-run: RuntimeError: a ::error::b [31m xxx", long)
        # A backslash too: a shell whose `echo` reads escapes (sh, bash with xpg_echo) would make `\n` a new line.
        escaped = smoke.seeded_note([(0, seeded_unchecked("cannot-run", "OSError: C:\\tmp\\n::error title=x::b"))])
        self.assertNotIn("\\", escaped)
        self.assertIn("(cannot-run: OSError: C: tmp n::error title=x::b)", escaped)
        self.assertLess(len(long), 500)
        self.assertTrue(long.endswith("; the empty home passed and the build stays on the feed"), long)
        # Nothing to say: both homes passed, or the verdict is no pass.
        for attempts in ([(0, BOTH_HOMES)], [(1, SEEDED_CRASH), (0, BOTH_HOMES)], [(1, SEEDED_CRASH)] * 2,
                         [(1, SEEDED_CRASH)], [(3, NO_LAUNCH)], [(1, SEEDED_NO_HOME)], []):
            self.assertEqual(smoke.seeded_note(attempts), "", attempts)


@unittest.skipUnless(shutil.which("bash"), "needs bash")
class RecordTheVerdictStepTests(unittest.TestCase):
    """The smoke job's step 'Record the verdict', run as the runner runs it, on attempts that a harness left."""

    @classmethod
    def setUpClass(cls) -> None:
        cls._step = next(s for s in _load_yaml(WORKFLOW)["jobs"]["smoke"]["steps"]
                         if s.get("name") == "Record the verdict")
        cls._judge_source = (ROOT / "scripts" / "ci" / "nightly_next_launch_smoke.py").read_text()
        old_judge = (
            "import sys\nif sys.argv[1] == 'verdict':\n    print('pass')\nelif sys.argv[1] == 'evidence':\n"
            "    open(sys.argv[sys.argv.index('--out') + 1], 'w').write('ok\n')\nelse:\n"
            "    sys.stderr.write('invalid choice\n')\n    sys.exit(2)\n"
        )
        prewarm = (
            ([(0, BOTH_HOMES)], None),
            ([(0, SEED_FAULT)], None),
            ([(1, SEEDED_CRASH), (0, SEED_NOT_READ)], None),
            ([(0, PASSED)], None),
            ([(0, seeded_unchecked("cannot-run", "RuntimeError: a\n::error title=x::b\n::set-output name=verdict::crash"))], None),
            ([(1, SEEDED_CRASH), (1, SEEDED_CRASH)], None),
            ([(1, SEEDED_CRASH)], None),
            ([(1, SEEDED_NO_HOME), (1, SEEDED_NO_HOME)], None),
            ([(0, SEED_FAULT)], old_judge),
            ([(0, SEED_FAULT)], old_judge.replace("sys.exit(2)", "sys.exit(1)")),
        )
        cls._step_cache: dict[str, tuple[int, str, str, str]] = {}
        if "${{" in cls._step["run"]:
            return
        with ThreadPoolExecutor(max_workers=min(len(prewarm), max(2, os.cpu_count() or 4), 8)) as pool:
            results = list(pool.map(lambda item: (cls._step_key(*item), cls._exec_step(*item)), prewarm))
        cls._step_cache = dict(results)

    @staticmethod
    def _step_key(attempts: list[tuple[int, dict]], judge: str | None) -> str:
        return json.dumps([attempts, judge], sort_keys=True)

    @classmethod
    def _exec_step(cls, attempts: list[tuple[int, dict]], judge: str | None = None) -> tuple[int, str, str, str]:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "scripts" / "ci").mkdir(parents=True)
            (root / "scripts" / "ci" / "nightly_next_launch_smoke.py").write_text(
                judge if judge is not None else cls._judge_source)
            for n, (status, report) in enumerate(attempts, 1):
                out = root / "temp" / "launch-smoke" / f"attempt-{n}"
                out.mkdir(parents=True)
                (out / "report.json").write_text(json.dumps(report))
                (root / "temp" / "launch-smoke" / f"status-{n}").write_text(f"{status}\n")
            (root / "temp").mkdir(exist_ok=True)
            env = {"PATH": os.environ["PATH"], "RUNNER_TEMP": str(root / "temp"), "BUILD": "77",
                   "TOOLING_REF": "feat-cmux-next", "GITHUB_OUTPUT": str(root / "output"),
                   "GITHUB_STEP_SUMMARY": str(root / "summary")}
            for name in ("output", "summary"):
                (root / name).write_text("")
            result = subprocess.run(["bash", "--noprofile", "--norc", "-e", "-o", "pipefail", "-c", cls._step["run"]],
                                    cwd=root, env=env, capture_output=True, text=True, timeout=60)
            return (result.returncode, result.stdout + result.stderr, (root / "output").read_text(),
                    (root / "summary").read_text())

    def run_step(self, attempts: list[tuple[int, dict]], judge: str | None = None) -> tuple[int, str, str, str]:
        """(exit, output, GITHUB_OUTPUT, summary). JUDGE: the text of another nightly_next_launch_smoke.py."""
        self.assertNotIn("${{", self._step["run"])  # nothing for the runner to expand: the text below is what runs
        key = self._step_key(attempts, judge)
        cached = self._step_cache.get(key)
        if cached is not None:
            return cached
        return self._exec_step(attempts, judge)
    def test_a_pass_of_both_homes_says_nothing_more(self) -> None:
        status, output, outputs, summary = self.run_step([(0, BOTH_HOMES)])
        self.assertEqual((status, outputs), (0, "verdict=pass\n"), output)
        self.assertNotIn("::", output)
        self.assertIn("### cmux NEXT build 77: launch smoke pass", summary)

    def test_a_pass_with_a_seeded_home_that_was_not_checked_warns_and_stays_a_pass(self) -> None:
        said = "::warning title=nightly-next launch smoke::build 77: the seeded home (imported-cookie sync on) was not checked"
        for attempts, why in (([(0, SEED_FAULT)], "(cannot-run: PermissionError: [Errno 13] Permission denied: "
                                                   "'/tmp/cmux-fresh-x/seeded/h')"),
                              ([(1, SEEDED_CRASH), (0, SEED_NOT_READ)],
                               "(not-run: its cookie sync did not read the seeded store)"),
                              ([(0, PASSED)], "(not-run: the harness gave no reason)")):
            status, output, outputs, _ = self.run_step(attempts)
            self.assertEqual((status, outputs), (0, "verdict=pass\n"), output)
            self.assertEqual([line for line in output.splitlines() if "::" in line],
                             [f"{said} {why}; the empty home passed and the build stays on the feed"], attempts)

    def test_a_reason_of_many_lines_is_one_warning_and_no_other_command(self) -> None:
        report = seeded_unchecked("cannot-run", "RuntimeError: a\n::error title=x::b\n::set-output name=verdict::crash")
        status, output, outputs, _ = self.run_step([(0, report)])
        self.assertEqual((status, outputs), (0, "verdict=pass\n"), output)
        commands = [line for line in output.splitlines() if line.startswith("::")]
        self.assertEqual(len(commands), 1, output)
        self.assertTrue(commands[0].startswith("::warning title=nightly-next launch smoke::build 77: the seeded home"))

    def test_a_crash_from_the_seeded_home_on_both_attempts_is_the_crash_verdict(self) -> None:
        status, output, outputs, summary = self.run_step([(1, SEEDED_CRASH), (1, SEEDED_CRASH)])
        self.assertEqual((status, outputs), (0, "verdict=crash\n"), output)
        self.assertIn("::error title=nightly-next launch smoke::build 77 crashed at launch on every attempt", output)
        self.assertNotIn("::warning", output)
        # The issue's evidence names the home: the harness's own failure line.
        self.assertIn("- seeded home: the app exited (signal 11) 2.6s after launch", summary)
        # One seeded crash, or a live app with no Home there, rolls nothing back.
        for attempts in ([(1, SEEDED_CRASH)], [(1, SEEDED_NO_HOME), (1, SEEDED_NO_HOME)]):
            status, output, outputs, _ = self.run_step(attempts)
            self.assertEqual((status, outputs), (0, "verdict=cannot-run\n"), output)
            self.assertNotIn("::warning", output)

    def test_a_judge_from_before_the_note_still_records_the_pass(self) -> None:
        # The workflow file and its tooling come from 2 refs (the schedule runs the default branch's copy of the
        # workflow with feat-cmux-next's tooling), so this step can meet a judge from before `seeded-note`: the
        # pass and its marker must not depend on the note.
        old = ("import sys\nif sys.argv[1] == 'verdict':\n    print('pass')\nelif sys.argv[1] == 'evidence':\n"
               "    open(sys.argv[sys.argv.index('--out') + 1], 'w').write('ok\\n')\nelse:\n"
               "    sys.stderr.write('invalid choice\\n')\n    sys.exit(2)\n")
        status, output, outputs, _ = self.run_step([(0, SEED_FAULT)], judge=old)
        self.assertEqual((status, outputs), (0, "verdict=pass\n"), output)
        self.assertNotIn("::warning", output)
        # Only that case is silent (exit 2, argparse's word for a subcommand it does not know). A judge that has
        # the subcommand and fails says so; the pass stays.
        status, output, outputs, _ = self.run_step([(0, SEED_FAULT)], judge=old.replace("sys.exit(2)", "sys.exit(1)"))
        self.assertEqual((status, outputs), (0, "verdict=pass\n"), output)
        self.assertIn("::warning title=nightly-next launch smoke::build 77: the note on the seeded home could not "
                      "be read\n", output)


if __name__ == "__main__":
    unittest.main()
