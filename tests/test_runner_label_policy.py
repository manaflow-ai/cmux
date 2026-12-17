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

import json
import os
import re
import sys
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent))
import workflow_jobs  # noqa: E402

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


class ApprovedLabelsPass(unittest.TestCase):
    def test_every_label_the_repository_actually_uses(self) -> None:
        for label in (
            "blacksmith-6vcpu-macos-15",
            "blacksmith-6vcpu-macos-26",
            "blacksmith-12vcpu-macos-26",
            "blacksmith-4vcpu-ubuntu-2404",
            "warp-macos-15-arm64-6x",
            "ubuntu-24.04-arm",
            "macos-15",
        ):
            with self.subTest(label=label):
                self.assertIsNone(forbidden_reason(label))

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

    def test_a_per_run_grant_label_and_its_size_units_are_allowed(self) -> None:
        # CI v2 (RFD 0106 steps 8/9): the controller grants cmux-<run>-<attempt>-mac with the job's units beside it
        # (hq build-fleet/internal/sched grant.go SizeOf). None names a host; a fleet label beside them still does.
        for label in ("cmux-46000000001-1-mac", "cmux-46000000001-2-linux", "cmux-size-6c", "cmux-mem-16g",
                      "cmux-sim-1", "cmux-disk-80g"):
            with self.subTest(label=label):
                self.assertIsNone(forbidden_reason(label))
        self.assertIsNotNone(forbidden_reason("cmux-46000000001-1-mac,glaeda-mini-7"))

    def test_an_approved_label_does_not_mask_a_forbidden_one(self) -> None:
        # Stripping the allow-list first is what lets blacksmith-6vcpu-macos-26
        # through; it must not also launder a fleet label sitting beside it.
        self.assertIsNotNone(
            forbidden_reason("blacksmith-6vcpu-macos-26,cmux-persistent-compile")
        )


class DriftReportingOverVariables(unittest.TestCase):
    def test_dedicated_nightly_reservations_accept_only_their_own_aliases(self):
        pool = ("glaeda-nightly-only-m4pro", "mac-nightly-only")
        builders = tuple(label + "-builder" for label in pool)
        for name, allowed, wrong_role in (("CI_NIGHTLY_ONLY_RUNNER", pool, builders),
                                          ("CI_NIGHTLY_ONLY_BUILDER_RUNNER", builders, pool)):
            for label in ("", *allowed):
                with self.subTest(name=name, label=label):
                    self.assertEqual(drifted_runner_variables({name: label}), [])
            for label in (*wrong_role, "mac-nightly", "mac-trusted-signing", "mac-gateway", "cmux-mac"):
                with self.subTest(name=name, label=label):
                    self.assertEqual([v[0] for v in drifted_runner_variables({name: label})], [name])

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


class RetiredXcodeRouting(unittest.TestCase):
    """Keep retired runner labels out of active routing and preserve historical receipts."""

    retired_label = re.compile(r"(?:-xcode-26\.6|glaeda-nightly-std-xcode-27\.2)(?![\d.])", re.I)

    def test_workflow_runs_on_does_not_select_retired_labels(self) -> None:
        stale = [
            f"{path.name}: {name}"
            for path in sorted((ROOT / ".github" / "workflows").glob("*.y*ml"))
            for name, job in workflow_jobs.jobs(path).items()
            if self.retired_label.search(workflow_jobs.runs_on(job))
        ]
        self.assertEqual(stale, [], "Use current pool labels in workflow runs-on")

    def test_fallback_policy_does_not_declare_retired_labels(self) -> None:
        policy = json.loads((ROOT / ".github" / "single-host-fallbacks.json").read_text())
        labels = set(policy["labels"]) | set(policy["nightly_terminal_labels"])
        for output in policy["nightly_job_outputs"].values():
            labels.update(output["labels"])
        stale = sorted(label for label in labels if self.retired_label.search(label))
        self.assertEqual(stale, [], "Declare the current runner labels and picker outputs")


