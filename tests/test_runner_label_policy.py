#!/usr/bin/env python3
"""The runner label policy must stay the guard's policy, not a second copy of it.

`scripts/ci/runner_label_policy.py` reads its patterns out of
`tests/test_ci_self_hosted_guard.sh`. That read is the whole design: a private
copy would go stale the first time somebody widened the guard's allow-list, and
a stale copy reports "no drift" forever, which is worse than not running.

So the cases here are the ones that would catch the read breaking, plus the
label that motivated the module: `warp-macos-26-arm64-12x`, which the guard
rejects in a workflow file and which sat in two repository variables for three
days because nothing reads variable values.
"""

from __future__ import annotations

import os
import re
import sys
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))

from runner_label_policy import (  # noqa: E402
    GUARD_FUNCTION,
    GUARD_SCRIPT,
    PolicyUnreadable,
    _guard_function,
    _shell_local,
    drifted_runner_variables,
    forbidden_reason,
    pool_order_reason,
)


class PolicyIsReadFromTheGuard(unittest.TestCase):
    def test_the_three_patterns_are_still_declared(self) -> None:
        body = _guard_function(GUARD_SCRIPT.read_text(encoding="utf-8"))
        for name in ("fleet", "allowed", "selfhosted", "owned"):
            with self.subTest(pattern=name):
                self.assertTrue(_shell_local(body, name))

    def test_a_renamed_pattern_raises_instead_of_reporting_clean(self) -> None:
        with self.assertRaises(PolicyUnreadable):
            _shell_local("local something_else='x'\n", "fleet")

    def test_an_unreadable_guard_file_or_bad_pattern_raises_policy_unreadable(self) -> None:
        import tempfile

        import runner_label_policy

        good = GUARD_SCRIPT.read_text(encoding="utf-8")
        cases = {
            "missing": None,
            "bad regex": good.replace("local fleet='", "local fleet='(", 1),
            "not utf-8": good.encode("utf-8") + b"\xff\n",
        }
        for label, text in cases.items():
            with self.subTest(case=label), tempfile.TemporaryDirectory() as directory:
                path = Path(directory) / "guard.sh"
                if isinstance(text, bytes):
                    path.write_bytes(text)
                elif text is not None:
                    path.write_text(text, encoding="utf-8")
                with mock.patch.object(runner_label_policy, "GUARD_SCRIPT", path):
                    runner_label_policy._patterns.cache_clear()
                    try:
                        with self.assertRaises(PolicyUnreadable):
                            forbidden_reason("warp-macos-26-arm64-12x")
                    finally:
                        runner_label_policy._patterns.cache_clear()

    def test_a_missing_guard_function_raises(self) -> None:
        with self.assertRaises(PolicyUnreadable):
            _guard_function("other_check() {\n  local fleet='x'\n}\n")

    def test_a_same_named_local_outside_the_guard_is_not_the_policy(self) -> None:
        # The guard script is 2000 lines and other functions already use a
        # local named `allowed`. Only the owning function's copy counts.
        source = (
            "earlier_check() {\n  local fleet='nothing-matches-this'\n}\n"
            f"{GUARD_FUNCTION}() {{\n  local fleet='macos-26'\n}}\n"
        )
        self.assertEqual(_shell_local(_guard_function(source), "fleet"), "macos-26")

    def test_a_pattern_built_in_several_steps_raises(self) -> None:
        # Reading only `local fleet='macos-26'` here would silently drop
        # everything appended after it.
        for body in (
            "  local fleet='macos-26'\n  fleet+='|tart-[a-z0-9-]+'\n",
            "  local fleet='macos-26'\n  local fleet='tart-canary'\n",
            "  local fleet='macos-26'\n  fleet='tart-canary'\n",
        ):
            with self.subTest(body=body):
                with self.assertRaises(PolicyUnreadable):
                    _shell_local(body, "fleet")


# Labels no runner carries (runner census, 2026-12-11: 0 of the org's runners). A runs-on that asks for one queues
# forever (nightly-next launch smoke, run 48817755300, 15+ min with no carrier). RFD 0185's GUI label is `mac-gui`.
UNSERVED_RUNS_ON_LABELS = ("cmux-gui-ready",)


class NoWorkflowAsksForAnUnservedLabel(unittest.TestCase):
    def test_no_runs_on_names_a_label_with_no_carrier(self) -> None:
        for path in sorted((ROOT / ".github" / "workflows").glob("*.y*ml")):
            for number, line in enumerate(path.read_text(encoding="utf-8").splitlines(), 1):
                if not line.lstrip().startswith("runs-on:"):
                    continue
                for label in UNSERVED_RUNS_ON_LABELS:
                    with self.subTest(workflow=path.name, line=number, label=label):
                        self.assertNotIn(label, line, f"{path.name}:{number} asks for `{label}`, which no runner carries")


class ApprovedLabelsPass(unittest.TestCase):
    def test_every_label_the_repository_actually_uses(self) -> None:
        for label in (
            "blacksmith-6vcpu-macos-15",
            "blacksmith-6vcpu-macos-26",
            "blacksmith-12vcpu-macos-26",
            "blacksmith-4vcpu-ubuntu-2404",
            "warp-macos-15-arm64-6x",
            "ubuntu-24.04-arm",
        ):
            with self.subTest(label=label):
                self.assertIsNone(forbidden_reason(label))
        # A GitHub-hosted Mac is never a runner variable's value
        # (tests/test_ci_no_github_hosted_macos.py).
        self.assertIsNotNone(forbidden_reason("macos-15"))

    def test_an_unset_variable_is_not_drift(self) -> None:
        self.assertIsNone(forbidden_reason(""))


