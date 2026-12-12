"""base_red_excuse refuses a red whose failed step names a file the change edits, whatever the base prints
(own_file_finding). hq#51480, 2026-12-08: "Fleet rule lints" failed `18-cmux_names_lint` on the PR's own
build-fleet/fleet_client.py and on three files main was already red on. Its error line,
`18-cmux_names_lint failed (exit 1)`, read the same as main's, so the red was excused as main's (`fails the same way`),
the PR merged at 22:36Z and main's Agent launch lint went red: the third such red in two days, after #50481.

The fixture is that job's own log (job 147857238796, run 48173257310) and its jobs-API record, as the classifier read
them."""
import json
import sys
import unittest
import unittest.mock
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts" / "ci"))
import base_red_excuse as bre  # noqa: E402

LOG = (Path(__file__).resolve().parent / "fixtures" / "fleet_rule_lints_red_51480.log").read_text()
OWN = "build-fleet/fleet_client.py"
MAIN_RED = ["docs/handbook/network-transfer-stalls-the-whole-job.md",
            "docs/handbook/proxy-accepts-connect-never-answers.md", "tools/fleet-reconcilers/test_ci_ledger.py"]
JOB = "Fleet rule lints"
# The job as the jobs API listed it and workflow_step_names' answer for it (its HEADERS too), as the classifier read them.
FRAME = json.loads((Path(__file__).resolve().parent / "fixtures" / "fleet_rule_lints_red_51480.json").read_text())


def placed():
    """The fixture's FailedView, as read_head reads it."""
    names = bre.StepNames({int(n): named for n, named in FRAME["step_names"].items()})
    names.headers = {int(n): tuple(header) for n, header in FRAME["headers"].items()}
    names.gates = {}
    view = bre.failed_view(FRAME["job"], LOG, step_names=names, base=False)
    assert view is not bre.UNPLACED, "the fixture no longer places"
    return view


class FindingInAChangedFile(unittest.TestCase):
    def test_the_51480_log_names_exactly_the_lints_four_files(self):
        # The handbook lint's indented "reported, not refused" list and every unit that exited 0 name no finding.
        self.assertEqual(sorted(bre.own_file_findings(LOG)), sorted([OWN, *MAIN_RED]))

    def finding(self, changed):
        view = placed()
        with unittest.mock.patch.object(bre, "pr_paths", lambda *args: (51480, list(changed))):
            return bre.own_file_finding("manaflow-ai/cmuxterm-hq", "main", "a" * 40, JOB, view, None, {})

    def test_the_51480_shape_is_the_prs_own(self):
        said = self.finding([OWN, "build-fleet/fleet_client_test.py"])
        self.assertIn(f"#51480 changes {OWN}, which its failed step names", said)
        self.assertIn("a finding in a changed file is never a base red", said)

    def test_the_same_red_on_files_the_pr_does_not_change_stays_comparable(self):
        self.assertIsNone(self.finding(["build-fleet/other.py"]))
        # A file only a passing unit or an indented report names is not a finding either.
        self.assertIsNone(self.finding(["docs/handbook/a-gui-step-before-the-app-published-its-ui.md",
                                        "tools/gh_auth_token_lint.py"]))

    def test_no_pr_to_read_leaves_the_verdict_to_the_comparison(self):
        def refused(*args):
            raise bre.Refused("no PR into main has head aaaa")
        with unittest.mock.patch.object(bre, "pr_paths", refused):
            self.assertIsNone(bre.own_file_finding("manaflow-ai/cmuxterm-hq", "main", "a" * 40, JOB,
                                                   placed(), None, {}))

    def test_finding_shapes(self):
        found = bre.own_file_findings("\n".join([
            "a/b.py:12:5: error: x", "##[error]c/d.rs:3: bad", "e.md: 1 refs", "plain words: no path",
            "g.swift:4:1: warning: unused", "  h.md: indented report", "##[group]ok (exit 0)", "f.py: fine",
            "##[endgroup]"]))
        self.assertEqual(sorted(found), ["a/b.py", "c/d.rs", "e.md"])

    def test_read_head_refuses_it(self):
        # Wired before any base comparison: read_head raises it for a placed head.
        source = Path(bre.__file__).read_text()
        body = source[source.index("def read_head("):source.index("    def per_test(workflow_info")]
        self.assertIn("own_file_finding(repo, base, sha, name, view, github, run_reads)", body)


if __name__ == "__main__":
    unittest.main()
