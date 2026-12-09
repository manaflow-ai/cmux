#!/usr/bin/env python3
"""The internal-group assign retries App Store Connect's NOT_FOUND while the new build settles.

The TestFlight (cmux CLASSIC) schedule went red on cmux main twice on 2026-12-09
(runs 48361353523 and 48408846065), with "assign build HTTP 404 (code=NOT_FOUND)".
Both times the build had already read processingState=VALID. The runs either side
were green with the same group id. App Store Connect lists a build as VALID a little
before the betaGroups/builds relationship accepts it, so a one-shot POST fails a build
that a retry a few seconds later assigns. This test feeds one 404 NOT_FOUND then a
204 and expects the assign to retry and succeed. A 404 that outlasts the deadline
still fails, and any other status still fails on the first try. The external-group
helper makes the same POST, so it is held to the same three cases.
"""

import importlib.util
import sys
import time
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
SCRIPTS = ROOT / "ios" / "scripts"
INTERNAL = SCRIPTS / "asc_assign_internal_testflight_group.py"
EXTERNAL = SCRIPTS / "asc_assign_external_testflight_group.py"


def load(script=INTERNAL):
    spec = importlib.util.spec_from_file_location(f"asc_assign_group_{script.stem}", script)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class AssignRetriesNotFound(unittest.TestCase):
    @staticmethod
    def _load():
        return load(INTERNAL)

    def run_main(self, module, post_replies, timeout="600"):
        posts = []

        def fake_request(token, method, path, payload=None):
            assert method == "POST", (method, path)
            posts.append(path)
            return post_replies[min(len(posts), len(post_replies)) - 1]

        group = {"id": "g1", "name": "cmux CLASSIC", "has_access_to_all_builds": False}
        clock = [1000.0]

        def fake_sleep(seconds):
            clock[0] += seconds

        argv = ["asc", "--bundle-id", "com.example", "--build-number", "1", "--group-id", "g1",
                "--poll-seconds", "5", "--timeout-seconds", timeout]
        if hasattr(module, "_select_groups"):
            select = mock.patch.object(module, "_select_groups", return_value=[group])
            review = mock.patch.object(module, "_ensure_external_review_submission", return_value="submitted")
        else:
            select = mock.patch.object(module, "_select_group", return_value=group)
            review = mock.patch.object(module, "_write_state")
        with mock.patch.object(module, "_token", return_value="t"), \
             mock.patch.object(module, "_resolve_app_id", return_value="app"), \
             mock.patch.object(module, "_list_beta_groups", return_value=[group]), \
             select, review, \
             mock.patch.object(module, "_find_build", return_value=("b1", "VALID")), \
             mock.patch.object(module, "_group_has_build", return_value=False), \
             mock.patch.object(module, "_request", side_effect=fake_request), \
             mock.patch.object(module.time, "sleep", side_effect=fake_sleep), \
             mock.patch.object(module.time, "time", side_effect=lambda: clock[0]), \
             mock.patch.object(sys, "argv", argv):
            return module.main(), posts

    def test_one_not_found_then_accepted_assigns(self):
        module = self._load()
        not_found = (404, {"errors": [{"code": "NOT_FOUND"}]})
        code, posts = self.run_main(module, [not_found, (204, {})])
        self.assertEqual(code, 0)
        self.assertEqual(len(posts), 2)

    def test_not_found_past_the_deadline_still_fails(self):
        module = self._load()
        not_found = (404, {"errors": [{"code": "NOT_FOUND"}]})
        with self.assertRaisesRegex(RuntimeError, "HTTP 404"):
            self.run_main(module, [not_found], timeout="30")

    def test_other_errors_fail_at_once(self):
        module = self._load()
        with self.assertRaisesRegex(RuntimeError, "HTTP 403"):
            _, posts = self.run_main(module, [(403, {"errors": [{"code": "FORBIDDEN_ERROR"}]}), (204, {})])



class ExternalAssignRetriesNotFound(AssignRetriesNotFound):
    @staticmethod
    def _load():
        return load(EXTERNAL)


if __name__ == "__main__":
    unittest.main()