HEALTH_REPORT_WORKFLOW = ROOT / ".github" / "workflows" / "ci-health-report.yml"
# RUNNER_POOLS is a JSON map of pool -> label, read as fromJSON(vars.RUNNER_POOLS).<pool>; its labels are
# checked by runner_pools.py --check on main, which writes it (as main's copy of this test says).
# CI_RUNNER_STATE is an encoded observation, never a runs-on label.
# CMUX_TUI_UNASKED_PUSH_NO_RUNNER is a 0/1 switch in cmux-tui-artifacts.yml job conditions, not a label.
NON_LABEL_RUNNER_VARIABLES = {"CI_SEED_KEEP_LOCAL_RUNNERS", "RUNNER_POOLS", "CI_RUNNER_STATE",
                              "CMUX_TUI_UNASKED_PUSH_NO_RUNNER"}


def reported_runner_variables() -> set[str]:
    text = HEALTH_REPORT_WORKFLOW.read_text(encoding="utf-8")
    return set(re.findall(r"^\s+([A-Z0-9_]+)=\$\{\{ vars\.\1\b", text, re.M))


class TheReportSeesEveryRunnerVariable(unittest.TestCase):
    def test_every_runner_variable_a_workflow_reads_is_reported(self) -> None:
        # The report is passed an explicit list rather than toJSON(vars), which
        # would print every repository variable in a public step log. A list
        # can fall behind; this is what keeps it complete.
        # Explicit non-label values hold structured state or configuration,
        # so scalar runs-on label reporting does not apply to them.
        read = set()
        for path in (ROOT / ".github" / "workflows").glob("*.y*ml"):
            read |= {
                name
                for name in re.findall(r"vars\.([A-Z0-9_]*RUNNER[A-Z0-9_]*)", path.read_text(encoding="utf-8"))
                if name not in NON_LABEL_RUNNER_VARIABLES
            }
        self.assertTrue(read)
        missing = read - reported_runner_variables()
        self.assertEqual(
            missing,
            set(),
            f"add to CMUX_CI_RUNNER_VARIABLES in {HEALTH_REPORT_WORKFLOW.name} when it "
            "is a runs-on label, or to NON_LABEL_RUNNER_VARIABLES here when it is not a label",
        )


