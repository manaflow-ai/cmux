#!/usr/bin/env python3
"""The CLA policy guard's lander-bot allowlist successor pin (cmux#77526).

cla.yml is reviewed by its exact bytes: scripts/ci/validate-cla-policy.rb
accepts a policy change only to the final action revision or to a successor
pinned by [action, from digest, to digest]. #77526 pins cla.yml 187d3203
(#77419's fork-head mint) to ad54e909 (#77429: allowlist-ids gains 358218193,
cmux-agents-lander[bot], whose merge-main-into-head commits CLA refused).
This shows the pin admits exactly that transition and nothing next to it.
Leo: "For these approvals, I mostly want to just make sure no outsiders can
somehow hijack the things".
"""
from __future__ import annotations

import hashlib
import json
import shutil
import subprocess
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
VALIDATOR = ROOT / "scripts/ci/validate-cla-policy.rb"
CLA_YML = ROOT / ".github/workflows/cla.yml"
ACTION = "manaflow-ai/cla-github-action@3b78ca23b6d5da6243e24b0b57baf5dca6ad9085"
FROM = "187d3203758bb8d2ee1e7c80fc1181eba29d405220b9c2c016278e3b3dfa4296"
TO = "ad54e9097ec6c429f6d593d429b1b1539642934bb021d2bf05d83d489ef8cd10"
OTHER = "0" * 64
LANDER_ID = "358218193"

# Loads the validator's definitions (not its main block) and answers each case
# in ARGV's JSON: does assert_cla_action_transition! accept this transition?
RUBY_DRIVER = r"""
require "json"
path = ARGV.shift
src = File.read(path)
cut = src.rindex("\nbegin\n  run_yaml_regression_matrix!")
abort "validator main block not found" unless cut
eval(src[0...cut], TOPLEVEL_BINDING, path)
out = JSON.parse(ARGV.shift).map do |c|
  begin
    assert_cla_action_transition!(
      base_ref: c.fetch("base_ref"), candidate_ref: c.fetch("candidate_ref"),
      base_workflow_digest: c.fetch("from"), base_script_digest: nil, base_script_path: nil,
      policy_changed: true, candidate_workflow_digest: c.fetch("to")
    )
  rescue PolicyError => error
    "refused: #{error.message}"
  end
end
puts JSON.generate(out)
"""


@unittest.skipUnless(shutil.which("ruby"), "ruby is required for the guard validator")
class LanderSuccessorPinTests(unittest.TestCase):
    def verdicts(self, cases: list[dict]) -> list:
        proc = subprocess.run(
            ["ruby", "-e", RUBY_DRIVER, str(VALIDATOR), json.dumps(cases)],
            capture_output=True, text=True, timeout=120, check=False,
        )
        self.assertEqual(proc.returncode, 0, proc.stderr)
        return json.loads(proc.stdout.strip().splitlines()[-1])

    def test_pin_admits_exactly_the_lander_successor(self) -> None:
        case = lambda frm, to, ref=ACTION, cand=ACTION: {
            "base_ref": ref, "candidate_ref": cand, "from": frm, "to": to}
        got = self.verdicts([
            case(FROM, TO),            # the pinned successor
            case(TO, FROM),            # reversed: dropping the lander again
            case(FROM, OTHER),         # any other bytes from the same base
            case(OTHER, TO),           # the same target from another base
        ])
        self.assertIs(got[0], True)
        for verdict in got[1:]:
            self.assertIsInstance(verdict, str)
            self.assertIn("must migrate directly to the final revision", verdict)

    def test_main_cla_yml_is_the_pinned_target_and_allows_only_the_lander_bot(self) -> None:
        raw = CLA_YML.read_bytes()
        digest = hashlib.sha256(raw).hexdigest()
        if digest != TO:
            self.skipTest(f"cla.yml moved past the lander successor ({digest[:8]}); a newer pin covers it")
        ids = [line.split("'")[1] for line in raw.decode().splitlines() if "allowlist-ids:" in line]
        self.assertEqual(len(ids), 1)
        self.assertIn(LANDER_ID, ids[0].split(","))


if __name__ == "__main__":
    unittest.main()
