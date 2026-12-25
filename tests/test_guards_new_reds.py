#!/usr/bin/env python3
"""scripts/ci/guards_new_reds.py fails only on guard steps a change turns red; the base's reds are warnings.

The ci guard group never ran for feat-cmux-next before cmux-next-guards.yml's job, and 24 of its 134 steps were
already red there (2026-10-21). A job red on every pull request would hide the red a change adds, so the job
compares each step's result on the head with the same runner's result on the base.
"""
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import concurrent.futures
import math
import multiprocessing
import threading
import time
import unittest

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/ci/guards_new_reds.py"
RUNNER_GUARD = ROOT / "tests/test_ci_self_hosted_guard.sh"
sys.path.insert(0, str(ROOT / "scripts/ci"))
import run_ci_guards  # noqa: E402


class NewReds(unittest.TestCase):
    def run_it(self, head, base, *, base_complete=True):
        with tempfile.TemporaryDirectory() as tmp:
            paths = []
            for name, results in (("head", head), ("base", base)):
                path = Path(tmp) / f"{name}.json"
                if results is not None:
                    if name == "base" and not base_complete:
                        results = {"_cmux_complete": False, **results}
                    path.write_text(json.dumps(results))
                paths.append(str(path))
            return subprocess.run([sys.executable, str(SCRIPT), *paths], capture_output=True, text=True, stdin=subprocess.DEVNULL)

    def run_flaky(self, head, base, flaky):
        with tempfile.TemporaryDirectory() as tmp:
            paths = []
            for name, results in (("head", head), ("base", base)):
                path = Path(tmp) / f"{name}.json"
                path.write_text(json.dumps(results))
                paths.append(str(path))
            listed = Path(tmp) / "flaky"
            if flaky is not None:
                listed.write_text("".join(f"{name}\n" for name in flaky))
            return subprocess.run([sys.executable, str(SCRIPT), "--label", "Webview test", "--flaky", str(listed), *paths],
                                  capture_output=True, text=True, stdin=subprocess.DEVNULL)

    def test_a_new_red_that_flips_on_the_base_is_a_warning(self):
        # agent-pane-suggested-tasks' sent image failed now and then on the base and passed its one
        # replay there by chance: 9 of 40 sampled red pull request runs were charged with it (2026-10-30).
        flake = "test/agent-pane-suggested-tasks.test.ts > sends the image"
        done = self.run_flaky({flake: False}, {flake: True}, [flake])
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        self.assertIn(f"::warning title=Webview test flaky on the base::{flake}", done.stdout)
        self.assertNotIn("::error", done.stdout)
        self.assertIn("0 webview test steps red on this change, 0 red on the base too, 1 flaky on the base", done.stdout)

    def test_a_file_timeout_its_base_red_tests_explain_is_red_on_the_base(self):
        # transcript-block-sideways-scrollbar.test.ts hit its hard limit on base and head alike: four 60 s gallery
        # waits, every one red on the base. The base side held those tests' verdicts and no file-level line, so the
        # file's own red was charged to #41217, #41246 and #41204.
        file = "test/transcript-block-sideways-scrollbar.test.ts"
        slow = [f"{file} > chromium > shell-live-unwrapped-long-line", f"{file} > webkit > shell-live-unwrapped-long-cut"]
        head = {file: False, **{name: False for name in slow}}
        done = self.run_flaky(head, {name: False for name in slow}, [])
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        self.assertIn(f"webview test red step (base): {file}", done.stdout)
        self.assertNotIn("::error", done.stdout)
        self.assertIn("0 webview test steps red on this change, 3 red on the base too", done.stdout)

    def test_a_file_timeout_stays_the_changes_when_the_base_does_not_explain_it(self):
        file = "test/slow.test.ts"
        base_red, new_red = f"{file} > base red", f"{file} > new red"
        cases = {
            # A test the head names red that the base passed: the change's, and so is the file.
            "a new named red": ({file: False, base_red: False, new_red: False}, {base_red: False, new_red: True}),
            # No test named: nothing on the base explains it.
            "no named red": ({file: False}, {base_red: False}),
            # The base ran the whole file and it passed.
            "a base file pass": ({file: False, base_red: False}, {file: True, base_red: False}),
        }
        for why, (head, base) in cases.items():
            with self.subTest(why):
                done = self.run_flaky(head, base, [])
                self.assertEqual(done.returncode, 1, done.stdout + done.stderr)
                self.assertIn(f"webview test red step (new): {file}", done.stdout)

    def test_a_flaky_list_excuses_only_the_names_it_lists(self):
        done = self.run_flaky({"test/a.test.ts > flake": False, "test/a.test.ts > broken": False, "test/b.test.ts": False},
                              {}, ["test/a.test.ts > flake", "test/a.test.ts"])
        self.assertEqual(done.returncode, 1, done.stdout + done.stderr)
        self.assertIn("::warning title=Webview test flaky on the base::test/a.test.ts > flake", done.stdout)
        self.assertIn("::error title=Webview test red on this change::test/a.test.ts > broken", done.stdout)
        self.assertIn("::error title=Webview test red on this change::test/b.test.ts", done.stdout)

    def test_a_missing_flaky_list_lists_nothing(self):
        done = self.run_flaky({"lint": False}, {"lint": True}, None)
        self.assertEqual(done.returncode, 1, done.stdout + done.stderr)
        self.assertIn("::error title=Webview test red on this change::lint", done.stdout)

    def run_rerun(self, head, base, rerun, *extra):
        with tempfile.TemporaryDirectory() as tmp:
            paths = []
            for name, results in (("head", head), ("base", base), ("rerun", rerun)):
                path = Path(tmp) / f"{name}.json"
                if results is not None:
                    path.write_text(json.dumps(results))
                paths.append(str(path))
            return subprocess.run([sys.executable, str(SCRIPT), "--label", "Webview test", *extra,
                                   "--head-rerun", paths[2], paths[0], paths[1]], capture_output=True, text=True, stdin=subprocess.DEVNULL)

    def test_a_head_red_that_passes_alone_on_the_head_is_a_warning(self):
        # #27710 (run 41525196343): three gallery-frame timeouts on long head shards with no retry budget left,
        # each passing on the base replay; the base push after the merge passed all three.
        red = "test/reasoning-own-control.test.ts"
        named = "test/session-info-per-pane.test.ts > chromium: closing Session Info in one pane leaves the other pane's open"
        done = self.run_rerun({red: False, named: False, "test/ok.test.ts": True}, {red: True, named: True},
                              {red: True, "test/session-info-per-pane.test.ts": True})
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        self.assertNotIn("::error", done.stdout)
        self.assertIn(f"::warning title=Webview test passed again alone on the head::{red}", done.stdout)
        self.assertIn(f"webview test red step (flaky): {named}", done.stdout)
        self.assertIn("0 webview test steps red on this change, 0 red on the base too, 2 flaky on the base", done.stdout)
        self.assertIn("2 of the flaky passed again when re-run alone on the head", done.stdout)

    def test_a_head_red_not_on_the_base_that_fails_again_on_the_head_is_the_changes(self):
        red = "test/composer-history.test.ts > older page"
        for rerun in ({"test/composer-history.test.ts > older page": False}, {}, None):
            done = self.run_rerun({red: False}, {"test/composer-history.test.ts": True}, rerun)
            self.assertEqual(done.returncode, 1, done.stdout + done.stderr)
            self.assertIn(f"::error title=Webview test red on this change::{red}", done.stdout)
            self.assertNotIn("passed again", done.stdout)

    def test_a_head_rerun_never_clears_a_base_red_or_another_files_red(self):
        done = self.run_rerun({"test/a.test.ts > x": False, "test/b.test.ts > y": False},
                              {"test/a.test.ts > x": False, "test/b.test.ts > y": True}, {"test/a.test.ts": True})
        self.assertEqual(done.returncode, 1, done.stdout + done.stderr)
        self.assertIn("webview test red step (base): test/a.test.ts > x", done.stdout)
        self.assertIn("::error title=Webview test red on this change::test/b.test.ts > y", done.stdout)

    def test_a_named_pass_in_a_failed_rerun_clears_only_that_test(self):
        done = self.run_rerun(
            {"test/a.test.ts > passed": False, "test/a.test.ts > remains": False},
            {"test/a.test.ts": True},
            {"test/a.test.ts > passed": True, "test/a.test.ts > remains": False},
        )
        self.assertEqual(done.returncode, 1, done.stdout + done.stderr)
        self.assertIn("::warning title=Webview test passed again alone on the head::test/a.test.ts > passed", done.stdout)
        self.assertIn("::error title=Webview test red on this change::test/a.test.ts > remains", done.stdout)

    def run_again(self, head, base, *again, new_files=False):
        with tempfile.TemporaryDirectory() as tmp:
            paths = []
            for name, results in (("head", head), ("base", base)):
                path = Path(tmp) / f"{name}.json"
                path.write_text(json.dumps(results))
                paths.append(str(path))
            extra = []
            for i, results in enumerate(again):
                path = Path(tmp) / f"again-{i}.json"
                if results is not None:
                    path.write_text(json.dumps(results))
                extra += ["--base-again", str(path)]
            mode = ["--new-files"] if new_files else ["--label", "Webview test"]
            return subprocess.run([sys.executable, str(SCRIPT), *mode, *extra, *paths], capture_output=True, text=True, stdin=subprocess.DEVNULL)

    def test_a_red_that_fails_on_another_base_replay_is_flaky_not_the_changes(self):
        # cmux#41254 (run 43006460063): the head failed the webkit stream-row overlap test twice (overlapFrames 2), the
        # one base replay of attempt 2 passed it (overlapFrames 0), and the verdict called it the change's. Attempt 3's
        # base replay failed it (overlapFrames 1). A test the base both passed and failed is flaky there.
        red = "test/agent-pane-stream-row-overlap.test.ts > webkit: followed, no lag"
        done = self.run_again({red: False}, {red: True}, {red: True}, {red: False})
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        self.assertNotIn("::error", done.stdout)
        self.assertIn(f"::warning title=Webview test passed and failed on the base's replays::{red}", done.stdout)
        self.assertIn(f"webview test red step (flaky): {red}", done.stdout)
        self.assertIn("0 webview test steps red on this change, 0 red on the base too, 1 flaky on the base", done.stdout)
        listed = self.run_again({red: False}, {red: True}, {red: False}, new_files=True)
        self.assertEqual((listed.returncode, listed.stdout), (0, ""))

    def test_a_red_every_base_replay_passes_stays_the_changes(self):
        red = "test/composer-history.test.ts > older page"
        file = "test/composer-history.test.ts"
        # Passing again, unreadable, or failing only as a whole file (a timeout names no test): still the change's.
        for again in ({red: True}, None, {file: False}, {"test/other.test.ts > x": False}):
            done = self.run_again({red: False}, {red: True}, again)
            self.assertEqual(done.returncode, 1, done.stdout + done.stderr)
            self.assertIn(f"::error title=Webview test red on this change::{red}", done.stdout)
            listed = self.run_again({red: False}, {red: True}, again, new_files=True)
            self.assertEqual(listed.stdout.splitlines(), [file])

    def test_no_first_base_pass_means_no_flake_verdict_from_a_later_replay(self):
        # #41414 review F2: a later base replay that fails a test proves the base flaps on it only when the first
        # replay passed it. A missing or unreadable first result stays unknown, never a flake. A first replay whose
        # file timed out (it names no test) followed by replays that name the test red is no flake either: the base
        # failed it by name, so it is red on the base too (cmux#50088), never excused as flaky.
        red = "test/agent-pane-stream-row-overlap.test.ts > webkit: followed, no lag"
        file = red.split(" > ")[0]
        for first in ("unreadable", {file: False}, {f"{file} > other": False, file: False}):
            done = self.run_again({red: False}, first, {red: False})
            self.assertNotIn(f"webview test red step (flaky): {red}", done.stdout)
            if first == "unreadable":
                self.assertEqual(done.returncode, 1, f"{first}: {done.stdout}{done.stderr}")
                self.assertIn(f"webview test red step (unknown): {red}", done.stdout)
            else:
                self.assertEqual(done.returncode, 0, f"{first}: {done.stdout}{done.stderr}")
                self.assertIn(f"webview test red step (base): {red}", done.stdout)
            listed = self.run_again({red: False}, first, {red: False}, new_files=True)
            self.assertEqual(listed.stdout.splitlines(), [], first)

    def test_a_red_the_first_replay_timed_out_on_is_the_bases_when_every_later_replay_fails_it(self):
        # cmux#50088 (job 137410904472): feel-plan-tray.test.ts timed out on the first base replay, naming the tests
        # it finished; both later base replays failed "five drags in a row" by name with the head's own numbers, and
        # the compare called it the change's.
        file = "test/feel-plan-tray.test.ts"
        red = f"{file} > feel: plan tray rim drag > five drags in a row, up and down: each follows the hand, none jumps"
        other = f"{file} > feel: plan tray rim drag > a click on the rim (no drag) moves and changes nothing"
        head = {red: False, other: False, file: False}
        first = {other: False, file: False}
        done = self.run_again(head, first, {red: False, other: False, file: False}, {red: False, file: False})
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        self.assertNotIn("::error", done.stdout)
        self.assertIn(f"::warning title=Webview test red on the base too::{red}", done.stdout)
        self.assertIn(f"webview test red step (base): {red}", done.stdout)
        # One later replay that passes it, or none that names it: still the change's.
        for again in (({red: False}, {red: True}), ({file: False},), ({file: False}, {file: False})):
            done = self.run_again(head, first, *again)
            self.assertEqual(done.returncode, 1, f"{again}: {done.stdout}{done.stderr}")
            self.assertIn(f"webview test red step (new): {red}", done.stdout)
        # A first replay whose file passed whole (it names no passing test) did pass it.
        done = self.run_again({red: False}, {file: True}, {red: False})
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        self.assertIn(f"webview test red step (flaky): {red}", done.stdout)

    def test_a_whole_file_red_that_fails_on_another_base_replay_is_flaky(self):
        file = "test/reasoning-own-control.test.ts"
        done = self.run_again({file: False}, {file: True}, {file: False})
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        self.assertIn(f"webview test red step (flaky): {file}", done.stdout)

    def test_a_head_red_in_a_file_the_base_ran_no_test_of_is_unknown_not_the_changes(self):
        # cmux#81642 (job 150992721590): the base replay's gallery frame never mounted (beforeAll threw, bun printed
        # `(fail) (unnamed)`), so the base ran none of composer-codex-row's tests, and its five named head reds, from
        # an overloaded head shard, were called the change's. A base file that ran no test is no verdict on its tests.
        file = "test/composer-codex-row.test.ts"
        reds = [f"{file} > New Tab 280: the quiet row", f"{file} > New Tab 420: the quiet row"]
        head = {name: False for name in reds}
        for first in ({file: False}, {file: False, "test/other.test.ts > x": True}):
            with self.subTest(first=first):
                done = self.run_again(head, first, {file: False})
                self.assertEqual(done.returncode, 1, done.stdout + done.stderr)
                for name in reds:
                    self.assertIn(f"webview test red step (unknown): {name}", done.stdout)
                self.assertNotIn("(new)", done.stdout)
                self.assertNotIn("::error", done.stdout)
        # A later replay that names the test decides it as before: red there is the base's, a pass leaves it the change's.
        done = self.run_again(head, {file: False}, {name: False for name in reds})
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        self.assertIn(f"webview test red step (base): {reds[0]}", done.stdout)
        done = self.run_again(head, {file: False}, {name: True for name in reds})
        self.assertEqual(done.returncode, 1, done.stdout + done.stderr)
        self.assertIn(f"webview test red step (new): {reds[0]}", done.stdout)

    def test_a_hook_failure_is_a_file_red_not_a_test_named_unnamed(self):
        # bun prints a beforeAll that throws as `(fail) (unnamed)`: no test ran, so the file is red, not a test.
        with tempfile.TemporaryDirectory() as tmp:
            log, named_log = Path(tmp) / "a.log", Path(tmp) / "b.log"
            log.write_text("(fail) (unnamed) [15518.40ms]\n")
            named_log.write_text("(fail) (unnamed) [9.00ms]\n(fail) chromium > rows hold [3.00ms]\n")
            summary, out = Path(tmp) / "summary", Path(tmp) / "out.json"
            summary.write_text(f"FAIL test/a.test.ts {log}\nFAIL test/b.test.ts {named_log}\n")
            done = subprocess.run([sys.executable, str(ROOT / "scripts/ci/webviews_test_results.py"), str(summary), str(out)],
                                  capture_output=True, text=True, stdin=subprocess.DEVNULL)
            self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
            self.assertEqual(json.loads(out.read_text()), {
                "test/a.test.ts": False, "test/b.test.ts": False, "test/b.test.ts > chromium > rows hold": False})

    def test_a_green_head_with_reds_only_on_the_base_is_green(self):
        done = self.run_it({"test/a.test.ts": True, "test/b.test.ts": True}, {"test/a.test.ts": False})
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        self.assertNotIn("::error", done.stdout)

    def test_new_files_lists_the_files_of_the_changes_reds_only(self):
        with tempfile.TemporaryDirectory() as tmp:
            head, base, flaky = (Path(tmp) / name for name in ("head.json", "base.json", "flaky"))
            head.write_text(json.dumps({"test/a.test.ts > x": False, "test/a.test.ts > y": False, "test/b.test.ts": False,
                                        "test/c.test.ts > z": False, "test/d.test.ts > w": False, "test/e.test.ts": True}))
            base.write_text(json.dumps({"test/b.test.ts": False}))
            flaky.write_text("test/c.test.ts > z\n")
            done = subprocess.run([sys.executable, str(SCRIPT), "--new-files", "--flaky", str(flaky), str(head), str(base)],
                                  capture_output=True, text=True, stdin=subprocess.DEVNULL)
            self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
            self.assertEqual(done.stdout.splitlines(), ["test/a.test.ts", "test/d.test.ts"])
            done = subprocess.run([sys.executable, str(SCRIPT), "--new-files", str(Path(tmp) / "none.json"), str(base)],
                                  capture_output=True, text=True, stdin=subprocess.DEVNULL)
            self.assertEqual((done.returncode, done.stdout), (0, ""))

    def test_a_step_red_only_on_the_head_fails(self):
        done = self.run_it({"lint": False, "wired": True}, {"lint": True, "wired": True})
        self.assertEqual(done.returncode, 1, done.stdout + done.stderr)
        self.assertIn("::error title=Guard red on this change::lint", done.stdout)

    def test_a_step_red_on_the_base_too_is_a_warning(self):
        done = self.run_it({"lint": False, "wired": True}, {"lint": False, "wired": True})
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        self.assertIn("::warning title=Guard red on the base too::lint", done.stdout)

    def test_a_step_that_fails_on_a_completed_base_is_the_changes(self):
        done = self.run_it({"new step": False}, {})
        self.assertEqual(done.returncode, 1)

    def test_a_step_with_no_base_result_is_unknown_not_new(self):
        # Detector for the cut-pass class: an absent base entry must never become a `new` line.
        done = self.run_it({"cut step": False}, None)
        self.assertEqual(done.returncode, 1, done.stdout + done.stderr)
        self.assertIn("guard red step (unknown): cut step", done.stdout)
        self.assertNotIn("guard red step (new): cut step", done.stdout)
        self.assertIn("0 guard steps red on this change", done.stdout)

    def test_a_partial_base_keeps_finished_green_new_and_missing_unknown(self):
        done = self.run_it({"cut step": False, "finished green": False}, {"finished green": True}, base_complete=False)
        self.assertEqual(done.returncode, 1, done.stdout + done.stderr)
        self.assertIn("guard red step (new): finished green", done.stdout)
        self.assertIn("guard red step (unknown): cut step", done.stdout)
        self.assertNotIn("guard red step (new): cut step", done.stdout)

    def test_a_file_the_cut_base_replay_never_reached_is_unknown_not_the_changes(self):
        # react-apps-base-check's first base replay stops at the job's budget (CMUX_WEB_TEST_STOP_AT). Job
        # 137225088381 replayed 152 files one at a time and was cancelled at the 55 minutes with no verdict; cut
        # instead, the files it never reached have no base result, and their reds must not read as the change's.
        reached, cut = "test/reached.test.ts", "test/cut.test.ts"
        head = {f"{reached} > a": False, f"{cut} > b": False, cut: False}
        with tempfile.TemporaryDirectory() as tmp:
            files, base, head_path = Path(tmp) / "files", Path(tmp) / "base.json", Path(tmp) / "head.json"
            files.write_text(f"{reached}\n{cut}\n")
            base.write_text(json.dumps({f"{reached} > a": True}))
            head_path.write_text(json.dumps(head))
            marked = subprocess.run([sys.executable, str(ROOT / "scripts/ci/webviews_test_results.py"), "--mark-unreached",
                                     str(files), str(base)], capture_output=True, text=True, stdin=subprocess.DEVNULL)
            self.assertEqual(marked.returncode, 0, marked.stdout + marked.stderr)
            self.assertIn(f"  {cut}", marked.stdout)
            self.assertEqual(json.loads(base.read_text())["_cmux_unreached"], [cut])
            done = subprocess.run([sys.executable, str(SCRIPT), "--label", "Webview test", str(head_path), str(base)],
                                  capture_output=True, text=True, stdin=subprocess.DEVNULL)
            self.assertEqual(done.returncode, 1, done.stdout + done.stderr)
            self.assertIn(f"webview test red step (new): {reached} > a", done.stdout)
            self.assertIn(f"webview test red step (unknown): {cut} > b", done.stdout)
            self.assertIn(f"webview test red step (unknown): {cut}", done.stdout)
            self.assertNotIn(f"(new): {cut}", done.stdout)
            listed = subprocess.run([sys.executable, str(SCRIPT), "--new-files", str(head_path), str(base)],
                                    capture_output=True, text=True, stdin=subprocess.DEVNULL)
            self.assertEqual(listed.stdout.splitlines(), [reached])
            # A replay that reached every file is left as it was.
            base.write_text(json.dumps({f"{reached} > a": True, cut: True}))
            subprocess.run([sys.executable, str(ROOT / "scripts/ci/webviews_test_results.py"), "--mark-unreached",
                            str(files), str(base)], check=True, capture_output=True, stdin=subprocess.DEVNULL)
            self.assertNotIn("_cmux_unreached", json.loads(base.read_text()))

    def test_the_first_base_replay_never_stops_before_the_head_reds(self):
        # cmux#53976, run 45519691376 job 138896898305: the job started 00:59:13, the replay's setup (bundles,
        # browsers) took it to 01:24:09, and the fixed REPLAY_RESERVE put CMUX_WEB_TEST_STOP_AT at 01:25:53. Its one
        # head-red file was "NOT RUN ... past CMUX_WEB_TEST_STOP_AT", so a red from the base had no base verdict
        # and failed the job. The first replay holds only head reds: it gets a whole file's time from when it starts.
        started, now = 1_700_000_000, 1_700_000_000 + 1496

        def stop_at(*args):
            done = subprocess.run([sys.executable, str(ROOT / "scripts/ci/webviews_test_results.py"),
                                   "--first-replay-stop-at", *map(str, args)], capture_output=True, text=True, stdin=subprocess.DEVNULL)
            self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
            return done.stdout.strip()

        at = int(stop_at(started, 55, 1700, now))
        self.assertGreaterEqual(at, now + 900)  # the runner's per-file ceiling
        self.assertLessEqual(at, started + 55 * 60 - 120)  # never past the verdict's margin
        # With time to spare the reserve for the head re-run still holds.
        self.assertEqual(int(stop_at(started, 55, 1700, started + 60)), started + 55 * 60 - 1700)
        # Late in the job it ends at the verdict's margin, not past the job's timeout.
        self.assertEqual(int(stop_at(started, 55, 1700, started + 50 * 60)), started + 55 * 60 - 120)
        # No job clock: no stop.
        self.assertEqual(stop_at(0, 55, 1700, now), "")

    def test_a_step_the_change_fixes_is_said(self):
        done = self.run_it({"lint": True}, {"lint": False})
        self.assertEqual(done.returncode, 0)
        self.assertIn("fixed by this change: lint", done.stdout)

    def test_no_base_results_are_deferred_to_the_merge_gate(self):
        done = self.run_it({"lint": False}, None)
        self.assertEqual(done.returncode, 1)
        self.assertIn("no base results", done.stdout)
        self.assertIn("guard red step (unknown): lint", done.stdout)

    def test_no_head_results_fails(self):
        done = self.run_it(None, {"lint": True})
        self.assertEqual(done.returncode, 1)


