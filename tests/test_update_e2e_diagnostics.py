"""The signed update replay keeps the evidence behind a staging failure."""
import contextlib
import importlib.util
import io
import json
import plistlib
import subprocess
import tempfile
from pathlib import Path
import sys
import unittest
from unittest.mock import patch

SCRIPT = Path(__file__).resolve().parents[1] / "scripts/cmux-next/update-e2e.py"
spec = importlib.util.spec_from_file_location("update_e2e", SCRIPT)
replay = importlib.util.module_from_spec(spec)
with patch.object(sys, "argv", [str(SCRIPT)]):
    spec.loader.exec_module(replay)


class App:
    path = "/scratch/cmux NEXT.app"

    def __init__(self, states):
        self.states = iter(states)
        self.last = {}

    def status(self):
        self.last = next(self.states, self.last)
        return self.last

    def rpc(self, *args):
        return {"error": "check refused"}


class ClickStartItemTests(unittest.TestCase):
    def test_two_item_feed_reuses_the_older_build(self):
        target, previous = {"build": "300"}, {"build": "200"}
        self.assertEqual(replay.click_start_item([target, previous], previous, target), previous)

    def test_three_item_feed_prefers_a_distinct_older_build(self):
        target, previous, oldest = ({"build": build} for build in ("300", "200", "100"))
        self.assertEqual(replay.click_start_item([target, previous, oldest], previous, target), oldest)

    def test_explicit_older_target_cannot_use_a_newer_click_source(self):
        newest, target, previous = ({"build": build} for build in ("300", "200", "100"))
        self.assertEqual(replay.click_start_item([newest, target, previous], previous, target), previous)

    def test_no_older_build_fails_the_requested_click_leg(self):
        newest, target = {"build": "300"}, {"build": "200"}
        with self.assertRaisesRegex(ValueError, "no older build"):
            replay.click_start_item([newest, target], newest, target)


class StagingEvidenceTests(unittest.TestCase):
    def run_stage(self, states, expected_build=None, installed="old", label="quit path"):
        def wait(predicate, *_):
            for _ in range(15):
                result = predicate()
                if result:
                    return result
            return None

        output = io.StringIO()
        replay.results.clear()
        with contextlib.redirect_stdout(output), patch.object(replay, "wait", wait), \
                patch.object(replay, "bundle_build", return_value=installed):
            result = replay.stage_update(App(states), label, expected_build)
        diagnostics = [line for line in output.getvalue().splitlines() if line.startswith("[DIAGNOSTIC] ")]
        self.assertEqual(len(diagnostics), 1, output.getvalue())
        return result, json.loads(diagnostics[0].removeprefix("[DIAGNOSTIC] "))

    def test_timeout_keeps_check_error_and_status_log_even_if_socket_disappears(self):
        state = {"phase": "error", "automatic_checks": False, "log": ["signature rejected"]}
        (staged, _), evidence = self.run_stage([state, {}])
        self.assertIsNone(staged)
        self.assertEqual(replay.results[0][1], "FAIL")
        self.assertEqual(evidence["check_result"], {"error": "check refused"})
        self.assertIn(state, evidence["states"])
        self.assertEqual(evidence["states"][-1], {})

    def test_success_keeps_raw_installing_contract_and_notice_card_assertion(self):
        state = {"phase": "installing", "detected_version": "new", "badge": "Update Ready", "card": None,
                 "log": ["signature verified"]}
        (staged, log), evidence = self.run_stage([state])
        self.assertEqual(staged, state)
        self.assertEqual(log, "signature verified")
        self.assertTrue(all(row[1] == "PASS" for row in replay.results))
        self.assertEqual(evidence["states"], [state])

    def test_changing_status_history_is_bounded_and_keeps_final_error(self):
        states = [{"phase": "downloading", "log": [str(n)]} for n in range(15)]
        states.append({"phase": "error", "log": ["download failed"]})
        (staged, _), evidence = self.run_stage(states)
        self.assertIsNone(staged)
        self.assertLessEqual(len(evidence["states"]), 12)
        self.assertEqual(evidence["states"][-1], states[-1])

    def test_notice_card_still_fails_visibility_assertion(self):
        state = {"phase": "installing", "badge": "Update Ready", "card": {"kind": "error"}}
        self.run_stage([state])
        self.assertEqual(replay.results[-1][1], "FAIL")

    def test_idle_replacement_still_succeeds_when_socket_has_gone(self):
        (staged, _), evidence = self.run_stage([{}], expected_build="new", installed="new", label="idle path")
        self.assertEqual(staged, {"phase": "replaced", "build": "new"})
        self.assertTrue(all(row[1] == "PASS" for row in replay.results))
        self.assertEqual(evidence["states"], [{}])