class ForbiddenLabelsAreCaught(unittest.TestCase):
    def test_the_label_that_motivated_this_module(self) -> None:
        # Live in MACOS_RUNNER_26 and MACOS_RUNNER_26_LARGE
        # from 2026-09-20. It matches the guard's `macos-26` fleet pattern and
        # is absent from the allow-list, which only carries the 6x macOS 15 Warp
        # label, so the guard would reject it on sight in a workflow file.
        self.assertIsNotNone(forbidden_reason("warp-macos-26-arm64-12x"))

    def test_fleet_and_self_hosted_labels(self) -> None:
        for label in (
            "tart-macos-15",
            "cmux-persistent-compile",
            "macfleet",
            "mac-mini-3",
            "self-hosted",
        ):
            with self.subTest(label=label):
                self.assertIsNotNone(forbidden_reason(label))

    def test_an_approved_label_does_not_mask_a_forbidden_one(self) -> None:
        # Stripping the allow-list first is what lets blacksmith-6vcpu-macos-26
        # through; it must not also launder a fleet label sitting beside it.
        self.assertIsNotNone(
            forbidden_reason("blacksmith-6vcpu-macos-26,cmux-persistent-compile")
        )


class DriftReportingOverVariables(unittest.TestCase):
    def test_only_runner_variables_are_inspected(self) -> None:
        drifted = drifted_runner_variables(
            {
                "CI_HEALTH_REPORT_ISSUE": "cmux-persistent-compile",
                "MACOS_RUNNER_26": "warp-macos-26-arm64-12x",
            }
        )
        self.assertEqual([name for name, _, _ in drifted], ["MACOS_RUNNER_26"])

    def test_clean_configuration_reports_nothing(self) -> None:
        self.assertEqual(
            drifted_runner_variables(
                {
                    "MACOS_RUNNER_15": "blacksmith-6vcpu-macos-15",
                    "LINUX_RUNNER": "blacksmith-4vcpu-ubuntu-2404",
                    "MACOS_RUNNER_PR": "",
                }
            ),
            [],
        )

    def test_findings_are_sorted_so_two_reports_diff_cleanly(self) -> None:
        drifted = drifted_runner_variables(
            {
                "MACOS_RUNNER_26": "warp-macos-26-arm64-12x",
                "MACOS_RUNNER_26_LARGE": "warp-macos-26-arm64-12x",
            }
        )
        self.assertEqual(
            [name for name, _, _ in drifted],
            ["MACOS_RUNNER_26", "MACOS_RUNNER_26_LARGE"],
        )

    def test_surrounding_whitespace_does_not_hide_a_bad_label(self) -> None:
        drifted = drifted_runner_variables(
            {"MACOS_RUNNER_15": "  warp-macos-26-arm64-12x  "}
        )
        self.assertEqual(len(drifted), 1)
        self.assertEqual(drifted[0][1], "warp-macos-26-arm64-12x")

    def test_a_non_string_value_is_ignored_rather_than_crashing(self) -> None:
        self.assertEqual(drifted_runner_variables({"MACOS_RUNNER_15": None}), [])


HEALTH_REPORT_WORKFLOW = ROOT / ".github" / "workflows" / "ci-health-report.yml"
# RUNNER_POOLS is a JSON map of pool -> label, read as fromJSON(vars.RUNNER_POOLS).<pool>; its labels are
# checked by scripts/ci/runner_pools.py --check (ci-repo-variables.yml), not by the label policy.
# CI_RUNNER_STATE is compressed discovery metadata, not a runs-on label.
# RUNNER_ADMISSION_CONTROLLER is the build controller's URL that expected_wait.py reads, not a runs-on label.
NON_LABEL_RUNNER_VARIABLES = {
    # A 1/0 switch (merge-freeze.yml runs its own job on feat-cmux-next), not a label.
    "MERGE_FREEZE_OWN_RUNNER",
    "CI_RUNNER_STATE",
    "CI_SEED_KEEP_LOCAL_RUNNERS",
    "MERGE_FREEZE_OWN_RUNNER",  # Opts into the standalone merge-freeze job.
    "RUNNER_ADMISSION_CONTROLLER",
    "RUNNER_POOLS",
}


def reported_runner_variables() -> set[str]:
    text = HEALTH_REPORT_WORKFLOW.read_text(encoding="utf-8")
    return set(re.findall(r"^\s+([A-Z0-9_]+)=\$\{\{ vars\.\1\b", text, re.M))


class TheReportSeesEveryRunnerVariable(unittest.TestCase):
    def test_every_runner_variable_a_workflow_reads_is_reported(self) -> None:
        # The report is passed an explicit list rather than toJSON(vars), which
        # would print every repository variable in a public step log. A list
        # can fall behind; this is what keeps it complete.
        # These hold runner names matched against runner.name, not a runs-on
        # label, so the label policy does not apply to them.
        read = set()
        for path in (ROOT / ".github" / "workflows").glob("*.y*ml"):
            text = path.read_text(encoding="utf-8")
            # runs_on_values.py's input in ci-repo-variables.yml also names other branches' runs-on variables.
            text = re.sub(r"^( +)CMUX_CI_RUNS_ON_VARIABLES: \|\n(?:\1 +.*\n)+", "", text, flags=re.M)
            read |= {
                name
                for name in re.findall(r"vars\.([A-Z0-9_]*RUNNER[A-Z0-9_]*)", text)
                if name not in NON_LABEL_RUNNER_VARIABLES
            }
        self.assertTrue(read)
        missing = read - reported_runner_variables()
        self.assertEqual(
            missing,
            set(),
            f"add to CMUX_CI_RUNNER_VARIABLES in {HEALTH_REPORT_WORKFLOW.name} and ci-repo-variables.yml when it "
            "is a runs-on label, or to NON_LABEL_RUNNER_VARIABLES here when it holds runner names",
        )


