#!/usr/bin/env python3
"""No runs-on waits on one machine through a variable's value (scripts/ci/runs_on_values.py).

Leo, 2026-10-24: "a CI test fails on a runs-on that can resolve to a single-host
label with no fallback". tests/test_ci_runs_on_fallback.py reads workflow text,
so `vars.CI_IOS_INTERNAL_RUNNER || vars.MACOS_RUNNER_26 || 'blacksmith-6vcpu-macos-26'`
passed while the variable named one mini's runner: a set variable never falls
through. This runs the value check on this tree with the runner-name variables
taken as one machine, and keeps the scheduled live check's inputs complete.
"""

from __future__ import annotations

import re
import sys
import tempfile
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))

import runs_on_values as check  # noqa: E402

WORKFLOWS = ROOT / ".github" / "workflows"
ONE = "glaeda-runner-mini-ios-internal"


def values(**extra: str) -> dict[str, str]:
    return {name: ONE for name in check.RUNNER_NAME_VARIABLES} | extra


class Expressions(unittest.TestCase):
    def bad(self, expression: str, **extra: str) -> list[str]:
        return check.unguarded(expression, values(**extra))

    def test_a_bare_single_host_variable_fails_whatever_follows(self) -> None:
        # The 2026-10-27 archive: a set variable never reaches the later alternatives.
        self.assertEqual(self.bad("github.repository_owner != 'manaflow-ai' && 'macos-26' || "
                                  "vars.CI_IOS_INTERNAL_RUNNER || vars.MACOS_RUNNER_26 || 'blacksmith-6vcpu-macos-26'"),
                         ["CI_IOS_INTERNAL_RUNNER"])
        self.assertEqual(self.bad("vars.CI_IOS_INTERNAL_RUNNER || 'macos-26'"), ["CI_IOS_INTERNAL_RUNNER"])
        # A condition that is not a live pick still waits on the machine whenever it holds.
        self.assertEqual(self.bad("github.run_attempt == 1 && vars.CI_IOS_INTERNAL_RUNNER || 'x'"),
                         ["CI_IOS_INTERNAL_RUNNER"])

    def test_a_bracketed_variable_read_is_checked_too(self) -> None:
        # GitHub reads vars['X'] as well as vars.X; the check must not skip the bracket form.
        self.assertEqual(self.bad("vars['CI_IOS_INTERNAL_RUNNER'] || 'macos-26'"), ["CI_IOS_INTERNAL_RUNNER"])
        # The expression grammar allows whitespace between tokens, so spaced spellings are reads too.
        self.assertEqual(self.bad("vars ['CI_IOS_INTERNAL_RUNNER'] || 'macos-26'"), ["CI_IOS_INTERNAL_RUNNER"])
        self.assertEqual(self.bad("vars[ \"CI_IOS_INTERNAL_RUNNER\" ] || 'macos-26'"), ["CI_IOS_INTERNAL_RUNNER"])
        # A bracket key is read whole: names allow no hyphen, so 'X-FALLBACK' reads no variable, not X.
        self.assertEqual(self.bad("vars['CI_IOS_INTERNAL_RUNNER-FALLBACK'] || 'macos-26'"), [])

    def test_a_read_in_any_case_meets_the_value_in_any_case(self) -> None:
        # Lowercase and mixed-case reads, and a value passed under a lowercase key, are the same variable.
        for read in ("vars['ci_ios_internal_runner']", "vars.Ci_Ios_Internal_Runner"):
            with self.subTest(read=read):
                self.assertEqual(self.bad(f"{read} || 'macos-26'"), ["CI_IOS_INTERNAL_RUNNER"])
        with self.subTest(key="ci_ios_internal_runner"):
            self.assertEqual(check.unguarded("vars.CI_IOS_INTERNAL_RUNNER || 'x'", {"ci_ios_internal_runner": ONE}),
                             ["CI_IOS_INTERNAL_RUNNER"])

    def test_read_variables_names_a_variable_in_one_case(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            Path(tmp, "w.yml").write_text("jobs:\n  a:\n    runs-on: ${{ vars['new_one'] || 'x' }}\n"
                                          "  b:\n    runs-on: ${{ vars.New_One || vars.ci_ios_internal_runner }}\n",
                                          encoding="utf-8")
            self.assertEqual(check.read_variables([("b", Path(tmp))]), {"NEW_ONE", "CI_IOS_INTERNAL_RUNNER"})
            found = check.problems([("b", Path(tmp))], values(NEW_ONE=""))
        self.assertEqual(len(found), 1, found)
        self.assertIn("b:w.yml b: runs-on reads vars.CI_IOS_INTERNAL_RUNNER=", found[0])

    def test_a_vars_property_of_another_value_reads_no_variable(self) -> None:
        # Only the vars context names a repository variable; `.vars` after another value is that value's property.
        nested = "fromJSON('{\"vars\":{\"CI_IOS_INTERNAL_RUNNER\":\"ubuntu-latest\"}}')"
        self.assertEqual(self.bad(f"{nested}.vars['CI_IOS_INTERNAL_RUNNER'] || 'macos-26'"), [])
        self.assertEqual(self.bad(f"{nested} . vars.CI_IOS_INTERNAL_RUNNER || 'macos-26'"), [])
        with tempfile.TemporaryDirectory() as tmp:
            Path(tmp, "w.yml").write_text("jobs:\n  a:\n    runs-on: ${{ " + nested + ".vars.NEW_ONE || 'x' }}\n",
                                          encoding="utf-8")
            self.assertEqual(check.read_variables([("b", Path(tmp))]), set())

    def test_a_pool_value_passes(self) -> None:
        self.assertEqual(self.bad("vars.LINUX_RUNNER || 'blacksmith-4vcpu-ubuntu-2404'",
                                  LINUX_RUNNER="blacksmith-4vcpu-ubuntu-2404"), [])
        self.assertEqual(self.bad("vars.CI_SIDE_LANE_RUNNER", CI_SIDE_LANE_RUNNER="glaeda-side-std-xcode-26.6"), [])
        self.assertEqual(check.unguarded("vars.CI_IOS_INTERNAL_RUNNER || 'x'", {"CI_IOS_INTERNAL_RUNNER": ""}), [])

    def test_a_live_pick_with_a_later_label_passes(self) -> None:
        # main's nightly build-nightly-app.
        self.assertEqual(self.bad(
            "github.repository_owner != 'manaflow-ai' && 'macos-26' || github.run_attempt == 1 && "
            "vars.CI_SEED_TRUSTED_POOL != '' && vars.CI_NIGHTLY_TRUSTED_RUNNER != '' && "
            "needs.pick-nightly-app-runner.outputs.trusted != 'false' && "
            "fromJSON(format('[\"{0}\", \"{1}\"]', vars.CI_SEED_TRUSTED_POOL, vars.CI_NIGHTLY_TRUSTED_RUNNER)) || "
            "needs.pick-nightly-app-runner.outputs.cloud || 'blacksmith-12vcpu-macos-26'"), [])
        # A pick with nothing that always names a runner after it is no fallback.
        self.assertEqual(self.bad("needs.p.outputs.ok == 'true' && vars.CI_IOS_INTERNAL_RUNNER || vars.MACOS_RUNNER_26"),
                         ["CI_IOS_INTERNAL_RUNNER"])
        # A pick in another alternative guards nothing; a variable used only as a condition is no label.
        self.assertEqual(self.bad("needs.p.outputs.label || vars.CI_IOS_INTERNAL_RUNNER || 'x'"),
                         ["CI_IOS_INTERNAL_RUNNER"])
        self.assertEqual(self.bad("vars.CI_IOS_INTERNAL_RUNNER != '' && 'blacksmith-6vcpu-macos-26' || 'x'"), [])
        # Only a positive test of the output, as its own term, is a pick (review round 1).
        for guard in ("!needs.p.outputs.ok", "(needs.p.outputs.ok || 'x')", "!(needs.p.outputs.ok)",
                      "contains('needs.p.outputs.ok', 'x')", "needs.p.outputs.ok != '' || true",
                      "fromJSON(needs.p.outputs.list)[0]"):
            self.assertEqual(self.bad(f"{guard} && vars.CI_IOS_INTERNAL_RUNNER || 'pool'"),
                             ["CI_IOS_INTERNAL_RUNNER"], guard)
        for guard in ("needs.p.outputs.ok", "needs.p.outputs.trusted != 'false'", "needs.p.outputs.dedicated != ''",
                      "needs.p.outputs.attempt == format('{0}', github.run_attempt)"):
            self.assertEqual(self.bad(f"{guard} && vars.CI_IOS_INTERNAL_RUNNER || 'pool'"), [], guard)
        # Nested: the group's own literal is the fallback.
        self.assertEqual(self.bad("a && (needs.p.outputs.ok && vars.CI_IOS_INTERNAL_RUNNER || 'x')"), [])

    def test_single_host_values(self) -> None:
        for value in ("glaeda-runner-cmux15-glaeda", "GLAEDA-RUNNER-cmux7s-mac-mini-nightly-next", "cmux22",
                      "cmuxs-mac-mini-6", " glaeda-runner-x "):
            self.assertTrue(check.single_host(value), value)
        # The plain twin of a runner name label (cmux#85861).
        self.assertTrue(check.single_host("cmux-runner-test-host-1-trusted-main"))
        for value in ("", "glaeda-trusted-next-nightly", "glaeda-std-xcode-26.6", "blacksmith-6vcpu-macos-26",
                      "1", '{"probe": ""}', "glaeda-ios-internal-next-pool"):
            self.assertFalse(check.single_host(value), value)


class Inputs(unittest.TestCase):
    def test_a_malformed_line_is_named_by_number_not_text(self) -> None:
        with self.assertRaises(ValueError) as caught:
            check.parse_values("A=1\nsecret-looking text\n")
        self.assertIn("line 2", str(caught.exception))
        self.assertNotIn("secret", str(caught.exception))
        with self.assertRaises(ValueError):
            check.parse_values("A=1\nA=2\n")

    def test_names_that_differ_only_in_case_are_a_repeat_not_an_overwrite(self) -> None:
        # A later lowercase line must not replace the real value the check would report.
        with self.assertRaises(ValueError) as caught:
            check.parse_values(f"CI_IOS_INTERNAL_RUNNER={ONE}\nci_ios_internal_runner=pool\n")
        self.assertIn("repeats", str(caught.exception))
        self.assertEqual(list(check.parse_values("ci_ios_internal_runner=pool\n").values()), ["pool"])


class ThisTree(unittest.TestCase):
    def test_no_runs_on_here_reads_a_runner_name_variable_bare(self) -> None:
        names = check.read_variables([("here", WORKFLOWS)])
        found = check.problems([("here", WORKFLOWS)], {name: "" for name in names} | values())
        self.assertEqual(found, [], "\n".join(found))

    def test_a_planted_bare_read_fails_and_an_unpassed_variable_is_named(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            Path(tmp, "w.yml").write_text("jobs:\n  a:\n    runs-on: ${{ vars.CI_IOS_INTERNAL_RUNNER || 'x' }}\n"
                                          "  b:\n    runs-on: ${{ vars.NEW_ONE || 'x' }}\n", encoding="utf-8")
            found = check.problems([("b", Path(tmp))], values())
        self.assertEqual(len(found), 2, found)
        self.assertIn("b:w.yml a: runs-on reads vars.CI_IOS_INTERNAL_RUNNER", found[0])
        self.assertIn("vars.NEW_ONE", found[1])

    def test_every_repo_variable_handed_in_names_none_missing_and_still_reads_values(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            Path(tmp, "w.yml").write_text("jobs:\n  a:\n    runs-on: ${{ vars.NEW_ONE || 'x' }}\n"
                                          "  b:\n    runs-on: ${{ vars.SET_ONE || 'x' }}\n"
                                          "  c:\n    runs-on: ${{ vars.UNSET_ONE || 'x' }}\n", encoding="utf-8")
            env = {check.RUNS_ON_VARIABLES_ENV: "LINUX_RUNNER=cmux-linux\n",
                   check.ALL_VARIABLES_ENV: '{"NEW_ONE": "cmux-linux", "SET_ONE": "glaeda-runner-one"}'}
            self.assertEqual(check.main([f"b={tmp}"], env), 1)
            with tempfile.TemporaryDirectory() as out:
                summary = Path(out, "s.md")
                check.main([f"b={tmp}"], env | {"GITHUB_STEP_SUMMARY": str(summary)})
                text = summary.read_text(encoding="utf-8")
        self.assertIn("vars.SET_ONE='glaeda-runner-one'", text)
        self.assertNotIn("does not pass", text)

    def test_a_variable_read_in_another_case_gets_its_value(self) -> None:
        # GitHub reads vars.new_one and vars.NEW_ONE as the same variable (review round 1).
        with tempfile.TemporaryDirectory() as tmp:
            Path(tmp, "w.yml").write_text("jobs:\n  a:\n    runs-on: ${{ vars.new_one || 'x' }}\n", encoding="utf-8")
            env = {check.RUNS_ON_VARIABLES_ENV: "LINUX_RUNNER=cmux-linux\n",
                   check.ALL_VARIABLES_ENV: '{"NEW_ONE": "glaeda-runner-one"}'}
            with tempfile.TemporaryDirectory() as out:
                summary = Path(out, "s.md")
                self.assertEqual(check.main([f"b={tmp}"], env | {"GITHUB_STEP_SUMMARY": str(summary)}), 1)
                text = summary.read_text(encoding="utf-8")
        self.assertIn("vars.new_one='glaeda-runner-one'", text)

    def test_without_every_variable_an_unpassed_one_is_still_named(self) -> None:
        self.assertIsNone(check.parse_all(""))
        self.assertIsNone(check.parse_all("not json"))


def live_step() -> dict | None:
    doc = yaml.load((WORKFLOWS / "ci-repo-variables.yml").read_text(encoding="utf-8"), Loader=yaml.BaseLoader)
    return next((s for s in doc["jobs"]["check"]["steps"] if s.get("id") == "runs-on-values"), None)


# The live check runs from the default branch's schedule; feat-cmux-next carries this test for ThisTree only.
@unittest.skipIf(live_step() is None, "this branch's ci-repo-variables.yml is not the scheduled one")
class Wiring(unittest.TestCase):
    def workflow(self) -> dict:
        return yaml.load((WORKFLOWS / "ci-repo-variables.yml").read_text(encoding="utf-8"), Loader=yaml.BaseLoader)

    def test_the_live_check_gets_every_runs_on_variable_by_name(self) -> None:
        step = next(s for s in self.workflow()["jobs"]["check"]["steps"] if s.get("id") == "runs-on-values")
        block = step["env"][check.RUNS_ON_VARIABLES_ENV]
        # The background lane's read carries its Blacksmith default (test_ci_self_hosted_guard.sh requires it on
        # every read); an unset value is that pool, never one machine.
        passed = re.findall(r"^([A-Za-z0-9_]+)=\$\{\{ vars\.\1(?: \|\| '[a-z0-9-]+')? \}\}$", block, re.M)
        self.assertEqual(len(passed), len(block.strip().splitlines()), "one NAME=${{ vars.NAME }} per line")
        missing = (check.read_variables([("here", WORKFLOWS)]) | set(check.RUNNER_NAME_VARIABLES)) - set(passed)
        self.assertEqual(missing, set())

    def test_no_variable_list_names_a_variable_twice(self) -> None:
        # Both checkers refuse a repeated NAME ("a variable's value spans lines"), but they run only on the
        # schedule, so a duplicated line merged on 2026-11-25 (70f31a8a) kept main's check red for two days.
        for step in self.workflow()["jobs"]["check"]["steps"]:
            for env_name, block in (step.get("env") or {}).items():
                names = re.findall(r"^\s*([A-Za-z0-9_]+)=", block, re.M) if "\n" in block else []
                repeated = sorted({n for n in names if names.count(n) > 1})
                self.assertEqual(repeated, [], f"{env_name} names a variable twice")

    def test_the_live_check_reads_the_branches_that_run_workflows(self) -> None:
        step = next(s for s in self.workflow()["jobs"]["check"]["steps"] if s.get("id") == "runs-on-values")
        branches = step["env"]["ROUTE_BRANCHES"].split()
        self.assertTrue({"main", "feat-cmux-next", "nightly-next", "rc/cnx-ios-builder"} <= set(branches), branches)
        self.assertIn("python3 scripts/ci/runs_on_values.py", step["run"])
        self.assertIn("schedule", self.workflow()["on"])

    def test_the_live_check_gets_every_repository_variable(self) -> None:
        step = next(s for s in self.workflow()["jobs"]["check"]["steps"] if s.get("id") == "runs-on-values")
        self.assertEqual(step["env"][check.ALL_VARIABLES_ENV].strip(), "${{ toJSON(vars) }}")


if __name__ == "__main__":
    unittest.main()