class RunnerPoolsVariable(unittest.TestCase):
    def test_json_pool_members_reject_hosted_macs_and_fleet_labels(self) -> None:
        for value in (
            '{"macos_26":"macos-26"}',
            '{"linux":"glaeda-std-xcode-26.6"}',
            '{"linux":"self-hosted"}',
            '{"linux":["self-hosted","Linux"]}',
            '{"linux":"macOS"}',
        ):
            with self.subTest(value=value):
                self.assertEqual([name for name, _, _ in drifted_runner_variables({"RUNNER_POOLS": value})],
                                 ["RUNNER_POOLS"])

    def test_json_pool_members_allow_trusted_blacksmith_labels_and_metadata(self) -> None:
        value = '{"linux":"blacksmith-16vcpu-ubuntu-2404","macos_26":"blacksmith-6vcpu-macos-26","_dead":{"x":"2026-11-01T00:00:00Z"}}'
        self.assertEqual(drifted_runner_variables({"RUNNER_POOLS": value}), [])
        self.assertEqual(drifted_runner_variables({"RUNNER_POOLS": ""}), [])

    def test_nested_pool_values_reject_all_hosted_mac_variants(self) -> None:
        for label in ("macos-15", "macos-latest", "macos-15-xlarge", "MACOS-15"):
            value = json.dumps({"mac": {"labels": ["blacksmith-6vcpu-macos-26", {"runner": label}]}})
            with self.subTest(label=label):
                self.assertEqual(
                    [name for name, _, _ in drifted_runner_variables({"RUNNER_POOLS": value})],
                    ["RUNNER_POOLS"],
                )

    def test_nested_valid_pool_values_and_blanks_are_allowed(self) -> None:
        value = json.dumps({
            "linux": ["", {"label": "blacksmith-32vcpu-ubuntu-2404"}],
            "mac": {"labels": ["blacksmith-6vcpu-macos-26", {"note": "macos-15 is documentation"}]},
            "_dead": {"macos": "macos-15"},
        })
        self.assertEqual(drifted_runner_variables({"RUNNER_POOLS": value}), [])

    def test_nested_metadata_keys_other_than_dead_are_checked(self) -> None:
        value = json.dumps({"mac": {"_labels": ["macos-15"]}})
        self.assertEqual(
            [name for name, _, _ in drifted_runner_variables({"RUNNER_POOLS": value})],
            ["RUNNER_POOLS"],
        )

    def test_non_string_pool_members_are_rejected(self) -> None:
        for value in ('{"linux":null}', '{"linux":false}', '{"linux":[0]}'):
            with self.subTest(value=value):
                self.assertEqual(
                    [name for name, _, _ in drifted_runner_variables({"RUNNER_POOLS": value})],
                    ["RUNNER_POOLS"],
                )

    def test_the_expected_wait_verdict_is_metadata(self) -> None:
        # scripts/ci/expected_wait.py's `_admission` (label -> counts) and `hosted_saturated` (cmuxterm-hq#16113).
        value = json.dumps({"linux": "blacksmith-4vcpu-ubuntu-2404", "hosted_saturated": True,
                            "_admission": {"at": "2026-11-20T18:00:00Z", "target_s": 300,
                                           "pools": {"ubuntu-24.04": {"queued": 400, "running": 20, "slots": 20,
                                                                      "p50_s": 240, "wait_s": 5040,
                                                                      "saturated": True}}}})
        self.assertEqual(drifted_runner_variables({"RUNNER_POOLS": value}), [])

    def test_hosted_saturated_is_true_false_or_a_time(self) -> None:
        # The deployed spill writes the time it marked hosted saturated; expected_wait.py writes true or false.
        for flag in ("true", "false", '"2026-11-21T00:02:24Z"'):
            with self.subTest(flag=flag):
                value = '{"linux":"blacksmith-4vcpu-ubuntu-2404","hosted_saturated":' + flag + "}"
                self.assertEqual(drifted_runner_variables({"RUNNER_POOLS": value}), [])
        for flag in ('"yes"', "1", "null", '"ubuntu-24.04"', '"2026-11-21T00:02:24"'):
            with self.subTest(flag=flag):
                value = '{"linux":"blacksmith-4vcpu-ubuntu-2404","hosted_saturated":' + flag + "}"
                self.assertEqual([name for name, _, _ in drifted_runner_variables({"RUNNER_POOLS": value})],
                                 ["RUNNER_POOLS"])

    def test_spill_updated_and_raw_home_are_metadata_with_their_labels_checked(self) -> None:
        # linux_pool_spill.py's `_spill` keeps an integer `running`; main's `_raw_home` holds {home, to} labels.
        value = json.dumps({
            "linux": "blacksmith-16vcpu-ubuntu-2404", "_updated": "2026-11-21T00:02:24Z",
            "_spill": {"linux": {"from": "blacksmith-4vcpu-ubuntu-2404", "to": "blacksmith-16vcpu-ubuntu-2404",
                                 "since": "2026-11-21T00:00:00Z", "running": 12}},
            "_raw_home": {"LINUX_RUNNER": {"home": "blacksmith-4vcpu-ubuntu-2404",
                                           "to": "blacksmith-16vcpu-ubuntu-2404"}}})
        self.assertEqual(drifted_runner_variables({"RUNNER_POOLS": value}), [])
        for bad in ({"_spill": {"linux": {"from": "blacksmith-4vcpu-ubuntu-2404", "to": "macos-15", "running": 1}}},
                    {"_raw_home": {"LINUX_RUNNER": {"home": "macos-15", "to": "blacksmith-4vcpu-ubuntu-2404"}}},
                    {"_spill": ["blacksmith-4vcpu-ubuntu-2404"]}, {"_spill": {"linux": 3}}):
            with self.subTest(bad=bad):
                value = json.dumps({"linux": "blacksmith-4vcpu-ubuntu-2404", **bad})
                self.assertEqual([name for name, _, _ in drifted_runner_variables({"RUNNER_POOLS": value})],
                                 ["RUNNER_POOLS"])

    def test_invalid_pool_json_fails_closed(self) -> None:
        self.assertEqual([name for name, _, _ in drifted_runner_variables({"RUNNER_POOLS": "not-json"})],
                         ["RUNNER_POOLS"])


class NightlyNextBuildVariable(unittest.TestCase):
    def test_an_owned_side_or_dev_label_or_blacksmith_is_allowed(self) -> None:
        name = "CI_NIGHTLY_NEXT_BUILD_RUNNER"
        for label in ("glaeda-dev-std-xcode-26.6", "glaeda-side-std-xcode-26.6", "glaeda-nightly-std-xcode-26.6",
                      "blacksmith-6vcpu-macos-26", ""):
            with self.subTest(label=label):
                self.assertEqual(drifted_runner_variables({name: label}), [])
        for label in ("glaeda-std-xcode-26.6", "glaeda-runner-cmux67s-nightly-next", "self-hosted",
                      "glaeda-nightly-nonsense", "glaeda-nightly-std"):
            with self.subTest(label=label):
                self.assertTrue(drifted_runner_variables({name: label}))


