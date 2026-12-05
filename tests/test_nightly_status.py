#!/usr/bin/env python3
"""nightly_status.py: the one answer to "what is blocking cmux NEXT nightlies", and the watchdog's one notice per cause.

The classes are checked on the failures that blocked publishing on 2026-12-03/04 (runs 47187656696..47231628853:
the macOS matrix gate's disk floor on its VM host; 47244232364: the app FFI pin drift; earlier: notarization).
"""
from __future__ import annotations

import importlib.util
import json
import tempfile
import unittest
from datetime import datetime, timezone
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("nightly_status", ROOT / "scripts/ci/nightly_status.py")
ns = importlib.util.module_from_spec(spec)
assert spec.loader is not None
spec.loader.exec_module(ns)


class ClassifyTest(unittest.TestCase):
    def test_the_incidents_of_2026_12_03(self) -> None:
        cases = [
            ("macos-matrix-nightly", "Check every supported macOS, one at a time",
             "macOS 27's image needs about 43 GB and /Users/Shared/cmux-macos-matrix has 130 GB free: fetching it "
             "would take the host under its 100 GB floor", "gate-infra"),
            ("nightly-next-one", "Wait for the macOS matrix job's verdict", "", "gate-infra"),
            ("nightly-next-one", "Build nightly app (Release)",
             "red: Packages/macOS/CmuxNext/Sources/CmuxNextSettings/ChatRootValidator.swift: stale-in-pin op "
             "'chat_roots.refusal'", "pin-drift"),
            ("nightly-next-one", "Build nightly app (Release)", "error: cannot find 'Foo' in scope", "product"),
            ("nightly-next-one", "Notarize app ticket through final DMG", "", "infra"),
            ("nightly App Store shelf", "Every Discover listing installs and shows something, on the build commit",
             "##[error]The runner has received a shutdown signal.", "infra"),
            ("nightly-next-one", "Launch smoke from a fresh home", "FAIL: launch", "product"),
        ]
        for job, step, text, want in cases:
            self.assertEqual(ns.classify(job, step, text), want, (job, step, text))

    def test_the_signatures_of_the_seven_days_to_2026_12_04(self) -> None:
        """One case per recurring signature in the 136 failed or cancelled nightly-next runs of 2026-11-27..12-04."""
        cases = [
            ("nightly-next-one", "Build nightly app (Release)",
             "error: unexpected service error: The Xcode build system has crashed. Build again to continue.", "flake"),
            ("close-nightly-failure-issue", "Close the nightly failure issue",
             "##[error]rate-limited until 06:55Z; not waiting 2148 s: the job ends first", "infra"),
            ("nightly-next-hedge", "Set up runner",
             "##[error]glaeda-cmux-runner-hook: refused: untrusted: NEXT nightly needs its exact head", "infra"),
            ("nightly-next-one", "Bundle the cmux-tui client",
             "error: tree 4ee3c8e5e553d3de3dbf87b17119ac7568b9d81d is not published, no candidate", "infra"),
            ("nightly-next-one", "Bundle the OptChat Chief and the iPhone host",
             "error: the 'cargo' binary, normally provided by the 'cargo' component, is not applicable to the "
             "'1.95.0-aarch64-apple-darwin' toolchain", "pin-drift"),
            ("nightly-next-one", "Build Ghostty CLI helper",
             "error: error: cannot execute tool 'metal' due to missing Metal Toolchain", "infra"),
            ("nightly App Store shelf", "Every Discover listing installs and shows something, on the build commit",
             "error: could not parse/generate dep info at: /cache/work/x", "infra"),
            ("nightly App Store shelf", "Every Discover listing installs and shows something, on the build commit",
             "error[E0365]: `ChatName` is private, and cannot be re-exported", "product"),
            ("nightly-next-one", "Generate third-party notices (cmux-next)", "##[error]notices failed (status 1)",
             "product"),
            ("nightly-next-one", "Build nightly app (Release)",
             "##[error]xcodebuild failed with status=65\n##[error]cannot find 'AccountsModel' in scope", "product"),
        ]
        for job, step, text, want in cases:
            self.assertEqual(ns.classify(job, step, text), want, (job, step, text))

    def test_every_rule_names_a_known_class(self) -> None:
        rules = json.loads((ROOT / "scripts/ci/nightly-steps/nightly-cause-classes.json").read_text())["rules"]
        self.assertTrue({r["class"] for r in rules} <= {"product", "pin-drift", "gate-infra", "infra", "flake", "other"})