class SideLaneVariable(unittest.TestCase):
    def test_only_an_owned_side_label_is_allowed_beyond_the_policy(self) -> None:
        # CI_SIDE_LANE_RUNNER and CI_LIGHT_LANE_RUNNER are the picker-less side lanes' whole runs-on.
        for name in ("CI_SIDE_LANE_RUNNER", "CI_LIGHT_LANE_RUNNER"):
            self.assertEqual(drifted_runner_variables({name: "glaeda-side-std-xcode-26.6"}), [])
            self.assertEqual(drifted_runner_variables({name: "glaeda-side-light-xcode-26.6"}), [])
            self.assertEqual(
                [found for found, _, _ in drifted_runner_variables({name: "glaeda-aws-side-std-xcode-26.3"})],
                [name],
            )
            self.assertEqual(drifted_runner_variables({name: "blacksmith-6vcpu-macos-26"}), [])
            for label in ("glaeda-std-xcode-26.6", "glaeda-root-light-xcode-26.6", "glaeda-side-nonsense",
                          "warp-macos-26-arm64-12x"):
                with self.subTest(name=name, label=label):
                    self.assertEqual(
                        [found for found, _, _ in drifted_runner_variables({name: label})],
                        [name],
                    )
        # Other runner variables still may not name one.
        self.assertTrue(drifted_runner_variables({"MACOS_RUNNER_PR": "glaeda-side-std-xcode-26.6"}))


class VersionFreeMacLabels(unittest.TestCase):
    """glaeda's version-free labels (cmuxterm-hq RFD 0185), each only where its trust allows.

    Leo, 2026-11-27: "install xcode 27.2 across everything and not bother with the old versions again and
    unify labels to simplify things".
    """

    def drifted(self, name: str, value: str) -> list[str]:
        return [found for found, _, _ in drifted_runner_variables({name: value})]

    def test_a_pull_request_mac_variable_takes_the_pull_request_pools_only(self) -> None:
        for name in ("MACOS_RUNNER_PR", "MACOS_RUNNER_15", "MACOS_RUNNER_26_LARGE", "MACOS_RUNNER_DISPLAY"):
            for label in ("mac-std", "mac-light", "mac-gui", "mac-sim",
                          "glaeda-std-xcode-26.6", "glaeda-gui-std-xcode-26.6", "glaeda-ios-sim",
                          "blacksmith-6vcpu-macos-26", ""):
                with self.subTest(name=name, label=label):
                    self.assertEqual(self.drifted(name, label), [])
            for label in ("mac-trusted-std", "mac-trusted-xl", "mac-trusted-light", "mac-trusted-gui", "mac-trusted",
                          "Mac-Trusted-Std", "mac-xl", "mac-std-xcode-27.2", "mac-stdx", "Mac-Std",
                          "mac-", "mac-mini", "macos-26", "macos-latest",
                          "glaeda-runner-x", "glaeda-side-std-xcode-26.6", "glaeda-trusted-std-xcode-26.6"):
                with self.subTest(name=name, label=label):
                    self.assertEqual(self.drifted(name, label), [name])

    def test_a_side_lane_variable_takes_mac_std_and_mac_light_only(self) -> None:
        for name in ("CI_SIDE_LANE_RUNNER", "CI_LIGHT_LANE_RUNNER"):
            for label in ("mac-std", "mac-light", "glaeda-side-std-xcode-26.6", "glaeda-side-light-xcode-26.6"):
                with self.subTest(name=name, label=label):
                    self.assertEqual(self.drifted(name, label), [])
            for label in ("mac-gui", "mac-sim", "mac-gateway", "mac-trusted-std", "mac-xl", "mac-std-", "MAC-STD",
                          "mac-nightly", "macos-26", "glaeda-runner-x", "glaeda-std-xcode-26.6",
                          "glaeda-trusted-std-xcode-26.6"):
                with self.subTest(name=name, label=label):
                    self.assertEqual(self.drifted(name, label), [name])

    def test_the_side_lane_label_array_takes_one_of_them_as_its_pool(self) -> None:
        name = "CI_SIDE_LANE_LABELS"
        for value in ('["mac-std"]', '["mac-light", "glaeda-ram-16"]', '["mac-std", "glaeda-ram-48", "glaeda-display"]',
                      '["glaeda-side-xcode-26.6", "glaeda-ram-48"]', '["glaeda-side-std-xcode-26.6"]', ""):
            with self.subTest(value=value):
                self.assertEqual(self.drifted(name, value), [])
        for value in ('["mac-std", "mac-light"]', '["mac-std", "glaeda-side-xcode-26.6"]', '["mac-gui"]',
                      '["mac-trusted-std"]', '["mac-xl"]', '["mac-std", "mac-trusted-std"]', '["macos-26"]',
                      '["glaeda-runner-x"]', '["mac-std", "glaeda-runner-x"]', '["glaeda-ram-48"]'):
            with self.subTest(value=value):
                self.assertEqual(self.drifted(name, value), [name])

    def test_a_trusted_pool_variable_takes_a_trusted_label_and_nothing_else(self) -> None:
        for name in ("CI_SEED_TRUSTED_POOL", "CI_NIGHTLY_NEXT_TRUSTED_POOL"):
            for label in ("mac-trusted-xl", "mac-trusted-std", "mac-trusted-light", "mac-trusted-gui",
                          "glaeda-trusted-std-xcode-26.6", ""):
                with self.subTest(name=name, label=label):
                    self.assertEqual(self.drifted(name, label), [])
            for label in ("mac-std", "mac-light", "mac-gui", "mac-sim", "mac-gateway", "mac-xl", "mac-trusted",
                          "mac-trusted-", "mac-trusted-sim", "mac-trusted-std-x", "Mac-Trusted-Std", "macos-26",
                          "glaeda-runner-x", "glaeda-std-xcode-26.6", "glaeda-side-std-xcode-26.6"):
                with self.subTest(name=name, label=label):
                    self.assertEqual(self.drifted(name, label), [name])

    def test_a_gateway_variable_takes_the_gateway_label_of_them(self) -> None:
        for name in ("CI_COMPILE_CHECK_GATEWAY", "CI_TEST_COMPILE_GATEWAY", "CI_EVAL_STEP_GATEWAY",
                     "CI_SWIFT_PACKAGE_TESTS_STEP_GATEWAY"):
            # Every value it took before is still not this report's to judge.
            for label in ("mac-gateway", "glaeda-gateway-xcode-26.6", "blacksmith-2vcpu-ubuntu-2404", ""):
                with self.subTest(name=name, label=label):
                    self.assertEqual(self.drifted(name, label), [])
            for label in ("mac-trusted-std", "mac-trusted-gui", "Mac-Trusted-Std", "mac-xl", "mac-gateway-x",
                          "Mac-Gateway"):
                with self.subTest(name=name, label=label):
                    self.assertEqual(self.drifted(name, label), [name])
            # ci-macos.yml reads one as a pull request job's runs-on: never a runner's name or a trusted
            # pool's label in the old spelling either.
            for label in ("glaeda-runner-x", "glaeda-runner-mini-07", "glaeda-trusted-std-xcode-26.6",
                          "glaeda-trusted-light-xcode-27.2", "Glaeda-Trusted-Std-Xcode-26.6", "glaeda-trusted-"):
                with self.subTest(name=name, label=label):
                    self.assertEqual(self.drifted(name, label), [name])
        # A variable that is neither a runner's nor a gateway's stays unread.
        self.assertEqual(self.drifted("CI_OWNED_POOL_SLOTS", "mac-trusted-std"), [])

    def test_the_one_shape_variables_keep_their_one_shape(self) -> None:
        for name in ("CI_NIGHTLY_TRUSTED_RUNNER", "CI_NIGHTLY_NEXT_TRUSTED_RUNNER", "CI_NIGHTLY_NEXT_BUILD_RUNNER"):
            for label in ("mac-std", "mac-trusted-std", "mac-nightly-only", "mac-nightly", "mac-nightly-light", "mac-nightly-xl"):
                with self.subTest(name=name, label=label):
                    allowed = name == "CI_NIGHTLY_NEXT_BUILD_RUNNER" and label in (
                        "mac-nightly", "mac-nightly-light", "mac-nightly-xl")
                    self.assertEqual(self.drifted(name, label), [] if allowed else [name])

    def test_the_guards_owned_shape_is_still_the_versioned_one(self) -> None:
        # The guard judges workflow text; a version-free label reaches a job only as a variable's value.
        from runner_label_policy import VERSION_FREE_LABEL, _owned_pattern
        self.assertTrue(_owned_pattern().fullmatch("glaeda-std-xcode-26.6"))
        for label in ("mac-std", "mac-light", "mac-gui", "mac-gateway", "mac-sim", "mac-trusted-std"):
            self.assertIsNone(_owned_pattern().fullmatch(label), label)
            self.assertTrue(VERSION_FREE_LABEL.fullmatch(label), label)
        for label in ("mac-xl", "mac-mini", "macos-26", "mac-trusted", "glaeda-runner-x"):
            self.assertIsNone(VERSION_FREE_LABEL.fullmatch(label), label)


