#!/usr/bin/env python3
"""A step still queued at IOS_VERIFY_QUEUE_TIMEOUT_S is no verdict: cmux-ci's exit 75 maps to "queued", never to a
failing record, and an unset bound leaves the client's command as it was."""
import sys
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts" / "ci"))
import ios_verify  # noqa: E402

STEP = {"name": "kit", "mode": "test", "worker": None, "args": []}


def dispatch(env: dict, code: int):
    seen = {}

    def stream(cmd, tag, env=None):
        seen["cmd"] = cmd
        seen["env"] = env
        return code, "step abcdef0123 still queued\n"
    with mock.patch.dict(ios_verify.os.environ, env, clear=False), \
            mock.patch.object(ios_verify, "stream", stream), \
            mock.patch.object(ios_verify, "xcode_label", lambda: None), \
            mock.patch.object(ios_verify, "step_key", lambda *a: "k"):
        run = ios_verify.dispatch_step(dict(STEP), "a" * 40, 1, False)
    dispatch.env = seen["env"]
    return run, seen["cmd"]


class QueueTimeout(unittest.TestCase):
    def test_bound_passes_and_75_is_queued(self):
        run, cmd = dispatch({"IOS_VERIFY_QUEUE_TIMEOUT_S": "3600"}, 75)
        self.assertEqual(cmd[cmd.index("--queue-timeout") + 1], "3600")
        self.assertEqual(run["result"], "queued")

    def test_unset_bound_is_todays_command_and_75_fails(self):
        with mock.patch.dict(ios_verify.os.environ, {}, clear=False):
            ios_verify.os.environ.pop("IOS_VERIFY_QUEUE_TIMEOUT_S", None)
            run, cmd = dispatch({}, 75)
        self.assertNotIn("--queue-timeout", cmd)
        self.assertEqual(run["result"], "fail")

    def test_other_exits_keep_their_result(self):
        self.assertEqual(dispatch({"IOS_VERIFY_QUEUE_TIMEOUT_S": "3600"}, 0)[0]["result"], "pass")
        self.assertEqual(dispatch({"IOS_VERIFY_QUEUE_TIMEOUT_S": "3600"}, 1)[0]["result"], "fail")

    def test_step_names_its_pr_to_cmux_ci(self):
        """The broker route runs a PR head only with its number; a detached checkout has no branch to read it from."""
        dispatch({}, 0)
        self.assertEqual(dispatch.env["CMUX_CI_PR"], "1")

    def test_bad_values_mean_no_bound(self):
        for raw in ("", "0", "-5", "soon"):
            self.assertIsNone(ios_verify.queue_timeout({"IOS_VERIFY_QUEUE_TIMEOUT_S": raw}))


if __name__ == "__main__":
    unittest.main()