class PublishMidRunTests(unittest.TestCase):
    """A Nightly published between the run's feed read and the relaunch: the app correctly updates to it
    (run 48442433580: the feed read listed 4828575747301, 4843390478401 went live 21 s before the run
    started, and the relaunch read 4843390478401)."""

    START, RECORDED, PUBLISHED = "4827706310201", "4828575747301", "4843390478401"

    def feed(self, *builds):
        return [{"build": b, "url": f"https://feed.invalid/{b}.dmg", "deltas": {}} for b in builds]

    class Status:
        def __init__(self, build):
            self.build = build

        def status(self):
            return {"build": self.build}

        def rpc(self, *args):
            return {}

    def check(self, running, on_disk, feed):
        replay.results.clear()
        with contextlib.redirect_stdout(io.StringIO()), \
                patch.object(replay, "wait", lambda predicate, *_: predicate()), \
                patch.object(replay, "bundle_build", return_value=on_disk), \
                patch.object(replay, "feed_items", return_value=feed):
            replay._feed_lists.clear()
            ok = replay.check_relaunched_build(self.Status(running), "/scratch/cmux NIGHTLY.app",
                                               self.RECORDED, "quit path")
        return ok, next(row for row in replay.results if "relaunched build" in row[0])

    def test_a_build_published_mid_run_is_the_new_build(self):
        ok, row = self.check(self.PUBLISHED, self.PUBLISHED, self.feed(self.PUBLISHED, self.RECORDED))
        self.assertTrue(ok, row)
        self.assertEqual(row[1], "PASS")

    def test_the_recorded_build_still_passes(self):
        ok, _ = self.check(self.RECORDED, self.RECORDED, self.feed(self.RECORDED))
        self.assertTrue(ok)

    def test_exact_receipt_fails_if_the_relaunched_build_was_superseded(self):
        with patch.object(replay.opts, "exact_to_build", self.RECORDED, create=True):
            ok, row = self.check(self.PUBLISHED, self.PUBLISHED, self.feed(self.PUBLISHED, self.RECORDED))
        self.assertFalse(ok, row)
        self.assertEqual(row[1], "FAIL")

    def test_exact_receipt_accepts_the_requested_running_and_installed_build(self):
        with patch.object(replay.opts, "exact_to_build", self.RECORDED, create=True):
            ok, row = self.check(self.RECORDED, self.RECORDED, self.feed(self.RECORDED))
        self.assertTrue(ok, row)

    def test_explicit_empty_exact_target_is_invalid(self):
        stderr = io.StringIO()
        with patch.object(sys, "argv", [str(SCRIPT), "--exact-to", ""]), contextlib.redirect_stderr(stderr):
            with self.assertRaises(SystemExit) as failed:
                spec.loader.exec_module(importlib.util.module_from_spec(spec))
        self.assertEqual(failed.exception.code, 2)
        self.assertIn("--exact-to requires a numeric build", stderr.getvalue())

    def test_exact_receipt_stops_before_install_if_the_feed_already_advanced(self):
        with patch.object(replay.opts, "exact_to_build", self.RECORDED, create=True), \
                patch.object(replay, "preflight"), \
                patch.object(replay, "feed_items", return_value=self.feed(self.PUBLISHED, self.RECORDED)), \
                patch.object(replay, "snapshot", side_effect=AssertionError("setup began")):
            with self.assertRaisesRegex(SystemExit, f"feed offers {self.PUBLISHED}"):
                replay.main()

    def test_exact_receipt_with_one_item_requires_an_explicit_older_build(self):
        with patch.object(replay.opts, "exact_to_build", self.RECORDED), \
                patch.object(replay, "preflight"), \
                patch.object(replay, "feed_items", return_value=self.feed(self.RECORDED)), \
                patch.object(replay, "snapshot", side_effect=AssertionError("setup began")):
            with self.assertRaisesRegex(SystemExit, "pass --from with an older published build"):
                replay.main()

    def test_no_update_still_fails(self):
        ok, row = self.check(self.START, self.START, self.feed(self.PUBLISHED, self.RECORDED))
        self.assertFalse(ok)
        self.assertEqual(row[1], "FAIL")

    def test_a_newer_build_the_feed_never_listed_fails(self):
        ok, _ = self.check("4899999999999", "4899999999999", self.feed(self.PUBLISHED, self.RECORDED))
        self.assertFalse(ok)

    def test_a_running_app_that_is_not_the_bundle_on_disk_fails(self):
        ok, _ = self.check(self.START, self.PUBLISHED, self.feed(self.PUBLISHED, self.RECORDED))
        self.assertFalse(ok)

    def test_reached_build_is_strict_about_the_update_happening(self):
        with patch.object(replay, "feed_items", return_value=self.feed(self.PUBLISHED, self.RECORDED)):
            replay._feed_lists.clear()
            self.assertTrue(replay.reached_build(self.PUBLISHED, self.RECORDED))
            self.assertTrue(replay.reached_build(self.RECORDED, self.RECORDED))
            self.assertFalse(replay.reached_build(self.START, self.RECORDED))
            self.assertFalse(replay.reached_build(None, self.RECORDED))
            self.assertFalse(replay.reached_build(self.PUBLISHED, None))
            self.assertFalse(replay.reached_build("not-a-build", self.RECORDED))

    def test_quit_and_idle_legs_judge_the_build_through_reached_build(self):
        source = SCRIPT.read_text()
        leg = source[source.index("s, sparkle_log = stage_update("):source.index('record("terminal output kept')]
        self.assertNotIn('== to_item["build"]', leg)
        self.assertIn("reached_build(", leg)

    def test_no_leg_compares_a_build_to_the_recorded_one_exactly(self):
        # The stable click leg and the nightly click path race a mid-run publish the same way.
        self.assertNotIn('== to_item["build"]', SCRIPT.read_text())