class WorkflowBoundsTakeVersionFreeLabels(unittest.TestCase):
    """Each bound that read a glaeda- prefix reads the matching mac-* one beside it, and keeps its old arm."""

    WORKFLOWS = ROOT / ".github" / "workflows"
    BARE = re.compile(r"startsWith\(((?:env|needs|steps)\.[A-Za-z0-9_.-]+), 'glaeda-'\)")

    def test_a_bare_owned_bound_reads_both_prefixes(self) -> None:
        seen = 0
        for path in sorted(self.WORKFLOWS.glob("*.yml")):
            text = path.read_text(encoding="utf-8")
            for match in self.BARE.finditer(text):
                seen += 1
                both = f"({match[0]} || startsWith({match[1]}, 'mac-'))"
                self.assertEqual(text[match.start() - 1:match.start() - 1 + len(both)], both,
                                 f"{path.name}: {match[0]} has no mac- arm beside it")
        self.assertGreaterEqual(seen, 18)

    MAC_PREFIX = re.compile(r"startsWith\([^()]+?, '(mac[^']*)'\)", re.I)
    HOSTED = ("macos-26", "macos-latest", "macos-15-xlarge", "macOS", "blacksmith-6vcpu-macos-26",
              "blacksmith-12vcpu-macos-26", "glaeda-runner-x")

    def test_the_prefix_cannot_take_a_hosted_image(self) -> None:
        # Every mac prefix a workflow bounds on, read from the workflows. GitHub's startsWith ignores case;
        # `macos-26` and `macOS` start with none of them, and none is shorter than `mac-`.
        prefixes: dict[str, str] = {}
        for path in sorted(self.WORKFLOWS.glob("*.yml")):
            for match in self.MAC_PREFIX.finditer(path.read_text(encoding="utf-8")):
                prefixes.setdefault(match[1], path.name)
        self.assertIn("mac-", prefixes)
        for prefix, where in prefixes.items():
            if prefix.lower().startswith("macos"):
                continue  # a bound on the hosted images themselves, not an owned Mac bound
            with self.subTest(prefix=prefix, workflow=where):
                self.assertTrue(prefix.startswith("mac-"), f"{where}: {prefix!r} is not a mac- prefix")
                for label in self.HOSTED:
                    self.assertFalse(label.lower().startswith(prefix.lower()), (where, prefix, label))

    # A shell match on the owned Macs' old label shape: `glaeda-*)` in a case, `== glaeda-*` in a test.
    # A runner NAME match (`*-glaeda`, `*-glaeda-*`) is another thing and is not read here.
    SHELL_OWNED = re.compile(r"(?<![A-Za-z0-9*_-])glaeda-\*")

    def shell_sites(self) -> list[tuple[str, int, str]]:
        sites = []
        paths = sorted(self.WORKFLOWS.glob("*.yml")) + sorted((ROOT / "scripts").rglob("*.sh"))
        for path in paths:
            for number, line in enumerate(path.read_text(encoding="utf-8").splitlines(), 1):
                code = line.strip()
                if code.startswith(("#", "description:", "echo ")) or not self.SHELL_OWNED.search(code):
                    continue
                sites.append((str(path.relative_to(ROOT)), number, code))
        return sites

    def test_a_shell_match_on_the_owned_macs_reads_a_mac_label_beside_it(self) -> None:
        # What BARE cannot see: a `case ... in glaeda-*)` or `[[ ... == glaeda-* ]]` that decides "this is one
        # of our Macs" must take the version-free labels on the same line, or a variable set to one of them
        # falls into the hosted branch.
        sites = self.shell_sites()
        self.assertGreaterEqual(len(sites), 9, sites)
        for where, number, code in sites:
            with self.subTest(site=f"{where}:{number}"):
                self.assertRegex(code, r"(?<![A-Za-z0-9_-])mac-(?:\*|std|light|gui|sim)",
                                 f"{where}:{number}: glaeda-* has no mac-* twin beside it")
                # A picker that names its labels never names a trusted one.
                self.assertNotIn("mac-trusted", code)

    def test_the_shell_reading_sees_a_site_without_its_twin(self) -> None:
        for line in ('glaeda-*) ;;', 'case "$owned" in glaeda-*) ;; *) owned="" ;; esac',
                     'elif [[ "${CMUX_PRODUCT_RUNNER:-}" == glaeda-* ]]; then'):
            self.assertTrue(self.SHELL_OWNED.search(line), line)
        for line in ('*-glaeda|*-glaeda-*) owned=1 ;;', '*-glaeda|*-glaeda-[0-9]*) ;;'):
            self.assertIsNone(self.SHELL_OWNED.search(line), line)

    def test_the_policy_and_the_pickers_read_the_same_version_free_labels(self) -> None:
        # Two copies of one set (runner_label_policy.py and pr_runner_pool.py): a label added to one alone
        # would be a label a variable may name that no picker knows, or the reverse.
        import pr_runner_pool
        import runner_label_policy

        self.assertEqual(runner_label_policy.VERSION_FREE_LABEL.pattern, pr_runner_pool.VERSION_FREE_LABEL.pattern)
        self.assertEqual(runner_label_policy.VERSION_FREE_LABEL.flags, pr_runner_pool.VERSION_FREE_LABEL.flags)

    def test_the_literal_mac_prefix_cannot_take_a_hosted_image(self) -> None:
        # GitHub's startsWith ignores case; `macos-26` and `macOS` still do not start with `mac-`.
        for label in ("macos-26", "macos-latest", "macOS", "blacksmith-6vcpu-macos-26", "glaeda-runner-x"):
            self.assertFalse(label.lower().startswith("mac-"), label)

    def test_the_rescue_reads_the_side_and_trusted_variables_both_ways(self) -> None:
        text = (self.WORKFLOWS / "ci-owned-pool-rescue.yml").read_text(encoding="utf-8")
        for name in ("CI_SIDE_LANE_RUNNER", "CI_LIGHT_LANE_RUNNER"):
            self.assertIn(f"startsWith(vars.{name}, 'glaeda-side-') || vars.{name} == 'mac-std' || "
                          f"vars.{name} == 'mac-light'", text)
        self.assertIn("(startsWith(vars.CI_SEED_TRUSTED_POOL, 'glaeda-trusted-') || "
                      "startsWith(vars.CI_SEED_TRUSTED_POOL, 'mac-trusted-')) && "
                      "(startsWith(vars.CI_NIGHTLY_TRUSTED_RUNNER, 'cmux-runner-') || "
                      "startsWith(vars.CI_NIGHTLY_TRUSTED_RUNNER, 'glaeda-runner-'))", text)
        # No pull request or side variable is ever compared to a trusted label.
        self.assertIsNone(re.search(r"vars\.(?:MACOS_RUNNER_[A-Z0-9_]+|CI_(?:SIDE|LIGHT)_LANE_RUNNER)"
                                    r"(?: == |, )'mac-trusted", text))


