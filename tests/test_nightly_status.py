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