class IncrementalGuardResults(unittest.TestCase):
    def test_a_completed_step_is_written_before_the_run_finishes(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            path = root / "guards-base.json"
            unit = run_ci_guards.Unit("workflow-guard-tests", "ci", [])
            step = run_ci_guards.Step("finished", "", {}, None)
            writer = run_ci_guards.IncrementalResults(path, root)
            writer.add(run_ci_guards.StepResult(unit, step, True, 0.1, ""))
            self.assertEqual(json.loads(path.read_text()), {"_cmux_complete": False, "finished": True})
            writer.complete()
            self.assertEqual(json.loads(path.read_text()), {"_cmux_complete": True, "finished": True})


class RedStepsForTheBaseRerun(unittest.TestCase):
    """cmux-next-guards.yml re-runs on the base only the steps red on the head (--red-steps, then
    run_ci_guards.py --step): a step green on the head is never the change's, whatever the base says."""

    def red(self, head):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "head.json"
            if head is not None:
                path.write_text(json.dumps(head))
            return subprocess.run([sys.executable, str(SCRIPT), "--red-steps", str(path)], capture_output=True, text=True, stdin=subprocess.DEVNULL)

    def test_each_red_step_once_with_its_checks_folded_in(self):
        done = self.red({"lint": False, "ok": True, "wired :: a": False, "wired :: b": False, "wired": False,
                         "fleet :: x": True})
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual(done.stdout.splitlines(), ["lint", "wired"])
        self.assertEqual(run_ci_guards.CHECK_SEPARATOR, " :: ")

    def test_a_green_or_missing_head_names_nothing(self):
        self.assertEqual((self.red({"lint": True}).stdout, self.red(None).stdout), ("", ""))

    def test_steps_the_base_did_not_rerun_are_not_charged_to_the_change(self):
        # Base results hold only the re-run steps; a head step missing from them passed on the head.
        done = NewReds.run_it(self, {"lint": False, "ok": True}, {"lint": False})
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        self.assertIn("0 guard steps red on this change, 1 red on the base too", done.stdout)


class TipAndRedStepLines(unittest.TestCase):
    """A feat-cmux-next push that touches what the guards read is judged at its tip (--tip): every red step fails.
    Judged against the previous tip, a red that persists stayed green, and 18 guard steps sat red on the branch
    unseen until #31366. Each red step is also printed as a plain `guard red step (KIND): STEP` line, the one
    scripts/ci/base_red_excuse.py compares a pull request's red steps with (GitHub drops annotation titles)."""

    def run_tip(self, head):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "head.json"
            path.write_text(json.dumps(head))
            return subprocess.run([sys.executable, str(SCRIPT), "--tip", str(path)], capture_output=True, text=True, stdin=subprocess.DEVNULL)

    def test_every_red_step_at_the_tip_fails(self):
        done = self.run_tip({"lint": False, "wired": True, "fleet": False})
        self.assertEqual(done.returncode, 1, done.stdout + done.stderr)
        self.assertIn("::error title=Guard red at the tip::lint", done.stdout)
        self.assertIn("guard red step (tip): fleet", done.stdout)
        self.assertNotIn("wired", done.stdout)
        self.assertIn("2 guard steps red at the tip", done.stdout)

    def test_a_green_tip_passes(self):
        done = self.run_tip({"lint": True})
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        self.assertIn("0 guard steps red at the tip", done.stdout)

    def test_a_comparison_names_each_red_step_with_its_kind(self):
        done = NewReds.run_it(self, {"new": False, "old": False, "ok": True}, {"new": True, "old": False, "ok": True})
        self.assertEqual(done.returncode, 1, done.stdout + done.stderr)
        self.assertIn("guard red step (new): new", done.stdout)
        self.assertIn("guard red step (base): old", done.stdout)
        self.assertNotIn("step (new): old", done.stdout)


class OneCheckCannotMaskAnother(unittest.TestCase):
    """tests/test_ci_self_hosted_guard.sh runs ~30 runner checks as one CI step. When one check went red on
    the base (chief-evals.yml's hosted ubuntu-24.04, 2026-10-26) the whole step was a base warning, and under
    `set -e` the checks after it never ran, so a new hosted or self-hosted runner line in the same step landed
    as a warning. Each check now runs on its own and is compared on its own."""

    STEP = "Validate macOS runner guards"

    def guard_step(self, tmp: Path, failing: list[str]) -> str:
        """A guard script built from the real run_check, with two checks that fail when named in `failing`."""
        source = RUNNER_GUARD.read_text(encoding="utf-8")
        helper = re.search(r"^FAILED_CHECKS=\(\)\nrun_check\(\) \{\n.*?^\}\n", source, re.M | re.S)
        self.assertIsNotNone(helper, "run_check is gone from test_ci_self_hosted_guard.sh")
        tail = re.search(r'^if \[ "\$\{#FAILED_CHECKS\[@\]\}" -ne 0 \]; then\n.*?^fi\n', source, re.M | re.S)
        self.assertIsNotNone(tail, "test_ci_self_hosted_guard.sh no longer fails once after every check ran")
        script = tmp / "guard.sh"
        script.write_text(
            "set -euo pipefail\nROOT_DIR=/nonexistent\n" + helper.group()
            + "check_hosted() { [ %d -eq 0 ] || { echo 'FAIL: hosted'; false; }; echo PASS; }\n" % ("hosted" in failing)
            + "check_fleet() { [ %d -eq 0 ] || { echo 'FAIL: fleet'; exit 1; }; echo PASS; }\n" % ("fleet" in failing)
            + "run_check check_hosted\nrun_check check_fleet\n" + tail.group(),
            encoding="utf-8",
        )
        return f"bash {script}"

    def results(self, failing: list[str]) -> dict[str, bool]:
        with tempfile.TemporaryDirectory() as tmp:
            step = run_ci_guards.Step(self.STEP, self.guard_step(Path(tmp), failing), {}, None)
            unit = run_ci_guards.Unit("workflow-guard-tests", "preflight", [step])
            env = {"PATH": os.environ["PATH"], "HOME": tmp}
            [result] = run_ci_guards.run_steps(unit, [step], env, "0" * 40, keep_going=True)
        outcome = {result.step.name: bool(result.ok)}
        outcome.update({f"{result.step.name}{run_ci_guards.CHECK_SEPARATOR}{c}": ok for c, ok in result.checks.items()})
        return outcome

    def compare(self, head: dict[str, bool], base: dict[str, bool]) -> subprocess.CompletedProcess:
        with tempfile.TemporaryDirectory() as tmp:
            paths = []
            for name, results in (("head", head), ("base", base)):
                path = Path(tmp) / f"{name}.json"
                path.write_text(json.dumps(results))
                paths.append(str(path))
            return subprocess.run([sys.executable, str(SCRIPT), *paths], capture_output=True, text=True, stdin=subprocess.DEVNULL)

    def test_every_check_runs_after_an_earlier_one_fails(self):
        head = self.results(["hosted", "fleet"])
        self.assertFalse(head[self.STEP])
        self.assertFalse(head[f"{self.STEP} :: check_hosted"])
        self.assertFalse(head[f"{self.STEP} :: check_fleet"], "the second check never ran after the first failed")

    def test_a_base_red_check_does_not_mask_a_new_red_check_in_the_same_step(self):
        base = self.results(["hosted"])
        head = self.results(["hosted", "fleet"])
        done = self.compare(head, base)
        self.assertEqual(done.returncode, 1, done.stdout + done.stderr)
        self.assertIn(f"::error title=Guard red on this change::{self.STEP} :: check_fleet", done.stdout)
        self.assertIn(f"::warning title=Guard red on the base too::{self.STEP} :: check_hosted", done.stdout)

    def test_the_same_base_red_alone_stays_a_warning(self):
        base = self.results(["hosted"])
        done = self.compare(self.results(["hosted"]), base)
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)

    def test_a_base_from_before_the_split_excuses_no_check(self):
        # The base's step was red as a whole: that says nothing about which check, so every red check is
        # the change's until the base reports its checks (fails closed for one landing).
        done = self.compare(self.results(["hosted"]), {self.STEP: False})
        self.assertEqual(done.returncode, 1, done.stdout + done.stderr)
        self.assertIn(f"::error title=Guard red on this change::{self.STEP} :: check_hosted", done.stdout)