class TrustedPoolVariable(unittest.TestCase):
    def test_only_a_trusted_owned_label_is_allowed(self) -> None:
        # CI_SEED_TRUSTED_POOL carries the ci-cache-writer seeds and nightly.yml's
        # app build (attempt 1 of main's push and schedule runs): only the
        # trusted pool, never a pull request pool.
        self.assertEqual(drifted_runner_variables({"CI_SEED_TRUSTED_POOL": "glaeda-trusted-std-xcode-26.6"}), [])
        self.assertEqual(drifted_runner_variables({"CI_SEED_TRUSTED_POOL": ""}), [])
        for label in ("glaeda-std-xcode-26.6", "glaeda-side-std-xcode-26.6", "glaeda-trusted-nonsense",
                      "blacksmith-6vcpu-macos-26"):
            with self.subTest(label=label):
                self.assertEqual(
                    [name for name, _, _ in drifted_runner_variables({"CI_SEED_TRUSTED_POOL": label})],
                    ["CI_SEED_TRUSTED_POOL"],
                )
        # Other runner variables still may not name it.
        self.assertTrue(drifted_runner_variables({"MACOS_RUNNER_26_LARGE": "glaeda-trusted-std-xcode-26.6"}))

    def test_the_reports_check_it(self) -> None:
        for workflow in ("ci-health-report.yml", "ci-repo-variables.yml"):
            text = (ROOT / ".github" / "workflows" / workflow).read_text(encoding="utf-8")
            self.assertIn("CI_SEED_TRUSTED_POOL=${{ vars.CI_SEED_TRUSTED_POOL }}", text, workflow)
            self.assertIn("CI_NIGHTLY_TRUSTED_RUNNER=${{ vars.CI_NIGHTLY_TRUSTED_RUNNER }}", text, workflow)


