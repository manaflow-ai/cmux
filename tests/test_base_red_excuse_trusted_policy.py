"""base_red_excuse excuses Web complexity's refusal of a trusted policy file when the PR is that policy update alone
(trusted_policy_verdict). cmux#74407 (2026-12-10) changed .github/workflows/web-complexity-trusted.yml; the gate, run
from the base, refused it before scanning (`complexity gate: ... is a trusted policy file and must be changed in a
separate reviewed update`), a red on every head of such a PR and never on a base push, so the classifier could not
answer and the land stopped red_not_excused. The log lines are that job's (148788674064, run 48439950280)."""
import sys
import unittest
import unittest.mock
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts" / "ci"))
import base_red_excuse as bre  # noqa: E402

POLICY = ".github/workflows/web-complexity-trusted.yml"
LOG = "\n".join([
    "2026-12-10T00:29:05.9185700Z Web complexity: selected 1272 production file(s) for conservative full scan.",
    f"2026-12-10T00:29:06.4057100Z complexity gate: {POLICY} is a trusted policy file and must be changed in a "
    "separate reviewed update",
    "2026-12-10T00:29:06.4311256Z ##[error]Process completed with exit code 2.",
])
JOB = bre.WEB_COMPLEXITY_JOB
SHA = "036ce6636941e06f62c5a4f653ed6b92f857835a"


def verdict(changed):
    with unittest.mock.patch.object(bre, "pr_paths", return_value=(74407, changed)):
        return bre.trusted_policy_verdict("manaflow-ai/cmux", "main", SHA, JOB, POLICY, None, {})


class TrustedPolicyRefusal(unittest.TestCase):
    def test_reads_the_74407_refusal(self):
        self.assertEqual(bre.trusted_policy_refusal(LOG), POLICY)

    def test_another_gate_line_is_no_policy_refusal(self):
        self.assertIsNone(bre.trusted_policy_refusal(LOG + "\ncomplexity gate: 2 new findings exceed complexity 20"))
        self.assertIsNone(bre.trusted_policy_refusal(
            f"complexity gate: {POLICY} must remain present and unchanged in a pull request"))
        self.assertIsNone(bre.trusted_policy_refusal("complexity gate: 3 new findings exceed complexity 20"))

    def test_policy_only_pr_is_excused(self):
        said = verdict([POLICY, "tests/test_web_complexity_trusted_workflow.py"])
        self.assertTrue(said.startswith(f"excused '{JOB}': "), said)

    def test_web_change_beside_the_policy_is_refused(self):
        with self.assertRaises(bre.Refused) as caught:
            verdict([POLICY, "web/app/page.tsx"])
        self.assertIn("web/app/page.tsx", str(caught.exception))

    def test_policy_the_pr_does_not_change_is_refused(self):
        with self.assertRaises(bre.Refused):
            verdict(["tests/test_web_complexity_trusted_workflow.py"])

    def test_no_pr_is_refused(self):
        with unittest.mock.patch.object(bre, "pr_paths", side_effect=bre.Refused("no open PR")):
            with self.assertRaises(bre.Refused):
                bre.trusted_policy_verdict("manaflow-ai/cmux", "main", SHA, JOB, POLICY, None, {})

    def test_read_head_judges_it_before_any_base_read(self):
        source = Path(bre.__file__).read_text()
        body = source[source.index("def read_head("):source.index("    view = failed_view(job, head_log")]
        self.assertIn("trusted_policy_verdict(repo, base, sha, name, policy, github, run_reads)", body)


if __name__ == "__main__":
    unittest.main()