class ANewItemInABaseRedStepIsTheChanges(unittest.TestCase):
    """cmux#41458: a step red on both sides was excused by its name alone. #41351 added a test no ci-guards.yml step
    runs; "Validate every workflow guard is wired" named it beside two the base already left unwired, so the job said
    "0 guard steps red on this change, 14 red on the base too" and passed (job 130668132153). A step red on both sides
    is the change's when its head failure names something the base failure does not, and when that cannot be told."""

    WIRED = "Validate every workflow guard is wired"

    def step_results(self, root: Path, outputs: dict[str, str]) -> dict:
        """Run one step per output under ROOT with the real runner, then write --results as run_ci_guards.py does."""
        steps = []
        for name, output in outputs.items():
            script = root / f"{len(steps)}.sh"
            script.write_text(f"cat <<'OUT'\n{output}\nOUT\nexit 1\n", encoding="utf-8")
            steps.append(run_ci_guards.Step(name, f"bash {script}", {}, None))
        unit = run_ci_guards.Unit("workflow-guard-tests", "ci", steps)
        return run_ci_guards.run_steps(unit, steps, {"PATH": os.environ["PATH"], "HOME": str(root)}, "0" * 40,
                                       keep_going=True)

    def compare(self, head_outputs, base_outputs, *, base_failures=True):
        with tempfile.TemporaryDirectory() as tmp:
            paths = []
            for side, outputs in (("head", head_outputs), ("base", base_outputs)):
                root = Path(tmp) / ("w" if side == "head" else "w/.guard-base")
                root.mkdir(parents=True, exist_ok=True)
                results = self.step_results(root, {k: v.replace("<ROOT>", str(root)) for k, v in outputs.items()})
                path = Path(tmp) / f"{side}.json"
                run_ci_guards.write_step_results(path, results, root)
                if side == "base" and not base_failures:
                    run_ci_guards.failures_path(path).unlink()
                paths.append(str(path))
            return subprocess.run([sys.executable, str(SCRIPT), *paths], capture_output=True, text=True, stdin=subprocess.DEVNULL)

    def outputs(self, unwired: list[str], seed: str) -> dict[str, str]:
        found = {self.WIRED: (
            "F\n" + "=" * 20 + "\nFAIL: test_every_guard_is_wired (__main__.Wired.test_every_guard_is_wired)\n"
            f'  File "<ROOT>/tests/test_ci_workflow_guards_are_wired.py", line 171, in test_every_guard_is_wired\n'
            "AssertionError: tests no workflow runs, so the invariants they assert are not enforced:\n  "
            + "\n  ".join(unwired) + f"\nRan 4 tests in 0.{seed}s\nFAILED (failures=1)")}
        # Thirteen more steps red on the base, whose output differs only in timings, temp paths, shas and the root.
        for i in range(13):
            found[f"base red step {i}"] = (
                f"FAIL: test_lock_{i} (__main__.Locks)\n  File \"<ROOT>/tests/test_lock_{i}.py\", line {i + 3}\n"
                f"AssertionError: /tmp/tmp{seed}x{i}k/Cargo.lock drifted at {seed * 7}{i:02x}abcdef\n"
                f"  File \"{run_ci_guards.RUNNER_ROOT}/scripts/ci/run_ci_guards.py\", line {i}\n"
                f"Ran 1 test in {seed}.{i}s")
        return found

    def test_a_new_unwired_test_in_a_step_already_red_on_the_base_is_the_changes(self):
        old = ["tests/test_cargo_locks.py", "tests/test_ci_single_host_fallbacks.py"]
        done = self.compare(self.outputs(old + ["tests/test_portable_jobs_bring_their_python.py"], "41"),
                            self.outputs(old, "93"))
        self.assertEqual(done.returncode, 1, done.stdout + done.stderr)
        self.assertIn(f"::error title=Guard red on this change::{self.WIRED}", done.stdout)
        self.assertIn(f"guard red step (new): {self.WIRED}", done.stdout)
        self.assertIn("tests/test_portable_jobs_bring_their_python.py", done.stdout)
        self.assertIn("1 guard steps red on this change, 13 red on the base too", done.stdout)
        for i in range(13):
            self.assertIn(f"guard red step (base): base red step {i}", done.stdout)

    def test_the_same_failure_on_both_sides_stays_the_bases(self):
        old = ["tests/test_cargo_locks.py", "tests/test_ci_single_host_fallbacks.py"]
        done = self.compare(self.outputs(old, "41"), self.outputs(list(reversed(old)), "93"))
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        self.assertIn("0 guard steps red on this change, 14 red on the base too", done.stdout)
        # Fewer items on the head than on the base: still the base's.
        done = self.compare(self.outputs(old[:1], "41"), self.outputs(old, "93"))
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)

    def test_a_step_whose_failures_cannot_be_compared_is_not_excused(self):
        old = ["tests/test_cargo_locks.py"]
        done = self.compare(self.outputs(old, "41"), self.outputs(old, "93"), base_failures=False)
        self.assertEqual(done.returncode, 1, done.stdout + done.stderr)
        self.assertIn("14 guard steps red on this change, 0 red on the base too", done.stdout)

    def test_interpreter_shutdown_noise_is_not_a_new_failure_name(self):
        # cmux#43507 (job 132737397395): "Validate base-red excusal" failed the same way on both sides, but the head's
        # output also held CPython's shutdown warning `sys:1: ResourceWarning: unclosed file <...>`, so `sys:0` was a
        # name the base's failure lacked and the step was charged to the change. Shutdown noise names nothing.
        old = ["tests/test_cargo_locks.py"]
        head = self.outputs(old, "41")
        head[self.WIRED] += ("\n" + "." * 40 + "sys:1: ResourceWarning: unclosed file <_io.BufferedReader name=6>"
                             "\nResourceWarning: Enable tracemalloc to get the object allocation traceback"
                             "\nsys:1: ResourceWarning: unclosed <socket.socket fd=7, family=2, type=1, proto=6>")
        done = self.compare(head, self.outputs(old, "93"))
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        self.assertIn("0 guard steps red on this change, 14 red on the base too", done.stdout)

    def test_a_real_new_name_beside_shutdown_noise_is_still_the_changes(self):
        old = ["tests/test_cargo_locks.py"]
        head = self.outputs(old + ["tests/test_portable_jobs_bring_their_python.py"], "41")
        head[self.WIRED] += "\nsys:1: ResourceWarning: unclosed file <_io.BufferedReader name=6>"
        done = self.compare(head, self.outputs(old, "93"))
        self.assertEqual(done.returncode, 1, done.stdout + done.stderr)
        self.assertIn("tests/test_portable_jobs_bring_their_python.py", done.stdout)
        self.assertNotIn("sys:0", done.stdout)


