"""A test's per-run clock-stamped name is the same failure on head and base (test_reds._clock_twins).

cmux#81235 at 5be5258f, 2026-12-12: 'rails' (run 49000793686) failed seven db-release.test.ts tests, the base's
seven (run 48983774119) with the same assertions, but one expected text names a role the test makes unique per run
(`rr${Date.now().toString(36)}...`, release/test/helpers.ts uniquePrefix): rrmxkq88xp2bj9_owner_g on the head,
rrmxkhtc1z4i5u_owner_g on the base. The land was refused "1 test(s) fail differently". The lines below are those
logs' shape, cut to what the parser reads; the runner temp roots differ too, as they did."""
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts" / "ci"))
import test_reds  # noqa: E402

G = "design B, D, F, G (third review) > G a production rehearsal whose copy login is not the owner fails"
P38 = ("rails-hardening-1: owner checks, bootstrap and the environment (P3) > P3-8 a pending CREATE SCHEMA is no "
       "bootstrap when the schema already exists")


def bun_log(role: str, root: str, last_header: str, p38: str = "CREATE on the database") -> str:
    received = ("production refuses code injected into the runtime: the runtime was started with "
                f"--preload={root}/_temp/api-call-log/js/fetch_hook.cjs")
    lines = ["bun test v1.3.4 (b2e5f6c1)", "", "test/db-release.test.ts:",
             "error: expect(received).toContain(expected)", "",
             f'Expected to contain: "runs as {role}_owner_g, not the owner"', f'Received: "{received}"', "",
             f"      at <anonymous> ({root}/cmux/cmux/scripts/cmux-next/release/test/db-release.test.ts:561:33)", "",
             f"(fail) {G} [1078.47ms]",
             "error: expect(received).toContain(expected)", "",
             f'Expected to contain: "{p38}"', f'Received: "{received}"', "",
             f"      at <anonymous> ({root}/cmux/cmux/scripts/cmux-next/release/test/db-release.test.ts:585:29)", "",
             f"(fail) {P38} [1232.51ms]", "",
             f"{last_header}:", "(pass) route selection > every source glob matches at least one file [58.67ms]", "",
             "2 tests failed:", f"(fail) {G} [1078.47ms]", f"(fail) {P38} [1232.51ms]", "",
             " 488 pass", " 2 fail", " 1331 expect() calls", "Ran 490 tests across 20 files. [48.74s]",
             "##[error]Process completed with exit code 1."]
    return "\n".join(lines) + "\n"


HEAD = bun_log("rrmxkq88xp2bj9", "/home/runner/work", "test/worker-release.test.ts")
BASE = bun_log("rrmxkhtc1z4i5u", "/home/runner/_work", "test/strict.test.ts")


class RunClockIds(unittest.TestCase):
    def test_the_same_tests_with_another_run_stamp_are_the_base_red(self):
        verdict = test_reds.classify(HEAD, BASE, "rails", "feat-cmux-next run 48983774119")
        self.assertIsNotNone(verdict)
        self.assertFalse(verdict.own, verdict.reasons)
        self.assertEqual({f"test/db-release.test.ts > {G}", f"test/db-release.test.ts > {P38}"},
                         set(verdict.shared))

    def test_the_recap_under_another_file_header_names_the_same_tests(self):
        self.assertEqual(test_reds.read(HEAD).failed, test_reds.read(BASE).failed)

    def test_another_expectation_still_fails_differently(self):
        other = bun_log("rrmxkq88xp2bj9", "/home/runner/work", "test/worker-release.test.ts",
                        p38="USAGE on the schema")
        verdict = test_reds.classify(other, BASE, "rails", "feat-cmux-next run 48983774119")
        self.assertTrue(verdict.own)
        self.assertIn("1 test(s) fail differently", " ".join(verdict.reasons))

    def test_only_a_clock_stamp_pair_is_masked(self):
        same = test_reds.same_error
        self.assertTrue(same('runs as rrmxkq88xp2bj9_owner_g', 'runs as rrmxkhtc1z4i5u_owner_g'))
        # a hex id, a count, another word, another length: still two errors
        self.assertFalse(same("missing artifact deadbeef12", "missing artifact abcdef1234"))
        self.assertFalse(same("rrmxkq88xp2bj9 had 3 rows", "rrmxkhtc1z4i5u had 4 rows"))
        self.assertFalse(same("runs as rrmxkq88xp2bj9_owner_g", "runs as rrmxkhtc1z4i5u_admin_g"))
        self.assertFalse(same("runs as rrmxkq88xp2bj9_owner_g", "runs as rrmxkhtc1z4i5_owner_g"))
        # a different prefix before the stamp, or two stamps years apart, are not one name
        self.assertFalse(same("runs as rrmxkq88xp2bj9", "runs as qqmxkhtc1z4i5u"))
        self.assertFalse(same("id mxkq88xp", "id kxkq88xp"))
        self.assertFalse(same("", ""))


if __name__ == "__main__":
    unittest.main()