class FeedSourceTests(unittest.TestCase):
    def test_expected_source_stays_with_its_feed_build(self):
        source = "a" * 40
        xml = f"""<rss><channel><item><sparkle:version>101</sparkle:version>
          <cmux:sourceCommit>{source}</cmux:sourceCommit>
          <enclosure url="https://feed.invalid/101.dmg"/></item>
          <item><sparkle:version>100</sparkle:version>
          <enclosure url="https://feed.invalid/100.dmg"/></item></channel></rss>"""
        with patch.object(replay, "fetch", return_value=io.BytesIO(xml.encode())):
            items = replay.feed_items()
        self.assertEqual(items[0].get("source_commit"), source)
        self.assertIsNone(items[1].get("source_commit"))


class InstalledSourceTests(unittest.TestCase):
    SHA = "a" * 40
    BUILD = "101"

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.path = Path(self.tmp.name) / "cmux NIGHTLY.app"
        (self.path / "Contents").mkdir(parents=True)
        self.info = {"CFBundleVersion": self.BUILD, "CFBundleIdentifier": replay.BUNDLE_ID, "CMUXCommit": self.SHA}
        self.identity = {"pid": 123, "app_bundle_path": str(self.path), "build": self.BUILD,
                         "bundle_id": replay.BUNDLE_ID,
                         "app_cli_path": str(self.path / "Contents/Resources/bin/cmux")}
        self.app = unittest.mock.Mock()
        self.app.rpc.return_value = self.identity
        self.app.status.return_value = {"build": self.BUILD}
        self.app.cli.return_value = subprocess.CompletedProcess([], 0, json.dumps({"build_commit": "b" * 40,
                                                                                 "app_commit": self.SHA}), "")
        replay.results.clear()
        replay.source_receipts.clear()

    def receipt(self, expected=SHA, build=BUILD, write=True):
        if write:
            (self.path / "Contents/Info.plist").write_bytes(plistlib.dumps(self.info))
        return replay.installed_source_receipt(self.app, str(self.path), build, expected, self.BUILD)

    def test_exact_running_bundle_source_passes_with_cli_source_separate(self):
        receipt = self.receipt()
        self.assertEqual(receipt["status"], "PASS", receipt)
        self.assertEqual(receipt["app_commit"], self.SHA)
        self.assertEqual(receipt["cli"]["build_commit"], "b" * 40)
        self.assertFalse(receipt["cli"]["matches_expected_source"])
        self.assertEqual(self.app.rpc.call_args_list, [unittest.mock.call("system.identify")] * 2)
        self.app.cli.assert_called_once_with("--version", "--json", timeout=10)

    def test_missing_or_invalid_app_source_cannot_pass(self):
        for commit in (None, "", "$(CMUX_COMMIT)", "aaaaaa", 123):
            with self.subTest(commit=commit):
                self.info.pop("CMUXCommit", None)
                if commit is not None:
                    self.info["CMUXCommit"] = commit
                self.assertEqual(self.receipt()["status"], "UNVERIFIED")

    def test_missing_or_short_feed_source_cannot_pass(self):
        for expected in (None, "", self.SHA[:7], "z" * 40):
            with self.subTest(expected=expected):
                self.assertEqual(self.receipt(expected=expected)["status"], "UNVERIFIED")

    def test_matching_short_source_is_prefix_evidence_only(self):
        self.info["CMUXCommit"] = self.SHA[:7]
        receipt = self.receipt()
        self.assertEqual(receipt["status"], "UNVERIFIED")
        self.assertTrue(receipt["prefix_matches_expected"])
        self.assertEqual(receipt["app_commit"], self.SHA[:7])

    def test_source_mismatch_and_dirty_source_fail(self):
        for commit, dirty in (("b" * 40, False), ("b" * 7, False), (self.SHA, True)):
            with self.subTest(commit=commit, dirty=dirty):
                self.info.update(CMUXCommit=commit, CMUXCommitDirty=dirty)
                self.assertEqual(self.receipt()["status"], "FAIL")

    def test_another_running_bundle_is_not_read(self):
        self.identity["app_bundle_path"] = str(self.path.parent / "other.app")
        self.assertEqual(self.receipt()["status"], "FAIL")
        self.app.cli.assert_not_called()

    def test_missing_running_identity_is_unverified(self):
        for identity in ({}, {"error": "unavailable"}, None, {**self.identity, "pid": None}):
            with self.subTest(identity=identity):
                self.app.rpc.return_value = identity
                self.assertEqual(self.receipt()["status"], "UNVERIFIED")

    def test_process_change_during_read_is_unverified(self):
        self.app.rpc.side_effect = [self.identity, {**self.identity, "pid": 124}]
        self.assertEqual(self.receipt()["status"], "UNVERIFIED")

    def test_running_and_disk_build_mismatch_fails(self):
        self.info["CFBundleVersion"] = "100"
        self.assertEqual(self.receipt()["status"], "FAIL")

    def test_unreadable_bundle_source_is_unverified(self):
        self.assertEqual(self.receipt(write=False)["status"], "UNVERIFIED")
        for data in ("invalid plist", '<?xml version="1.0"?><plist><dict><key>a</key>'):
            with self.subTest(data=data):
                (self.path / "Contents/Info.plist").write_text(data)
                self.assertEqual(self.receipt(write=False)["status"], "UNVERIFIED")

    def test_later_feed_build_does_not_inherit_the_source_pin(self):
        self.assertEqual(self.receipt(build="100")["status"], "UNVERIFIED")

    def test_cli_missing_or_unreadable_never_supplies_native_source(self):
        for version in (subprocess.CompletedProcess([], 1, "", "unavailable"),
                        subprocess.CompletedProcess([], 0, "old CLI text", "")):
            with self.subTest(version=version):
                self.app.cli.return_value = version
                receipt = self.receipt()
                self.assertEqual(receipt["status"], "PASS")
                self.assertEqual(receipt["cli"]["status"], "UNVERIFIED")
        self.info.pop("CMUXCommit")
        self.assertEqual(self.receipt()["status"], "UNVERIFIED")

    def test_real_readback_entrypoint_preserves_build_pass_without_source_pass(self):
        self.info.pop("CMUXCommit")
        self.receipt()
        with contextlib.redirect_stdout(io.StringIO()), patch.object(replay, "wait", lambda f, *_: f()):
            self.assertTrue(replay.check_relaunched_build(self.app, str(self.path), self.BUILD, "quit path", self.SHA))
        self.assertEqual([r[1] for r in replay.results], ["PASS", "UNVERIFIED"])
        summary = replay.result_summary()
        self.assertTrue(summary["checks_ok"])
        self.assertFalse(summary["source_identity_verified"])
        self.assertFalse(summary["ok"])

    def test_empty_receipts_never_prove_source_identity(self):
        self.assertFalse(replay.result_summary()["ok"])
        replay.source_receipts.append(self.receipt())
        self.assertTrue(replay.result_summary()["ok"])
        replay.source_receipts.append({"status": "UNVERIFIED"})
        self.assertFalse(replay.result_summary()["ok"])


if __name__ == "__main__":
    unittest.main()