class NightlySigningPoolVariable(unittest.TestCase):
    def test_only_the_signers_label_is_allowed(self) -> None:
        for name in ("CI_NIGHTLY_SIGNING_POOL", "CI_NIGHTLY_SIGN_RUNNER"):
            with self.subTest(name=name):
                self.only_the_signer(name)

    def only_the_signer(self, name: str) -> None:
        for label in ("glaeda-trusted-next-signing", "mac-trusted-signing", ""):
            with self.subTest(label=label):
                self.assertEqual(drifted_runner_variables({name: label}), [])
        for label in ("glaeda-nightly-std-xcode-26.6", "glaeda-side-std-xcode-26.6", "glaeda-std-xcode-26.6",
                      "blacksmith-6vcpu-macos-26", "glaeda-signing-xcode-26.6", "glaeda-trusted-std-xcode-26.6",
                      "glaeda-root-std-xcode-26.6", "glaeda-nightly-only-m4pro", "glaeda-trusted-next-signing self-hosted"):
            with self.subTest(label=label):
                self.assertTrue(drifted_runner_variables({name: label}))


class SideLaneVariable(unittest.TestCase):
    def test_only_an_owned_side_label_is_allowed_beyond_the_policy(self) -> None:
        # CI_SIDE_LANE_RUNNER and CI_LIGHT_LANE_RUNNER are the picker-less side lanes' whole runs-on.
        for name in ("CI_SIDE_LANE_RUNNER", "CI_LIGHT_LANE_RUNNER"):
            self.assertEqual(drifted_runner_variables({name: "glaeda-side-std-xcode-26.6"}), [])
            self.assertEqual(drifted_runner_variables({name: "glaeda-side-light-xcode-26.6"}), [])
            self.assertEqual(drifted_runner_variables({name: "blacksmith-6vcpu-macos-26"}), [])
            # The glaeda-aws pools have no runners; their Macs now serve cmux-next only.
            for label in ("glaeda-std-xcode-26.6", "glaeda-root-light-xcode-26.6", "glaeda-side-nonsense",
                          "warp-macos-26-arm64-12x", "glaeda-aws-side-std-xcode-26.3"):
                with self.subTest(name=name, label=label):
                    self.assertEqual(
                        [found for found, _, _ in drifted_runner_variables({name: label})],
                        [name],
                    )
        # Other runner variables still may not name one.
        self.assertTrue(drifted_runner_variables({"MACOS_RUNNER_PR": "glaeda-side-std-xcode-26.6"}))


class FastLaneVariable(unittest.TestCase):
    def test_only_an_owned_fast_label_is_allowed_beyond_the_policy(self) -> None:
        # CI_FAST_LANE_RUNNER is the cmux-next fast tier's own reserved runner label.
        name = "CI_FAST_LANE_RUNNER"
        for label in ("", "glaeda-fast-std-xcode-26.6", "blacksmith-6vcpu-macos-26"):
            with self.subTest(label=label):
                self.assertEqual(drifted_runner_variables({name: label}), [])
        for label in ("glaeda-std-xcode-26.6", "glaeda-side-std-xcode-26.6", "glaeda-fast-nonsense",
                      "warp-macos-26-arm64-12x"):
            with self.subTest(label=label):
                self.assertEqual([found for found, _, _ in drifted_runner_variables({name: label})], [name])
        # Other runner variables still may not name one.
        self.assertTrue(drifted_runner_variables({"CI_SIDE_LANE_RUNNER": "glaeda-fast-std-xcode-26.6"}))


class SessionLaneVariable(unittest.TestCase):
    def test_only_an_owned_session_label_is_allowed_beyond_the_policy(self) -> None:
        # CI_SESSION_LANE_RUNNER is cmux-next generated files' own owned session runner label.
        name = "CI_SESSION_LANE_RUNNER"
        for label in ("", "glaeda-session-light-xcode-26.6", "blacksmith-6vcpu-macos-26"):
            with self.subTest(label=label):
                self.assertEqual(drifted_runner_variables({name: label}), [])
        for label in ("glaeda-light-xcode-26.6", "glaeda-fast-light-xcode-26.6", "glaeda-session-nonsense",
                      "warp-macos-26-arm64-12x"):
            with self.subTest(label=label):
                self.assertEqual([found for found, _, _ in drifted_runner_variables({name: label})], [name])
        # Other runner variables still may not name one.
        self.assertTrue(drifted_runner_variables({"CI_SIDE_LANE_RUNNER": "glaeda-session-light-xcode-26.6"}))