class AWarningLineIsNotAFailureName(unittest.TestCase):
    """hq#11346, hq#11216: "Validate base-red excusal for gh-merge-green" failed the same way on the head and the base,
    but the head's output also held CPython's `sys:1: ResourceWarning: unclosed file <...>`, so `sys:0` was a name the
    base's failure lacked and the guard group charged the step to the change (#43287, #43307, #43573, #43445). Any
    Python warning line (`<file>:<line>: <Category>Warning: ...`, its source echo, the bare tracemalloc hint) names
    nothing that failed. A real new name beside one still counts, and a failure that is only warnings stays unexcused."""

    WIRED = ANewItemInABaseRedStepIsTheChanges.WIRED
    NOISE = [
        "." * 40 + "sys:1: ResourceWarning: unclosed file <_io.BufferedReader name=6>",
        "ResourceWarning: Enable tracemalloc to get the object allocation traceback",
        "sys:1: ResourceWarning: unclosed <socket.socket fd=7, family=2, type=1, proto=6>",
        "<ROOT>/scripts/ci/base_red_excuse.py:812: DeprecationWarning: datetime.datetime.utcnow() is deprecated",
        "  now = datetime.datetime.utcnow()",
        "<frozen importlib._bootstrap>:488: RuntimeWarning: numpy.ndarray size changed",
        "/usr/lib/python3/dist-packages/urllib3/connectionpool.py:1100: urllib3.exceptions.InsecureRequestWarning: "
        "Unverified HTTPS request is being made to host 'example.invalid'",
        "  warnings.warn(",
        "tests/test_keychain.py:41: UserWarning: keychain_probe_skipped fell back to the login keychain",
    ]

    def setUp(self):
        self.cases = ANewItemInABaseRedStepIsTheChanges()

    def compare(self, head, base):
        return self.cases.compare(head, base)

    def outputs(self, unwired, seed):
        return self.cases.outputs(unwired, seed)

    def test_warning_lines_beside_the_bases_own_failure_are_excused(self):
        old = ["tests/test_cargo_locks.py"]
        head = self.outputs(old, "41")
        head[self.WIRED] += "\n" + "\n".join(self.NOISE)
        done = self.compare(head, self.outputs(old, "93"))
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        self.assertNotIn("sys:0", done.stdout)
        self.assertIn("0 guard steps red on this change, 14 red on the base too", done.stdout)

    def test_a_real_new_name_beside_warning_lines_is_still_the_changes(self):
        old = ["tests/test_cargo_locks.py"]
        head = self.outputs(old + ["tests/test_portable_jobs_bring_their_python.py"], "41")
        head[self.WIRED] += "\n" + "\n".join(self.NOISE)
        done = self.compare(head, self.outputs(old, "93"))
        self.assertEqual(done.returncode, 1, done.stdout + done.stderr)
        self.assertIn(f"::error title=Guard red on this change::{self.WIRED}", done.stdout)
        self.assertIn("its head failure names what the base's does not: tests/test_portable_jobs_bring_their_python.py",
                      done.stdout)
        self.assertNotIn("sys:0", done.stdout)

    def test_a_failure_that_is_only_warnings_is_not_excused(self):
        # Fails closed: the step is red but its output names nothing once the warnings are gone, so the head and base
        # failures cannot be compared.
        head = self.outputs(["tests/test_cargo_locks.py"], "41")
        head[self.WIRED] = "\n".join(self.NOISE)
        done = self.compare(head, self.outputs(["tests/test_cargo_locks.py"], "93"))
        self.assertEqual(done.returncode, 1, done.stdout + done.stderr)
        self.assertIn(f"{self.WIRED}: red on the base too, but its failures cannot be compared", done.stdout)

    def test_a_warning_category_inside_a_failure_line_keeps_the_test_name(self):
        import guards_new_reds

        names = guards_new_reds.failure_names([
            "FAILED tests/test_keychain.py::test_probe - DeprecationWarning: probe() is deprecated",
            "sys:1: ResourceWarning: unclosed file <_io.BufferedReader name=6>",
        ])
        self.assertIn("tests/test_keychain.py::test_probe", names)
        self.assertFalse({name for name in names if name.startswith("sys")}, names)