class NightlyRunnerVariable(unittest.TestCase):
    def test_only_a_runner_name_label_is_allowed(self) -> None:
        # nightly.yml asks for ["<CI_SEED_TRUSTED_POOL>", "<CI_NIGHTLY_TRUSTED_RUNNER>"]: one trusted runner.
        self.assertEqual(drifted_runner_variables({"CI_NIGHTLY_TRUSTED_RUNNER": "glaeda-runner-cmux15-glaeda"}), [])
        self.assertEqual(drifted_runner_variables({"CI_NIGHTLY_TRUSTED_RUNNER": ""}), [])
        # The plain runner name label (cmux#85861 renamed glaeda-runner-* to cmux-runner-*; cmux#86026 refuses any
        # glaeda-* label in a variable). Refusing it left no value both checks pass, and at 22:32Z on 2026-12-16 a
        # hand sweep set a cmux-runner-<host> label no runner carries.
        for label in ("cmux-runner-test-host-1-trusted-main", "cmux-runner-test-host-2-nightly-next"):
            with self.subTest(label=label):
                self.assertEqual(drifted_runner_variables({"CI_NIGHTLY_TRUSTED_RUNNER": label}), [])
                self.assertEqual(drifted_runner_variables({"CI_NIGHTLY_NEXT_TRUSTED_RUNNER": label}), [])
        for label in ("cmux-runner-", "cmux-runner-TEST-HOST-1", 'cmux-runner-x", "self-hosted'):
            with self.subTest(label=label):
                self.assertEqual(
                    [name for name, _, _ in drifted_runner_variables({"CI_NIGHTLY_TRUSTED_RUNNER": label})],
                    ["CI_NIGHTLY_TRUSTED_RUNNER"],
                )
        for label in ("glaeda-trusted-std-xcode-26.6", "glaeda-runner-", "glaeda-runner-CMUX15",
                      'glaeda-runner-x", "self-hosted', "blacksmith-12vcpu-macos-26", "cmux15-glaeda"):
            with self.subTest(label=label):
                self.assertEqual(
                    [name for name, _, _ in drifted_runner_variables({"CI_NIGHTLY_TRUSTED_RUNNER": label})],
                    ["CI_NIGHTLY_TRUSTED_RUNNER"],
                )
        self.assertTrue(drifted_runner_variables({"MACOS_RUNNER_26_LARGE": "glaeda-runner-cmux15-glaeda"}))

    def test_nightly_asks_for_the_trusted_pool_and_the_runner_together(self) -> None:
        text = (ROOT / ".github" / "workflows" / "nightly.yml").read_text(encoding="utf-8")
        self.assertIn("fromJSON(format('[\"{0}\", \"{1}\"]', vars.CI_SEED_TRUSTED_POOL, "
                      "vars.CI_NIGHTLY_TRUSTED_RUNNER))", text)
        self.assertIn("vars.CI_SEED_TRUSTED_POOL != '' && vars.CI_NIGHTLY_TRUSTED_RUNNER != ''", text)


class NightlySlotVariable(unittest.TestCase):
    def test_only_a_nightly_slot_label_is_allowed(self) -> None:
        # The scheduled nightly-next canary and launch smoke's Mac jobs take
        # CI_NIGHTLY_NEXT_BUILD_RUNNER whole as runs-on.
        self.assertEqual(drifted_runner_variables({"CI_NIGHTLY_NEXT_BUILD_RUNNER": "glaeda-nightly-std-xcode-26.6"}), [])
        self.assertEqual(drifted_runner_variables({"CI_NIGHTLY_NEXT_BUILD_RUNNER": ""}), [])
        for label in ("self-hosted-nightly-prod", "glaeda-nightly-", "glaeda-nightly-only-m4pro", "glaeda-std-xcode-26.6",
                      "glaeda-side-std-xcode-26.6", "glaeda-trusted-std-xcode-26.6", "blacksmith-6vcpu-macos-26"):
            with self.subTest(label=label):
                self.assertEqual(
                    [name for name, _, _ in drifted_runner_variables({"CI_NIGHTLY_NEXT_BUILD_RUNNER": label})],
                    ["CI_NIGHTLY_NEXT_BUILD_RUNNER"],
                )

    def test_the_scheduled_gate_bounds_it_to_the_slot_prefix(self) -> None:
        # Every runs-on that reads the variable checks the prefix first (the variable check runs on a schedule).
        for workflow in ("nightly-next-canary.yml", "nightly-next-launch-smoke.yml"):
            text = (ROOT / ".github" / "workflows" / workflow).read_text(encoding="utf-8")
            reads = [line for line in text.splitlines()
                     if "runs-on:" in line and "vars.CI_NIGHTLY_NEXT_BUILD_RUNNER" in line]
            # Only the Mac job (the canary, the smoke) reads it: pick and the Linux tail jobs take the one-job
            # cmux-need-secret-nightly VM on a schedule, off the nightly minis.
            self.assertEqual(len(reads), 1, workflow)
            for line in reads:
                self.assertEqual(line.count("vars.CI_NIGHTLY_NEXT_BUILD_RUNNER"), 4, line)
                self.assertIn(
                    "github.event_name == 'schedule' && (vars.CI_NIGHTLY_NEXT_BUILD_RUNNER == 'mac-nightly' || "
                    "startsWith(vars.CI_NIGHTLY_NEXT_BUILD_RUNNER, 'mac-nightly-') || "
                    "startsWith(vars.CI_NIGHTLY_NEXT_BUILD_RUNNER, 'glaeda-nightly-')) && "
                    "vars.CI_NIGHTLY_NEXT_BUILD_RUNNER",
                    line,
                )