class AwsSideRunnerVariable(unittest.TestCase):
    def test_the_retired_aws_side_runner_must_stay_empty(self) -> None:
        # CI_AWS_SIDE_RUNNER named the glaeda-aws pools, which no longer have
        # runners: a job routed there would queue forever. Only empty is fine.
        name = "CI_AWS_SIDE_RUNNER"
        self.assertEqual(drifted_runner_variables({name: ""}), [])
        for label in ("glaeda-aws-std-xcode-26.6", "glaeda-aws-light-xcode-26.3", "glaeda-std-xcode-26.6",
                      "glaeda-side-std-xcode-26.6", "blacksmith-6vcpu-macos-15", "warp-macos-26-arm64-12x"):
            with self.subTest(label=label):
                self.assertEqual(
                    [found for found, _, _ in drifted_runner_variables({name: label})],
                    [name],
                )
        self.assertTrue(drifted_runner_variables({"MACOS_RUNNER_BACKGROUND": "glaeda-aws-std-xcode-26.6"}))

    def test_no_workflow_routes_through_it(self) -> None:
        # A runs-on that reads the variable would route there again the day
        # someone sets it; attempt 1 takes CI_SIDE_LANE_RUNNER (the minis).
        for path in sorted((ROOT / ".github" / "workflows").glob("*.yml")):
            for number, line in enumerate(path.read_text(encoding="utf-8").splitlines(), 1):
                if "vars.CI_AWS_SIDE_RUNNER" in line and not line.strip().startswith("CI_AWS_SIDE_RUNNER="):
                    with self.subTest(path=path.name, line=number):
                        self.fail(f"{path.name}:{number} routes through CI_AWS_SIDE_RUNNER")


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
        for workflow in ("ci-health-report.yml",):
            text = (ROOT / ".github" / "workflows" / workflow).read_text(encoding="utf-8")
            self.assertIn("CI_SEED_TRUSTED_POOL=${{ vars.CI_SEED_TRUSTED_POOL }}", text, workflow)
            self.assertIn("CI_NIGHTLY_TRUSTED_RUNNER=${{ vars.CI_NIGHTLY_TRUSTED_RUNNER }}", text, workflow)


class NightlyRunnerVariable(unittest.TestCase):
    def test_only_a_runner_name_label_is_allowed(self) -> None:
        # nightly.yml asks for ["<CI_SEED_TRUSTED_POOL>", "<CI_NIGHTLY_TRUSTED_RUNNER>"]: one trusted runner.
        self.assertEqual(drifted_runner_variables({"CI_NIGHTLY_TRUSTED_RUNNER": "glaeda-runner-cmux75-glaeda"}), [])
        self.assertEqual(drifted_runner_variables({"CI_NIGHTLY_TRUSTED_RUNNER": ""}), [])
        for label in ("glaeda-trusted-std-xcode-26.6", "glaeda-runner-", "glaeda-runner-CMUX75",
                      'glaeda-runner-x", "self-hosted', "blacksmith-12vcpu-macos-26", "cmux75-glaeda"):
            with self.subTest(label=label):
                self.assertEqual(
                    [name for name, _, _ in drifted_runner_variables({"CI_NIGHTLY_TRUSTED_RUNNER": label})],
                    ["CI_NIGHTLY_TRUSTED_RUNNER"],
                )
        self.assertTrue(drifted_runner_variables({"MACOS_RUNNER_26_LARGE": "glaeda-runner-cmux75-glaeda"}))

    def test_nightly_uses_the_next_trusted_pair_only_through_the_picker(self) -> None:
        text = (ROOT / ".github/workflows/nightly.yml").read_text(encoding="utf-8")
        self.assertIn("vars.CI_SIDE_LANE_RUNNER", text)
        self.assertNotIn("vars.CI_NIGHTLY_TRUSTED_RUNNER", text)
        self.assertIn("vars.CI_NIGHTLY_NEXT_TRUSTED_POOL", text)
        self.assertIn("vars.CI_NIGHTLY_NEXT_TRUSTED_RUNNER", text)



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


