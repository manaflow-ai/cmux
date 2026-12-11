"""A go test deadline panic names its package: `PKG: test timed out after BOUND` (test_reds.go_timeouts).

cmuxterm-hq#52075 at 7dc1612c, 2026-12-09: 'go vet + go test' (run 48260370131) ended `FAIL\tcmuxterm-hq/build-fleet/
cmd/controller\t720.288s` after `panic: test timed out after 12m0s`, running TestTheReviewedIndexFetch...; main's run
48262042137 timed out the same package after the same bound, running TestQueueFallback.... The package line named no
test, so the head was refused "its log reports more failing tests than it names" and the land stopped own_red on a red
main shares. The lines below are those logs' shape, cut to what the parser reads."""
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts" / "ci"))
import test_reds  # noqa: E402

PKG = "cmuxterm-hq/build-fleet/cmd/controller"


def timed_out(running: str, seconds: str = "720.288s") -> list[str]:
    return ["ok  \tcmuxterm-hq/build-fleet/internal/history\t217.320s",
            "panic: test timed out after 12m0s",
            "\trunning tests:",
            f"\t\t{running} (0s)",
            "",
            "goroutine 6318 [running]:",
            "testing.(*M).startAlarm.func1()",
            "\t/opt/hostedtoolcache/go/1.27.3/x64/src/testing/testing.go:2961 +0x34a",
            f"FAIL\t{PKG}\t{seconds}",
            "--- FAIL: TestEmbeddedCopiesMatchTheFleetScripts (0.00s)",
            "FAIL",
            "FAIL\tcmuxterm-hq/build-fleet/internal/hostbin\t0.009s",
            "FAIL"]


HEAD = timed_out("TestTheReviewedIndexFetchSendsTheReadTokenAndFallsBackWithout")
BASE = timed_out("TestQueueFallbackReturnLeavesOtherMacJobsAlone", "720.199s")
NAME = f"{PKG}: test timed out after 12m0s"


class GoTimeoutIsNamed(unittest.TestCase):
    def test_the_timed_out_package_is_named_and_nothing_is_unnamed(self):
        unnamed: list = []
        counted = test_reds.failed_tests(HEAD, unnamed)
        self.assertEqual(counted, {NAME: 1, "TestEmbeddedCopiesMatchTheFleetScripts": 1})
        self.assertEqual(unnamed, [])
        self.assertIn(NAME, test_reds.failed_names(HEAD))

    def test_head_and_base_running_different_tests_fail_the_same_way(self):
        self.assertEqual(test_reds.failed_tests(HEAD), test_reds.failed_tests(BASE))

    def test_another_bound_or_package_is_another_failure(self):
        other = [line.replace("12m0s", "10m0s") for line in HEAD]
        self.assertNotIn(NAME, test_reds.failed_tests(other))
        self.assertIn(f"{PKG}: test timed out after 10m0s", test_reds.failed_tests(other))

    def test_a_package_line_with_no_test_and_no_timeout_is_still_unnamed(self):
        lines = ["panic: runtime error: index out of range", f"FAIL\t{PKG}\t3.000s", "FAIL"]
        unnamed: list = []
        self.assertEqual(test_reds.failed_tests(lines, unnamed), {})
        self.assertEqual(unnamed, [f"FAIL\t{PKG}\t3.000s"])

    def test_a_timeout_does_not_carry_past_a_passing_package(self):
        lines = ["panic: test timed out after 12m0s", "ok  \tother/pkg\t1.0s", f"FAIL\t{PKG}\t3.000s"]
        unnamed: list = []
        self.assertEqual(test_reds.failed_tests(lines, unnamed), {})
        self.assertEqual(unnamed, [f"FAIL\t{PKG}\t3.000s"])


if __name__ == "__main__":
    unittest.main()