class AnObjectAddressIsNotAFailureName(unittest.TestCase):
    """An object repr's address (`<function f at 0x758be97b8360>`) differs in every process. "0x" glued it into one
    word the sha pattern never matched, so "Validate the Cloud chat proof script", red on the base for the same
    reason, read new on every pull request (cmux-next CI guard group, 2026-11-26: `x0e0a0>`, `x0be0b0>`)."""

    def test_two_runs_of_the_same_failure_name_the_same_things(self):
        import guards_new_reds

        head = guards_new_reds.failure_names(
            ["Exception ignored in atexit callback: <function _remove_cached_logins_on_exit at 0x758be97b8360>"])
        base = guards_new_reds.failure_names(
            ["Exception ignored in atexit callback: <function _remove_cached_logins_on_exit at 0x7f01c0ea2de0>"])
        self.assertEqual(head, base)
        self.assertIn("_remove_cached_logins_on_exit", head)


class AProgressLineIsNotAFailureName(unittest.TestCase):
    """cmux#73414 (12-06): "Validate dispatch workflow registration" failed on the base 5e1a0f8d for three workflows and
    on the head b45b6f1e for two of them, but unittest's progress line read `FF..` on the head and `FFF..` on the base,
    so `FF` was a name the base's failure lacked and the step was charged to the change. A runner's progress marks
    (unittest's one letter per test, pytest's after a file) name nothing; the FAIL lines name what failed."""

    STEP = "Validate dispatch workflow registration"
    # The step's output on each side, verbatim from both runs (the checkout's path is <ROOT>).
    BASE = """FFF..
======================================================================
FAIL: test_a_dispatch_only_workflow_registers_itself_with_a_push_on_its_own_path (__main__.WorkflowsRegisteredTests.test_a_dispatch_only_workflow_registers_itself_with_a_push_on_its_own_path) (workflow='cloud-selftest.yml')
----------------------------------------------------------------------
Traceback (most recent call last):
  File "<ROOT>/tests/test_ci_workflows_registered.py", line 80, in test_a_dispatch_only_workflow_registers_itself_with_a_push_on_its_own_path
    self.fail(f"{path.name}: add on.push.branches [feat-cmux-next] and paths "
    ~~~~~~~~~^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^
              f"[.github/workflows/{path.name}], or a dispatch of it answers 404")
              ^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^
AssertionError: cloud-selftest.yml: add on.push.branches [feat-cmux-next] and paths [.github/workflows/cloud-selftest.yml], or a dispatch of it answers 404

======================================================================
FAIL: test_a_dispatch_only_workflow_registers_itself_with_a_push_on_its_own_path (__main__.WorkflowsRegisteredTests.test_a_dispatch_only_workflow_registers_itself_with_a_push_on_its_own_path) (workflow='ios-fast-verdict-seed.yml')
----------------------------------------------------------------------
Traceback (most recent call last):
  File "<ROOT>/tests/test_ci_workflows_registered.py", line 80, in test_a_dispatch_only_workflow_registers_itself_with_a_push_on_its_own_path
    self.fail(f"{path.name}: add on.push.branches [feat-cmux-next] and paths "
    ~~~~~~~~~^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^
              f"[.github/workflows/{path.name}], or a dispatch of it answers 404")
              ^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^
AssertionError: ios-fast-verdict-seed.yml: add on.push.branches [feat-cmux-next] and paths [.github/workflows/ios-fast-verdict-seed.yml], or a dispatch of it answers 404

======================================================================
FAIL: test_a_dispatch_only_workflow_registers_itself_with_a_push_on_its_own_path (__main__.WorkflowsRegisteredTests.test_a_dispatch_only_workflow_registers_itself_with_a_push_on_its_own_path) (workflow='signer-key-handoff.yml')
----------------------------------------------------------------------
Traceback (most recent call last):
  File "<ROOT>/tests/test_ci_workflows_registered.py", line 80, in test_a_dispatch_only_workflow_registers_itself_with_a_push_on_its_own_path
    self.fail(f"{path.name}: add on.push.branches [feat-cmux-next] and paths "
    ~~~~~~~~~^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^
              f"[.github/workflows/{path.name}], or a dispatch of it answers 404")
              ^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^
AssertionError: signer-key-handoff.yml: add on.push.branches [feat-cmux-next] and paths [.github/workflows/signer-key-handoff.yml], or a dispatch of it answers 404

----------------------------------------------------------------------
Ran 3 tests in 3.891s

FAILED (failures=3)"""
    HEAD = """FF..
======================================================================
FAIL: test_a_dispatch_only_workflow_registers_itself_with_a_push_on_its_own_path (__main__.WorkflowsRegisteredTests.test_a_dispatch_only_workflow_registers_itself_with_a_push_on_its_own_path) (workflow='cloud-selftest.yml')
----------------------------------------------------------------------
Traceback (most recent call last):
  File "<ROOT>/tests/test_ci_workflows_registered.py", line 80, in test_a_dispatch_only_workflow_registers_itself_with_a_push_on_its_own_path
    self.fail(f"{path.name}: add on.push.branches [feat-cmux-next] and paths "
    ~~~~~~~~~^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^
              f"[.github/workflows/{path.name}], or a dispatch of it answers 404")
              ^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^
AssertionError: cloud-selftest.yml: add on.push.branches [feat-cmux-next] and paths [.github/workflows/cloud-selftest.yml], or a dispatch of it answers 404

======================================================================
FAIL: test_a_dispatch_only_workflow_registers_itself_with_a_push_on_its_own_path (__main__.WorkflowsRegisteredTests.test_a_dispatch_only_workflow_registers_itself_with_a_push_on_its_own_path) (workflow='signer-key-handoff.yml')
----------------------------------------------------------------------
Traceback (most recent call last):
  File "<ROOT>/tests/test_ci_workflows_registered.py", line 80, in test_a_dispatch_only_workflow_registers_itself_with_a_push_on_its_own_path
    self.fail(f"{path.name}: add on.push.branches [feat-cmux-next] and paths "
    ~~~~~~~~~^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^
              f"[.github/workflows/{path.name}], or a dispatch of it answers 404")
              ^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^
AssertionError: signer-key-handoff.yml: add on.push.branches [feat-cmux-next] and paths [.github/workflows/signer-key-handoff.yml], or a dispatch of it answers 404

----------------------------------------------------------------------
Ran 3 tests in 3.784s

FAILED (failures=2)"""

    def setUp(self):
        self.cases = ANewItemInABaseRedStepIsTheChanges()

    def test_the_head_failing_fewer_of_the_bases_workflows_names_nothing_new(self):
        import guards_new_reds

        head = guards_new_reds.failure_names(self.HEAD.splitlines())
        self.assertEqual(head - guards_new_reds.failure_names(self.BASE.splitlines()), set())
        self.assertIn("signer-key-handoff.yml", head)

    def test_the_step_stays_the_bases(self):
        done = self.cases.compare({self.STEP: self.HEAD}, {self.STEP: self.BASE})
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        self.assertIn(f"guard red step (base): {self.STEP}", done.stdout)
        self.assertIn("0 guard steps red on this change, 1 red on the base too", done.stdout)

    def test_a_new_workflow_beside_a_longer_progress_line_is_still_the_changes(self):
        # The other way round: the head fails a workflow the base does not. Its progress line is longer too, but only
        # the workflow is named as new.
        head = self.BASE.replace("ios-fast-verdict-seed.yml", "fleet-drill.yml").replace("FFF..", "FFFF..", 1)
        done = self.cases.compare({self.STEP: head}, {self.STEP: self.HEAD})
        self.assertEqual(done.returncode, 1, done.stdout + done.stderr)
        self.assertIn(f"::error title=Guard red on this change::{self.STEP}", done.stdout)
        self.assertIn("its head failure names what the base's does not: fleet-drill.yml, "
                      "github/workflows/fleet-drill.yml\n", done.stdout)

    def test_pytest_progress_after_a_file_names_only_the_file(self):
        import guards_new_reds

        self.assertEqual(guards_new_reds.failure_names(["tests/test_keychain.py ..F.sx  [ 50%]"]),
                         {"tests/test_keychain.py"})
        self.assertEqual(guards_new_reds.failure_names(["E.s.u"]), set())