class FirstFailureTest(unittest.TestCase):
    def test_the_earliest_failed_job_and_its_first_failed_step(self) -> None:
        jobs = [
            {"name": "report-nightly-failure", "conclusion": "failure", "started_at": "2026-12-04T01:00:00Z", "steps": []},
            {"name": "nightly-next-one", "conclusion": "failure", "started_at": "2026-12-04T01:36:52Z",
             "steps": [{"name": "Build nightly app (Release)", "conclusion": "failure"},
                       {"name": "Finish the signed-app checks", "conclusion": "failure"}]},
            {"name": "nightly-next-hedge", "conclusion": "failure", "started_at": "2026-12-04T01:37:00Z", "steps": []},
        ]
        job, step = ns.first_failure(jobs)
        self.assertEqual((job["name"], step), ("nightly-next-one", "Build nightly app (Release)"))

    def test_stale_pin_lines_the_build_repinned_past_are_not_the_failure(self) -> None:
        """Run 47262057604: the op check named the committed pin stale, the build then linked its own FFI release
        and passed the check; the failure was a Swift compile error later in the log (the #72807 revert)."""
        stamp = "2026-12-04T03:55:00.0000000Z "
        log = "\n".join(stamp + line for line in [
            "gh-refused\t2026-12-04T03:29:20Z\tNightly macOS build\tnightly-next-one\t403\tprimary\tgh api x",
            "red: Packages/macOS/CmuxNext/Sources/A.swift: stale-in-pin op 'base_y' (line 97)",
            "app FFI tip pin: this build links cmux-app-ffi-719056ab (HEAD's FFI sources), not the committed 5a4c3123",
            "app-ffi-op-pin: ok: all 507 Swift-called FFI ops are present",
            "    private func recordFailure(_ key: WorkspaceKey, _ error: Error) {",
            "    if plan?.refused == true { failed(x) }",
            '    echo \\"error: WindowRulesWireTypesPlugin needs Python 3.10+\\" >&2',
            "/src/WorkspaceContentView.swift:63:17: error: nonisolated deinitializer 'deinit' has different actor isolation",
            "##[error]xcodebuild failed with status=65; build errors and resource diagnostics follow",
        ])
        lines = ns.error_lines(log)
        self.assertNotIn("stale-in-pin", " ".join(lines))
        self.assertIn("nonisolated deinitializer", lines[0])
        self.assertEqual(ns.classify("nightly-next-one", "Build nightly app (Release)", "\n".join(lines)), "product")

    def test_runner_hook_lines_are_not_errors(self) -> None:
        log = ("2026-12-04T01:37:01.2474510Z glaeda-cmux-runner-hook: it waits 3600 s at most ... then is refused\n"
               "2026-12-04T01:41:08.6358670Z red: x.swift: stale-in-pin op 'arrival'\n")
        self.assertEqual(ns.error_lines(log), ["red: x.swift: stale-in-pin op 'arrival'"])