class NextNightlyTrustedLabels(unittest.TestCase):
    def test_next_has_a_separate_trusted_pool_and_runner(self):
        self.assertEqual(drifted_runner_variables({
            "CI_NIGHTLY_NEXT_TRUSTED_POOL": "glaeda-trusted-std-xcode-26.6",
            "CI_NIGHTLY_NEXT_TRUSTED_RUNNER": "glaeda-runner-next-glaeda",
        }), [])
        for label in ("glaeda-std-xcode-26.6", "glaeda-promote-trusted-std-xcode-26.6",
                      "glaeda-side-std-xcode-26.6", 'x", "self-hosted'):
            with self.subTest(label=label):
                self.assertEqual([name for name, _, _ in drifted_runner_variables({
                    "CI_NIGHTLY_NEXT_TRUSTED_POOL": label})], ["CI_NIGHTLY_NEXT_TRUSTED_POOL"])


class NextNightlyCapabilityGuard(unittest.TestCase):
    def test_only_complete_tuple_in_nightly_is_exempt(self):
        import subprocess
        import tempfile
        selector = "fromJSON(format('[\"{0}\", \"{1}\", \"glaeda-trusted-next-nightly\"]', vars.CI_NIGHTLY_NEXT_TRUSTED_POOL, vars.CI_NIGHTLY_NEXT_TRUSTED_RUNNER))"
        script = 'ROOT_DIR="$1"\ncheck_no_self_hosted_fleet_runners() {\n' + _guard_function(GUARD_SCRIPT.read_text()) + '\n}\ncheck_no_self_hosted_fleet_runners'
        with tempfile.TemporaryDirectory() as directory:
            workflows = Path(directory) / '.github/workflows'
            workflows.mkdir(parents=True)
            nightly = workflows / 'nightly.yml'
            nightly.write_text('runs-on: ${{ ' + selector + ' }}\n')
            def check():
                return subprocess.run(['bash', '-c', script, 'guard', directory], capture_output=True, text=True)
            self.assertEqual(check().returncode, 0)
            other = workflows / 'another.yml'
            nightly.rename(other)
            self.assertNotEqual(check().returncode, 0)
            other.unlink()
            nightly.write_text('runs-on: glaeda-trusted-next-nightly\n')
            self.assertNotEqual(check().returncode, 0)


class MainNightlyBootstrapGuard(unittest.TestCase):
    SELECTOR = ("${{ github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || "
                "github.ref == 'refs/heads/main' && "
                "'glaeda-nightly-std-xcode-26.6' || "
                "github.ref == 'refs/heads/nightly-next' && github.event_name == 'push' && github.run_attempt == 1 && "
                "'glaeda-nightly-std-xcode-26.6' || "
                "'blacksmith-2vcpu-ubuntu-2404' }}")

    def check(self, *, selector=SELECTOR, job="decide", workflow="nightly.yml",
              trigger="on: [push, schedule, workflow_dispatch]", extra="", shared=""):
        return self.run_guard(
            f"{trigger}\n{shared}jobs:\n  {job}:\n    runs-on: {selector}\n"
            f"{extra}    steps:\n      - run: echo metadata\n", workflow)

    def run_guard(self, text, workflow="nightly.yml"):
        import subprocess
        import tempfile

        script = ('set -euo pipefail\nROOT_DIR="$1"\nE2E_FILE="$1/.github/workflows/test-e2e.yml"\n'
                  'check_no_self_hosted_fleet_runners() {\n'
                  + _guard_function(GUARD_SCRIPT.read_text())
                  + '\n}\ncheck_no_self_hosted_fleet_runners')
        with tempfile.TemporaryDirectory() as directory:
            workflows = Path(directory) / ".github/workflows"
            workflows.mkdir(parents=True)
            (workflows / "test-e2e.yml").write_text("on: workflow_dispatch\n")
            (workflows / workflow).write_text(text)
            return subprocess.run(["bash", "-c", script, "guard", directory],
                                  capture_output=True, text=True)

    def test_approved_main_bootstrap_passes_the_real_guard(self):
        result = self.check()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_real_main_workflow_accepts_only_its_bootstrap_line(self):
        text = (ROOT / ".github/workflows/nightly.yml").read_text()
        text, count = re.subn(r"(\n  decide:\n[\s\S]*?\n    runs-on: )[^\n]+",
                              lambda match: match[1] + self.SELECTOR, text, count=1)
        self.assertEqual(count, 1)
        result = self.run_guard(text)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        text += "\n  other:\n    runs-on: " + self.SELECTOR + "\n"
        result = self.run_guard(text)
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_other_routes_and_jobs_stay_forbidden(self):
        cases = {
            "RC instead of main": {"selector": self.SELECTOR.replace("refs/heads/main", "refs/heads/rc/1.0")},
            "no ref gate": {"selector": self.SELECTOR.replace("github.ref == 'refs/heads/main' && ", "")},
            "no owner gate": {"selector": self.SELECTOR.replace("github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || ", "")},
            "other job": {"job": "build"},
            "other workflow": {"workflow": "another.yml"},
            "untrusted trigger": {"trigger": "on: [push, pull_request_target]"},
            "job secret": {"extra": "    env:\n      TOKEN: ${{ secrets.API_KEY }}\n"},
            "shared secret": {"shared": "env:\n  TOKEN: ${{ secrets.API_KEY }}\n"},
            "bracket secret": {"extra": "    env:\n      TOKEN: ${{ secrets['API_KEY'] }}\n"},
            "whole secret context": {"extra": "    env:\n      TOKEN: ${{ toJSON(SECRETS) }}\n"},
            "environment": {"extra": "    environment: release\n"},
            "extra fleet fallback": {"selector": self.SELECTOR.replace(" }}", " || 'glaeda-side-std-xcode-26.6' }}")},
        }
        for name, kwargs in cases.items():
            with self.subTest(case=name):
                result = self.check(**kwargs)
                self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertIn("FAIL: workflow references a self-hosted", result.stdout)

    def test_alias_cannot_exempt_another_jobs_runner(self):
        text = ("on: push\njobs:\n  other:\n    runs-on: &route " + self.SELECTOR
                + "\n  decide:\n    runs-on: *route\n")
        result = self.run_guard(text)
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("FAIL: workflow references a self-hosted", result.stdout)