class AShortenedReprIsNotAFailureName(unittest.TestCase):
    """cmux#75595 (12-06): "Jobs that only drive the build fleet run on Linux, not a gateway Mac" failed four tests on
    the base fa81d8b2 and three of them on the head. unittest shortened the same list to `'cm[180 chars]ets'` on the
    base and `'cm[148 chars]eet'` on the head (one item fewer), so `eet` (and the progress line `F.F..F`) read new.
    A shortened word is a piece of a name; the diff lines under it name each item in full."""

    STEP = "Jobs that only drive the build fleet run on Linux, not a gateway Mac"
    # The step's output on each side, verbatim (the checkout's path is <ROOT>).
    BASE = """FFF..F..
======================================================================
FAIL: test_a_gateway_job_in_a_reusable_workflow_ends_in_fleet (__main__.GatewayJobsOnLinuxTests.test_a_gateway_job_in_a_reusable_workflow_ends_in_fleet)
----------------------------------------------------------------------
Traceback (most recent call last):
  File "<ROOT>/tests/test_ci_gateway_jobs_on_linux.py", line 180, in test_a_gateway_job_in_a_reusable_workflow_ends_in_fleet
    self.assertEqual(sorted(REUSABLE_GATEWAY_KNOWN - refused), [], "renamed: drop it from REUSABLE_GATEWAY_KNOWN")
    ~~~~~~~~~~~~~~~~^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^
AssertionError: Lists differ: ['ci-macos.yml#swift-package-tests'] != []

First list contains 1 additional elements.
First extra element 0:
'ci-macos.yml#swift-package-tests'

- ['ci-macos.yml#swift-package-tests']
+ [] : renamed: drop it from REUSABLE_GATEWAY_KNOWN

======================================================================
FAIL: test_a_new_gateway_job_is_one_the_hook_takes (__main__.GatewayJobsOnLinuxTests.test_a_new_gateway_job_is_one_the_hook_takes)
----------------------------------------------------------------------
Traceback (most recent call last):
  File "<ROOT>/tests/test_ci_gateway_jobs_on_linux.py", line 172, in test_a_new_gateway_job_is_one_the_hook_takes
    self.assertEqual(sorted(refused - HOOK_UNNAMED_KNOWN), [],
    ~~~~~~~~~~~~~~~~^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^
                     "the gateway runner's hook refuses these at Set up runner: end the job id in -fleet")
                     ^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^
AssertionError: Lists differ: ['stable-next.yml#perf-budgets'] != []

First list contains 1 additional elements.
First extra element 0:
'stable-next.yml#perf-budgets'

- ['stable-next.yml#perf-budgets']
+ [] : the gateway runner's hook refuses these at Set up runner: end the job id in -fleet

======================================================================
FAIL: test_batch_swift_reads_public_results_before_using_a_private_gateway (__main__.GatewayJobsOnLinuxTests.test_batch_swift_reads_public_results_before_using_a_private_gateway)
----------------------------------------------------------------------
Traceback (most recent call last):
  File "<ROOT>/tests/test_ci_gateway_jobs_on_linux.py", line 228, in test_batch_swift_reads_public_results_before_using_a_private_gateway
    self.assertEqual(read["runs-on"], LINUX)
    ~~~~~~~~~~~~~~~~^^^^^^^^^^^^^^^^^^^^^^^^
AssertionError: "${{ [41 chars]&& 'ubuntu-24.04' || vars.CI_OVERFLOW_LINUX || 'cmux-linux' }}" != "${{ [41 chars]&& 'ubuntu-24.04' || 'cmux-linux' }}"
- ${{ github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || vars.CI_OVERFLOW_LINUX || 'cmux-linux' }}
?                                                                  --------------------------
+ ${{ github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || 'cmux-linux' }}


======================================================================
FAIL: test_no_new_job_holds_a_gateway_mac_and_the_list_only_shrinks (__main__.GatewayJobsOnLinuxTests.test_no_new_job_holds_a_gateway_mac_and_the_list_only_shrinks)
----------------------------------------------------------------------
Traceback (most recent call last):
  File "<ROOT>/tests/test_ci_gateway_jobs_on_linux.py", line 165, in test_no_new_job_holds_a_gateway_mac_and_the_list_only_shrinks
    self.assertEqual(sorted(gateway - GATEWAY_MAC), [],
    ~~~~~~~~~~~~~~~~^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^
                     "a new job on a glaeda-gateway label: a job that only runs the fleet client runs on cmux-linux "
                     ^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^
                     "with .github/actions/fleet-client")
                     ^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^
AssertionError: Lists differ: ['cloud-move-matrix.yml#matrix-fleet', 'cm[180 chars]ets'] != []

First list contains 6 additional elements.
First extra element 0:
'cloud-move-matrix.yml#matrix-fleet'

+ []
- ['cloud-move-matrix.yml#matrix-fleet',
-  'cmux-next-cef-shim-compile.yml#shim-compile-fleet',
-  'cmux-next.yml#daemon-test-fleet',
-  'cmux-next.yml#dev-release-fleet',
-  'cmux-next.yml#swift-test-fleet',
-  'stable-next.yml#perf-budgets'] : a new job on a glaeda-gateway label: a job that only runs the fleet client runs on cmux-linux with .github/actions/fleet-client

----------------------------------------------------------------------
Ran 8 tests in 30.168s

FAILED (failures=4)"""
    HEAD = """F.F..F..
======================================================================
FAIL: test_a_gateway_job_in_a_reusable_workflow_ends_in_fleet (__main__.GatewayJobsOnLinuxTests.test_a_gateway_job_in_a_reusable_workflow_ends_in_fleet)
----------------------------------------------------------------------
Traceback (most recent call last):
  File "<ROOT>/tests/test_ci_gateway_jobs_on_linux.py", line 182, in test_a_gateway_job_in_a_reusable_workflow_ends_in_fleet
    self.assertEqual(sorted(REUSABLE_GATEWAY_KNOWN - refused), [], "renamed: drop it from REUSABLE_GATEWAY_KNOWN")
    ~~~~~~~~~~~~~~~~^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^
AssertionError: Lists differ: ['ci-macos.yml#swift-package-tests'] != []

First list contains 1 additional elements.
First extra element 0:
'ci-macos.yml#swift-package-tests'

- ['ci-macos.yml#swift-package-tests']
+ [] : renamed: drop it from REUSABLE_GATEWAY_KNOWN

======================================================================
FAIL: test_batch_swift_reads_public_results_before_using_a_private_gateway (__main__.GatewayJobsOnLinuxTests.test_batch_swift_reads_public_results_before_using_a_private_gateway)
----------------------------------------------------------------------
Traceback (most recent call last):
  File "<ROOT>/tests/test_ci_gateway_jobs_on_linux.py", line 230, in test_batch_swift_reads_public_results_before_using_a_private_gateway
    self.assertEqual(read["runs-on"], LINUX)
    ~~~~~~~~~~~~~~~~^^^^^^^^^^^^^^^^^^^^^^^^
AssertionError: "${{ [41 chars]&& 'ubuntu-24.04' || vars.CI_OVERFLOW_LINUX || 'cmux-linux' }}" != "${{ [41 chars]&& 'ubuntu-24.04' || 'cmux-linux' }}"
- ${{ github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || vars.CI_OVERFLOW_LINUX || 'cmux-linux' }}
?                                                                  --------------------------
+ ${{ github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || 'cmux-linux' }}


======================================================================
FAIL: test_no_new_job_holds_a_gateway_mac_and_the_list_only_shrinks (__main__.GatewayJobsOnLinuxTests.test_no_new_job_holds_a_gateway_mac_and_the_list_only_shrinks)
----------------------------------------------------------------------
Traceback (most recent call last):
  File "<ROOT>/tests/test_ci_gateway_jobs_on_linux.py", line 167, in test_no_new_job_holds_a_gateway_mac_and_the_list_only_shrinks
    self.assertEqual(sorted(gateway - GATEWAY_MAC), [],
    ~~~~~~~~~~~~~~~~^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^
                     "a new job on a glaeda-gateway label: a job that only runs the fleet client runs on cmux-linux "
                     ^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^
                     "with .github/actions/fleet-client")
                     ^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^
AssertionError: Lists differ: ['cloud-move-matrix.yml#matrix-fleet', 'cm[148 chars]eet'] != []

First list contains 5 additional elements.
First extra element 0:
'cloud-move-matrix.yml#matrix-fleet'

+ []
- ['cloud-move-matrix.yml#matrix-fleet',
-  'cmux-next-cef-shim-compile.yml#shim-compile-fleet',
-  'cmux-next.yml#daemon-test-fleet',
-  'cmux-next.yml#dev-release-fleet',
-  'cmux-next.yml#swift-test-fleet'] : a new job on a glaeda-gateway label: a job that only runs the fleet client runs on cmux-linux with .github/actions/fleet-client

----------------------------------------------------------------------
Ran 8 tests in 29.383s

FAILED (failures=3)"""

    def setUp(self):
        self.cases = ANewItemInABaseRedStepIsTheChanges()

    def test_the_head_failing_fewer_of_the_bases_tests_names_nothing_new(self):
        import guards_new_reds

        head = guards_new_reds.failure_names(self.HEAD.splitlines())
        self.assertEqual(head - guards_new_reds.failure_names(self.BASE.splitlines()), set())
        self.assertIn("swift-test-fleet", head)  # `#` ends a name: cmux-next.yml, then swift-test-fleet

    def test_the_step_stays_the_bases(self):
        done = self.cases.compare({self.STEP: self.HEAD}, {self.STEP: self.BASE})
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        self.assertIn("0 guard steps red on this change, 1 red on the base too", done.stdout)

    def test_a_new_item_in_a_shortened_list_is_still_the_changes(self):
        # The diff line under the shortened message names the new item in full.
        head = self.HEAD.replace("-  'cmux-next.yml#swift-test-fleet']",
                                 "-  'cmux-next.yml#swift-test-fleet',\n-  'cmux-next.yml#tui-test-fleet']")
        self.assertIn("tui-test-fleet", head)
        done = self.cases.compare({self.STEP: head}, {self.STEP: self.BASE})
        self.assertEqual(done.returncode, 1, done.stdout + done.stderr)
        self.assertIn("its head failure names what the base's does not: tui-test-fleet\n", done.stdout)

    def test_only_the_shortened_word_goes(self):
        import guards_new_reds

        # `#` ends a name, so `a.yml#x` names `a.yml`; the shortened `'cm[148 chars]eet']` names nothing.
        self.assertEqual(guards_new_reds.failure_names(["AssertionError: Lists differ: ['a.yml#x', 'cm[148 chars]eet'] != []"]),
                         {"AssertionError", "Lists", "differ", "a.yml"})


