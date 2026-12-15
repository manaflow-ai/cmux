#!/usr/bin/env python3
"""The CLA policy guard's comment-write-quota successor pin.

CLA Assistant went red on PRs whose every author had signed: action 3b78ca2
read the verdict fine, then GITHUB_TOKEN's spent budget refused the status
comment past its 420 s wait and the action failed the check ("Error occured
when creating a pull request comment", cmux#83928 run 49433094347). Action
699ae41 (manaflow-ai/cla-github-action#29) keeps the verdict from reads: an
all-signed PR whose comment write is rate-limited passes with a warning, an
unsigned PR still fails, any other write failure still fails.

cla.yml is reviewed by its exact bytes, so the guard must admit main's
cla.yml (lanes-bot allowlist, 06d79e3a) moving to the same bytes with only the
action pin changed to 699ae41. #78550 pinned that move from an older cla.yml
(ad54e909) that main has since left, so the bump could not land. This test
shows the pin admits exactly that transition and nothing next to it, and that
the target digest is main's cla.yml with only the pin swapped (the bytes part
2 lands), so the signer set and allowlist cannot move with it.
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
OLD_ACTION = "manaflow-ai/cla-github-action@3b78ca23b6d5da6243e24b0b57baf5dca6ad9085"
NEW_ACTION = "manaflow-ai/cla-github-action@699ae41df2aa47a9780c4e05b31bf3305b70a726"
FROM = "06d79e3aaa7c3eef2b76af46b02a9c6709fa4a60f662c1433f01a2bfcb2b94cb"
TO = "619206ec3eb416257e647cd8c31933454d63b80ed512de31b23d5b6f9c03b9fb"
OTHER = "0" * 64
OTHER_ACTION = "manaflow-ai/cla-github-action@" + "1" * 40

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


def case(frm: str, to: str, ref: str = OLD_ACTION, cand: str = NEW_ACTION) -> dict:
    return {"base_ref": ref, "candidate_ref": cand, "from": frm, "to": to}


@unittest.skipUnless(shutil.which("ruby"), "ruby is required for the guard validator")
class CommentQuotaSuccessorPinTests(unittest.TestCase):
    def verdicts(self, cases: list[dict]) -> list:
        proc = subprocess.run(
            ["ruby", "-e", RUBY_DRIVER, str(VALIDATOR), json.dumps(cases)],
            capture_output=True, text=True, timeout=120, check=False,
        )
        self.assertEqual(proc.returncode, 0, proc.stderr)
        return json.loads(proc.stdout.strip().splitlines()[-1])

    def test_pin_admits_main_cla_yml_moving_to_the_comment_quota_action(self) -> None:
        self.assertIs(self.verdicts([case(FROM, TO)])[0], True)

    def test_pin_admits_nothing_next_to_it(self) -> None:
        got = self.verdicts([
            case(TO, FROM, ref=NEW_ACTION, cand=OLD_ACTION),  # back to the red action
            case(FROM, OTHER),                                # other bytes, e.g. a changed allowlist
            case(OTHER, TO),                                  # same target from another base
            case(FROM, TO, cand=OTHER_ACTION),                # another action revision
        ])
        for verdict in got:
            self.assertIsInstance(verdict, str, got)
            self.assertTrue(verdict.startswith("refused: "), verdict)

    def test_target_is_main_cla_yml_with_only_the_action_pin_swapped(self) -> None:
        raw = CLA_YML.read_bytes()
        digest = hashlib.sha256(raw).hexdigest()
        if digest == TO:
            self.assertIn(NEW_ACTION.encode(), raw)
            return
        if digest != FROM:
            self.skipTest(f"cla.yml moved past this successor ({digest[:8]}); a newer pin covers it")
        self.assertEqual(raw.count(OLD_ACTION.encode()), 1)
        target = raw.replace(OLD_ACTION.encode(), NEW_ACTION.encode())
        self.assertEqual(hashlib.sha256(target).hexdigest(), TO)


if __name__ == "__main__":
    unittest.main()
