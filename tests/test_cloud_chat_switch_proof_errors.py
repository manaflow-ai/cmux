#!/usr/bin/env python3
"""cloud-chat-switch-proof.py reads the real cause of every start failure.

Cloud MVP readback run 46517998561 printed `CSW FAIL drill.StartFailed: exit 1 code None injected False message ''`
(and the same for drill.AgentLimit, clone.named) while the CLI had answered, on stderr,
`{"code":"cloud.start_failed","message":"The machine failed at a final stage","details":{"injected":true}}`: the one
`--json` error shape (wire.rs json_error_envelope). The proof read only `answer["error"]` from stdout, so it dropped
the cause. This runs each step against a fake CLI that answers each failure kind the way the CLI does.
"""
import importlib.util
import json
import os
import stat
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
HERE = ROOT / "scripts/measure"


def load(name, file):
    spec = importlib.util.spec_from_file_location(name, HERE / file)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


proof = load("csw_proof", "cloud-chat-switch-proof.py")
cmv = proof.cmv

# Each failure kind as the CLI wrote it in run 46517998561 (stderr, exit 1), trimmed.
ANSWERS = {
    "StartFailed": {"code": "cloud.start_failed", "details": {"injected": True, "trace_id": "8ddf"},
                    "message": "The machine failed at a final stage", "retryable": False},
    "AgentLimit": {"code": "agent.limit_reached", "details": {"injected": True, "trace_id": "1d7c"},
                   "message": "The agent's account is out of usage", "retryable": False},
    "clone": {"code": "cloud.clone_failed", "details": {"surface": "repo_did_not_clone"},
              "message": "The repository did not clone: git clone answered 'Repository not found'",
              "retryable": False},
    "move": {"code": "acpmux.failed", "details": {},
             "message": "This chat was not moved to the Cloud: there is no Cloud machine to run it on.",
             "retryable": False},
}

FAKE = r'''#!/usr/bin/env python3
import json, os, sys
answers = json.loads(os.environ["FAKE_ANSWERS"])
kind = os.environ.get("CMUX_CLOUD_FAULT") or os.environ["FAKE_KIND"]
print(json.dumps({"progress": "cloud list-machines"}), file=sys.stderr)
if os.environ.get("FAKE_WRAPPED"):
    print(json.dumps({"error": answers[kind]}))
else:
    print(json.dumps(answers[kind]), file=sys.stderr)
sys.exit(1)
'''


class StartFailureCause(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.TemporaryDirectory()
        self.cli = str(Path(self.dir.name) / "cmux")
        Path(self.cli).write_text(FAKE.replace("/usr/bin/env python3", sys.executable, 1))
        os.chmod(self.cli, os.stat(self.cli).st_mode | stat.S_IEXEC)
        self.env = {**os.environ, "FAKE_ANSWERS": json.dumps(ANSWERS), "FAKE_KIND": "clone"}
        self.env.pop("CMUX_CLOUD_FAULT", None)
        self.out = Path(self.dir.name)

    def tearDown(self):
        self.dir.cleanup()

    def test_each_drill_carries_code_message_and_injected(self):
        for fault, want, word in proof.DRILLS:
            with self.subTest(fault=fault):
                step = proof.step_drill(self.cli, self.env, "/tmp", self.out, fault)
                self.assertEqual(step["exit"], 1)
                self.assertEqual(step["code"], want)
                self.assertTrue(step["injected"])
                self.assertIn(word, step["message"].lower())

    def test_clone_failure_carries_code_message_and_surface(self):
        err = cmv.error_of(*cmv.call(self.cli, self.env, ["cloud", "start-chat"])[1:])
        self.assertEqual(err["code"], "cloud.clone_failed")
        self.assertIn("did not clone", err["message"])
        self.assertEqual(err["details"]["surface"], "repo_did_not_clone")

    def test_move_failure_carries_its_reason(self):
        env = {**self.env, "FAKE_KIND": "move"}
        err = cmv.error_of(*cmv.call(self.cli, env, ["chat", "move"])[1:])
        self.assertEqual(err["code"], "acpmux.failed")
        self.assertIn("no Cloud machine", err["message"])

    def test_wrapped_app_error_on_stdout_still_reads(self):
        env = {**self.env, "FAKE_WRAPPED": "1", "CMUX_CLOUD_FAULT": "AgentLimit"}
        err = cmv.error_of(*cmv.call(self.cli, env, ["cloud", "start-chat"])[1:])
        self.assertEqual(err["code"], "agent.limit_reached")
        self.assertTrue(err["details"]["injected"])

    def test_no_error_reads_empty(self):
        self.assertEqual(cmv.error_of({}, "plain words\n{\"progress\": \"x\"}"), {})


if __name__ == "__main__":
    unittest.main()