class NotifyTest(unittest.TestCase):
    def status(self, stale_h: float, key: str = "pin-drift|nightly-next-one|Build nightly app (Release)",
               published: str = "a" * 40) -> dict:
        return {"published": {"build": "1", "sha": published, "at": "2026-12-03T19:55:32Z", "age_h": stale_h},
                "tip": {"sha": "b" * 40, "at": "x"}, "waiting_commits": 3, "running": [], "stale_h": stale_h,
                "blocker": {"run": "r", "sha": "c" * 40, "job": "nightly-next-one", "step": "s", "runner": "m",
                            "class": "pin-drift", "errors": [], "key": key,
                            "culprit": {"short": "f4a57be3", "author": "x", "date": "d", "subject": "s", "why": "w"}}}

    def test_one_notice_per_distinct_cause_and_none_while_fresh(self) -> None:
        state = Path(self.enterContext(tempfile.TemporaryDirectory())) / "s.json"
        sent = []
        run = lambda argv, check=False: sent.append(argv)  # noqa: E731
        send = ["cmux", "chief", "-p", "{}"]
        self.assertIn("quiet", ns.notify(self.status(1.0), state, 3, send, run))
        self.assertTrue(ns.notify(self.status(4.0), state, 3, send, run).startswith("sent"))
        self.assertIn("already sent", ns.notify(self.status(5.0), state, 3, send, run))
        self.assertTrue(ns.notify(self.status(6.0, key="gate-infra|macos|x"), state, 3, send, run).startswith("sent"))
        self.assertEqual(len(sent), 2, "a repeat of the same cause is never sent again")
        self.assertIn("f4a57be3", sent[0][-1], "the notice names the culprit")
        # A publication clears the record: the same cause after a new build is news again.
        self.assertTrue(ns.notify(self.status(4.0, published="d" * 40), state, 3, send, run).startswith("sent"))

    def test_stale_with_no_failed_run_and_none_running_is_a_stalled_cause(self) -> None:
        """Nothing failed and nothing runs, yet feat-cmux-next is hours ahead: nobody asked for a build. Before, the
        watchdog said nothing in this case ("no failed run to name yet") however long it lasted."""
        state = Path(self.enterContext(tempfile.TemporaryDirectory())) / "s.json"
        sent = []
        run = lambda argv, check=False: sent.append(argv)  # noqa: E731
        s = self.status(5.0)
        s["blocker"] = None
        s["running"] = [{"run": "r", "sha": "e" * 12}]
        self.assertIn("a run is on its way", ns.notify(s, state, 3, ["x", "{}"], run))
        s["running"] = []
        self.assertEqual(ns.notify(s, state, 3, ["x", "{}"], run), "sent stalled|" + "a" * 12)
        self.assertIn("nothing asked for a build", sent[0][-1])

    def test_github_delivery_comments_once_per_cause_on_the_incident(self) -> None:
        """The hourly workflow's path: the marker report-nightly-failure.cjs writes, so either side says a cause once."""
        posts: list[tuple[str, dict]] = []
        comments: list[dict] = []

        def gh(path: str):
            if "/issues?labels=nightly-next-failure" in path:
                return [{"number": 9}] if posts or comments else []
            return comments if "page=1" in path else []

        post = lambda path, fields: posts.append((path, fields))  # noqa: E731
        deliver = lambda key, text: ns.github_deliver("o/r", key, text, gh, post)  # noqa: E731
        s = self.status(4.0)
        self.assertTrue(ns.notify(s, Path("/nonexistent"), 3, [], deliver=deliver).startswith("sent"))
        self.assertEqual(posts[0][0], "repos/o/r/issues", "no open incident: it opens one")
        self.assertIn("<!-- nightly-cause: pin-drift|nightly-next-one|Build nightly app (Release) -->", posts[0][1]["body"])
        comments.append({"body": posts[0][1]["body"]})
        self.assertIn("already said", ns.notify(s, Path("/nonexistent"), 3, [], deliver=deliver))
        self.assertTrue(ns.notify(self.status(4.0, key="other|j|s"), Path("/nonexistent"), 3, [],
                                  deliver=deliver).startswith("sent"))
        self.assertEqual(posts[-1][0], "repos/o/r/issues/9/comments")


if __name__ == "__main__":
    unittest.main()