class OwnedPoolLabels(unittest.TestCase):
    OWNED = ("glaeda-std-xcode-26.6", "glaeda-light-xcode-26.6", "glaeda-xl-xcode-26")

    def test_no_runner_variable_may_hold_an_owned_label(self) -> None:
        # MACOS_RUNNER_PR would send every lane, forks' fallbacks included, to
        # the fleet; only the picker may hand one out.
        for label in self.OWNED:
            with self.subTest(label=label):
                self.assertIsNotNone(forbidden_reason(label))
                self.assertEqual(
                    [name for name, _, _ in drifted_runner_variables({"MACOS_RUNNER_PR": label})],
                    ["MACOS_RUNNER_PR"],
                )

    def test_the_pool_order_may_name_owned_and_cloud_pools(self) -> None:
        order = "glaeda-std-xcode-26.6, glaeda-light-xcode-26.6,blacksmith-12vcpu-macos-26,blacksmith-6vcpu-macos-15"
        self.assertIsNone(pool_order_reason(order))
        self.assertIsNone(pool_order_reason(""))
        self.assertEqual(drifted_runner_variables({"CI_PR_POOL_ORDER": order}), [])

    def test_the_pool_order_cannot_name_an_aws_pool(self) -> None:
        # The glaeda-aws pools have no runners; minis first, Blacksmith overflow.
        for label in ("glaeda-aws-std-xcode-26.6", "glaeda-aws-std-xcode-26.3", "glaeda-aws-root-std-xcode-26.6"):
            with self.subTest(label=label):
                reason = pool_order_reason(f"glaeda-std-xcode-26.6,{label}")
                self.assertIsNotNone(reason)
                self.assertIn(label, reason)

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




class CanonicalCleanLabelsAccepted(unittest.TestCase):
    def test_clean_mac_and_cmux_runner_labels_accepted_by_variable_policies(self) -> None:
        from runner_label_policy import (
            dev_compile_reason,
            fast_lane_reason,
            nightly_next_build_reason,
            nightly_runner_reason,
            pool_order_reason,
            session_lane_reason,
            side_lane_reason,
            trusted_pool_reason,
        )
        for label in ("mac-std", "mac-light", "cmux-mac"):
            self.assertIsNone(side_lane_reason(label), label)
        for label in ("mac-nightly", "mac-nightly-only", "mac-nightly-only-builder",
                      "mac-nightly-only-xl-builder", "mac-nightly-xl", "mac-dev", "mac-std", "mac-light"):
            self.assertIsNone(nightly_next_build_reason(label), label)
        for label in ("mac-fast", "mac-fast-light", "mac-fast-xl"):
            self.assertIsNone(fast_lane_reason(label), label)
        self.assertIsNone(session_lane_reason("mac-gui"))
        for label in ("mac-dev", "mac-dev-xl"):
            self.assertIsNone(dev_compile_reason(label), label)
        for label in ("mac-trusted-std", "mac-trusted-light", "mac-trusted-xl", "mac-trusted-gui", "mac-trusted-nightly"):
            self.assertIsNone(trusted_pool_reason(label), label)
        self.assertIsNone(nightly_runner_reason("cmux-runner-host72-trusted-main"))
        self.assertIsNone(pool_order_reason("mac-root-std,mac-std,mac-light,mac-ios-sim"))
        self.assertEqual(
            drifted_runner_variables({
                "CI_NIGHTLY_MINI": "mac-nightly-only",
                "CI_NIGHTLY_MINI_BUILDER": "mac-nightly-only-builder",
                "CI_NIGHTLY_TRUSTED_RUNNER": "cmux-runner-host72-trusted-main",
                "CI_SEED_TRUSTED_POOL": "mac-trusted-std",
                "CI_SIDE_LANE_RUNNER": "mac-std",
            }),
            [],
        )

    def test_structured_runner_configuration_is_not_checked_as_a_label(self):
        self.assertEqual(
            drifted_runner_variables({
                "CI_SEED_KEEP_LOCAL_RUNNERS": "mini-a mini-b",
                "RUNNER_ADMISSION_CONTROLLER": "https://controller.example.invalid",
            }),
            [],
        )


if __name__ == "__main__":
    unittest.main()
