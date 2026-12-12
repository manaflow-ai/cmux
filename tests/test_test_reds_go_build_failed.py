"""A go test compile failure names its package and the compiler's lines: `PKG: build failed: ERRORS`
(test_reds.go_build_failures).

cmuxterm-hq#52519 at 78cc5e14, 2026-12-09: 'go test cmd/worker and the controller deploy gate as nobody (Linux)' (run
48314665884) printed `FAIL\tcmuxterm-hq/build-fleet/cmd/controller [build failed]`, and about 2000 lines later the
build output, `# PKG [PKG.test]` and two `##[error]cmd/controller/declared_exclusions...go:L:C: undefined:
clientbundle.AgentHosts` lines. Main failed the same way (hq#52350 left agent_hosts.go out of the gate's export). The
package line named no test, so the head was refused "its log reports more failing tests than it names". The lines
below are that log's shape, cut to what the parser reads."""
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts" / "ci"))
import test_reds  # noqa: E402

PKG = "cmuxterm-hq/build-fleet/cmd/controller"
ERRORS = ["cmd/controller/declared_exclusions.go:53:30: undefined: clientbundle.AgentHosts",
          "cmd/controller/declared_exclusions_test.go:215:30: undefined: clientbundle.AgentHosts"]


def build_failed(errors=ERRORS, prefix="##[error]") -> list[str]:
    return ["ok  \tcmuxterm-hq/build-fleet\t0.665s",
            f"FAIL\t{PKG} [build failed]",
            "2026/12/09 13:39:45 artifact c1b808e1c591 already exists in the artifact store; skipping upload",
            "--- FAIL: TestASourceDownloadFromAStandbyFollowsItToTheLeader (0.01s)",
            "FAIL",
            "FAIL\tcmuxterm-hq/build-fleet/cmd/worker\t83.552s",
            "",
            f"# {PKG} [{PKG}.test]",
            *(prefix + line for line in errors),
            "FAIL"]


NAME = f"{PKG}: build failed: {'; '.join(ERRORS)}"


class GoBuildFailureIsNamed(unittest.TestCase):
    def test_the_package_is_named_by_its_compiler_lines_and_nothing_is_unnamed(self):
        unnamed: list = []
        counted = test_reds.failed_tests(build_failed(), unnamed)
        self.assertEqual(counted, {NAME: 1, "TestASourceDownloadFromAStandbyFollowsItToTheLeader": 1})
        self.assertEqual(unnamed, [])
        self.assertIn(NAME, test_reds.failed_names(build_failed()))

    def test_plain_compiler_lines_read_the_same_as_annotated_ones(self):
        self.assertEqual(test_reds.failed_tests(build_failed(prefix="")), test_reds.failed_tests(build_failed()))

    def test_another_compiler_line_is_another_failure(self):
        other = test_reds.failed_tests(build_failed([ERRORS[0].replace(":53:30:", ":54:30:"), ERRORS[1]]))
        self.assertNotIn(NAME, other)
        self.assertNotEqual(other, test_reds.failed_tests(build_failed()))
        fewer = test_reds.failed_tests(build_failed(ERRORS[:1]))
        self.assertNotIn(NAME, fewer)

    def test_a_build_failure_with_no_compiler_line_is_still_unnamed(self):
        lines = [f"FAIL\t{PKG} [build failed]", "FAIL"]
        unnamed: list = []
        self.assertEqual(test_reds.failed_tests(lines, unnamed), {})
        self.assertEqual(unnamed, [f"FAIL\t{PKG} [build failed]"])

    def test_another_package_s_compiler_lines_do_not_name_it(self):
        lines = ["# other/pkg [other/pkg.test]", *ERRORS, f"FAIL\t{PKG} [build failed]"]
        unnamed: list = []
        self.assertEqual(test_reds.failed_tests(lines, unnamed), {})
        self.assertEqual(unnamed, [f"FAIL\t{PKG} [build failed]"])


if __name__ == "__main__":
    unittest.main()