class OwnedPoolLabels(unittest.TestCase):
    OWNED = ("glaeda-std-xcode-26.6", "glaeda-light-xcode-26.6", "glaeda-xl-xcode-26")

    def test_a_macos_runner_variable_may_hold_an_owned_pull_request_pool(self) -> None:
        # Owned Macs first is the settled routing; every pull request job reading one keeps forks off it with its
        # own guard. The workflow guard still refuses the label in a workflow file.
        for label in (*self.OWNED, "glaeda-gui-std-xcode-26.6", "glaeda-ios-sim"):
            with self.subTest(label=label):
                self.assertIsNotNone(forbidden_reason(label))
                self.assertEqual(drifted_runner_variables({"MACOS_RUNNER_PR": label}), [])

    def test_other_runner_variables_and_other_owned_labels_still_drift(self) -> None:
        for name, label in (("WINDOWS_RUNNER", "glaeda-std-xcode-26.6"), ("CI_TRUSTED_RUNNER", "glaeda-std-xcode-26.6"),
                            ("MACOS_RUNNER_PR", "glaeda-runner-cmux15-glaeda"),
                            ("MACOS_RUNNER_PR", "glaeda-side-std-xcode-26.6"),
                            ("MACOS_RUNNER_PR", "glaeda-trusted-std-xcode-26.6"),
                            ("MACOS_RUNNER_PR", "glaeda-mini-xcode-26.6"),
                            ("MACOS_RUNNER_PR", "Glaeda-std-xcode-26.6")):
            with self.subTest(name=name, label=label):
                self.assertEqual([found for found, _, _ in drifted_runner_variables({name: label})], [name])

    def test_the_pool_order_may_name_owned_and_cloud_pools(self) -> None:
        order = "glaeda-std-xcode-26.6, glaeda-aws-std-xcode-26.3, glaeda-light-xcode-26.6,blacksmith-12vcpu-macos-26,blacksmith-6vcpu-macos-15"
        self.assertIsNone(pool_order_reason(order))
        self.assertIsNone(pool_order_reason(""))
        self.assertEqual(drifted_runner_variables({"CI_PR_POOL_ORDER": order}), [])

    def test_the_pool_order_cannot_smuggle_in_other_fleet_labels(self) -> None:
        for bad in ("tart-canary", "warp-macos-26-arm64-12x", "self-hosted", "glaeda-mini-xcode-26.6", "cmux-macos-26"):
            with self.subTest(label=bad):
                reason = pool_order_reason(f"glaeda-std-xcode-26.6,{bad}")
                self.assertIsNotNone(reason)
                self.assertIn(bad, reason)

    def test_case_does_not_hide_a_fleet_label(self) -> None:
        # GitHub matches runner labels without regard to case.
        for label in ("GLAEDA-std-xcode-26.6", "Glaeda-Light-Xcode-26.6", "Tart-Canary", "WARP-macos-26-arm64-12x"):
            with self.subTest(label=label):
                self.assertIsNotNone(forbidden_reason(label))
        self.assertIn("lowercase", pool_order_reason("GLAEDA-std-xcode-26.6,blacksmith-6vcpu-macos-26"))
        self.assertIsNone(forbidden_reason("blacksmith-6vcpu-macos-26"))

    def test_the_guard_and_the_picker_agree_on_the_owned_shape(self) -> None:
        import pr_runner_pool
        import runner_label_policy

        guard = runner_label_policy._owned_pattern()
        for label in (*self.OWNED, "glaeda-std-xcode", "glaeda-mini-xcode-26.6", "blacksmith-6vcpu-macos-26", "glaeda-std-xcode-26.6.1"):
            with self.subTest(label=label):
                self.assertEqual(bool(guard.fullmatch(label)), pr_runner_pool.persistent(label))


class TheReportParsesItsInput(unittest.TestCase):
    def lines(self, value: str | None) -> list[str]:
        import ci_health_report

        env = {} if value is None else {ci_health_report.RUNNER_VARIABLES_ENV: value}
        with mock.patch.dict(os.environ, env, clear=False):
            if value is None:
                os.environ.pop(ci_health_report.RUNNER_VARIABLES_ENV, None)
            return ci_health_report._runner_variable_drift_lines()

    def test_absent_input_is_not_reported_as_clean(self) -> None:
        self.assertIn("not checked", self.lines(None)[0])

    def test_unset_variables_arrive_empty_and_are_clean(self) -> None:
        self.assertIn(
            "every runner variable holds",
            self.lines("MACOS_RUNNER_15=blacksmith-6vcpu-macos-15\nMACOS_RUNNER_PR=\n")[0],
        )

    def test_a_drifted_value_is_named(self) -> None:
        line = self.lines("MACOS_RUNNER_26=warp-macos-26-arm64-12x\n")[0]
        self.assertIn("MACOS_RUNNER_26", line)
        self.assertIn("1 variable(s)", line)

    def test_a_malformed_line_is_unreadable_not_clean(self) -> None:
        self.assertIn("unreadable", self.lines("MACOS_RUNNER_15\n")[0])


if __name__ == "__main__":
    unittest.main()