def _available_cpus() -> int:
    try:
        raw = Path("/sys/fs/cgroup/cpu.max").read_text(encoding="utf-8").strip().split()
        if len(raw) == 2 and raw[0] != "max":
            quota, period = int(raw[0]), int(raw[1])
            if quota > 0 and period > 0:
                return max(1, math.ceil(quota / period))
    except OSError:
        pass
    try:
        if hasattr(os, "sched_getaffinity"):
            return max(1, len(os.sched_getaffinity(0)))
    except OSError:
        pass
    return max(1, os.cpu_count() or 1)


def _run_one_case(item: tuple[str, str]):
    cls_name, method_name = item
    cls = globals()[cls_name]
    case = cls(method_name)
    result = unittest.TestResult()
    case.run(result)
    return (
        result.testsRun,
        [(str(t), err) for t, err in result.failures],
        [(str(t), err) for t, err in result.errors],
        len(result.skipped),
        len(result.expectedFailures),
        len(result.unexpectedSuccesses),
    )


def _maybe_run_parallel() -> None:
    if (
        len(sys.argv) != 1
        or os.environ.get("TEST_GUARDS_NEW_REDS_SERIAL") == "1"
        or threading.active_count() != 1
        or multiprocessing.current_process().daemon
        or not hasattr(os, "fork")
    ):
        return
    loader = unittest.defaultTestLoader
    work: list[tuple[str, str]] = []
    for name, obj in list(globals().items()):
        if isinstance(obj, type) and issubclass(obj, unittest.TestCase) and obj is not unittest.TestCase:
            if obj.__module__ != __name__:
                continue
            for method in loader.getTestCaseNames(obj):
                work.append((name, method))
    workers = min(_available_cpus(), 8, len(work))
    if workers <= 1 or len(work) < 4:
        return
    started = time.monotonic()
    total_run = 0
    all_failures: list[tuple[str, str]] = []
    all_errors: list[tuple[str, str]] = []
    total_skipped = 0
    total_xfail = 0
    total_xpass = 0
    ctx = multiprocessing.get_context("fork")
    with concurrent.futures.ProcessPoolExecutor(max_workers=workers, mp_context=ctx) as pool:
        for ran, fails, errs, sk, xf, xp in pool.map(_run_one_case, work):
            total_run += ran
            all_failures.extend(fails)
            all_errors.extend(errs)
            total_skipped += sk
            total_xfail += xf
            total_xpass += xp
    elapsed = time.monotonic() - started
    out = sys.stderr
    for desc, err in sorted(all_errors, key=lambda kv: kv[0]):
        out.write("=" * 70 + "\n")
        out.write(f"ERROR: {desc}\n")
        out.write("-" * 70 + "\n")
        out.write(err + ("" if err.endswith("\n") else "\n"))
    for desc, err in sorted(all_failures, key=lambda kv: kv[0]):
        out.write("=" * 70 + "\n")
        out.write(f"FAIL: {desc}\n")
        out.write("-" * 70 + "\n")
        out.write(err + ("" if err.endswith("\n") else "\n"))
    out.write("-" * 70 + "\n")
    out.write(f"Ran {total_run} test{'' if total_run == 1 else 's'} in {elapsed:.3f}s\n\n")
    infos = []
    ok = not all_failures and not all_errors and not total_xpass
    if ok:
        out.write("OK")
    else:
        out.write("FAILED")
        if all_failures:
            infos.append(f"failures={len(all_failures)}")
        if all_errors:
            infos.append(f"errors={len(all_errors)}")
    if total_skipped:
        infos.append(f"skipped={total_skipped}")
    if total_xfail:
        infos.append(f"expected failures={total_xfail}")
    if total_xpass:
        infos.append(f"unexpected successes={total_xpass}")
    if infos:
        out.write(f" ({', '.join(infos)})")
    out.write("\n")
    out.flush()
    sys.exit(0 if ok else 1)


if __name__ == "__main__":
    _maybe_run_parallel()
    unittest.main()
