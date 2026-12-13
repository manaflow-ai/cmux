#!/usr/bin/env python3
"""scripts/ci/cmux_tui_select_targets.py: plan-build's target selection, and a caller's targets_matrix.

cmux-machine-channel.yml computes each leg's matrix with the script and passes it as targets_matrix, so
cmux-tui-build-package.yml's plan-build is skipped. The two must pick the same matrix: the script's DEFAULTS stay the
workflow's input defaults, and linux_runners() stays plan-build's LINUX_RUNNER and LINUX_FAT_RUNNER expressions.
"""

from __future__ import annotations

import json
import re
import subprocess
import sys
import unittest
from pathlib import Path
sys.path.insert(0, str(Path(__file__).resolve().parent)); import fork_pool; fork_pool.install()  # noqa: E402,E702  (RFD 0272: reads the fork pool pick as its GitHub-hosted label)

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/ci/cmux_tui_select_targets.py"
BUILD = ROOT / ".github/workflows/cmux-tui-build-package.yml"
CHANNEL = ROOT / ".github/workflows/cmux-machine-channel.yml"
BENCH = ROOT / ".github/workflows/cmux-tui-linux-bench.yml"
sys.path.insert(0, str(SCRIPT.parent))
import cmux_tui_select_targets as sel  # noqa: E402

# plan-build's expressions, as linux_runners() reproduces them. Edit one, edit the other and this.
LINUX_RUNNER_EXPR = (
    "${{ github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || github.event_name == 'pull_request' && "
    "github.event.pull_request.head.repo.full_name != github.repository && 'ubuntu-24.04' || "
    "github.ref != 'refs/heads/nightly-next' && vars.CI_OVERFLOW_LINUX && vars.CI_OVERFLOW_LINUX_L || 'cmux-linux' }}"
)
LINUX_FAT_RUNNER_BEFORE = (
    "${{ github.repository_owner == 'manaflow-ai' && (inputs.nightly_runner && inputs.lto != 'thin' || "
    "inputs.lto == 'thin' && github.event_name == 'push' && github.ref == 'refs/heads/feat-cmux-next') && "
    "(inputs.linux_fat_runner != '' && inputs.linux_fat_runner || vars.CMUX_TUI_FAT_RUNNER || 'cmux-owned-build-x64') || '' }}"
)
# 2026-12-08: our own servers first, then Namespace, then Blacksmith (Leo: "DO NOT ... PUT NAMESPACE ABOVE OUR OWN
# DEDICATED SERVERS EVERY TIME"). The pool writer's linux_32 choice comes before the hand-set variable: the owned
# build label while it names our fleet, else its overflow. linux_runners() never read the variable or the pools, so
# it keeps the owned default. LINUX_FAT_RUNNER_BEFORE goes once cmux's workflow carries this one.
LINUX_FAT_RUNNER_EXPR = (
    "${{ github.repository_owner == 'manaflow-ai' && (inputs.nightly_runner && inputs.lto != 'thin' || "
    "inputs.lto == 'thin' && github.event_name == 'push' && github.ref == 'refs/heads/feat-cmux-next') && "
    "(inputs.linux_fat_runner != '' && inputs.linux_fat_runner"
    " || fromJSON(vars.RUNNER_POOLS).linux_32 == 'cmux-fleet-linux-x64' && 'cmux-owned-build-x64'"
    " || fromJSON(vars.RUNNER_POOLS).linux_32 || vars.CMUX_TUI_FAT_RUNNER || 'cmux-owned-build-x64') || '' }}"
)
# #79603 (2026-12-11): the Linux overflow switch spills the fat leg off nightly-next too (owned first; the switch on
# means owned is full). The NIGHTLY feed (nightly-next) keeps the owned labels. cmux-infra#4315 carried this half.
LINUX_FAT_RUNNER_SPILL = (
    "${{ github.repository_owner == 'manaflow-ai' && (inputs.nightly_runner && inputs.lto != 'thin' || "
    "inputs.lto == 'thin' && github.event_name == 'push' && github.ref == 'refs/heads/feat-cmux-next') && "
    "(inputs.linux_fat_runner != '' && inputs.linux_fat_runner || vars.CMUX_TUI_FAT_RUNNER || "
    "github.ref != 'refs/heads/nightly-next' && vars.CI_OVERFLOW_LINUX && vars.CI_OVERFLOW_LINUX_L || 'cmux-owned-build-x64') || '' }}"
)
INPUT_ENV = {
    "target_set": "TARGET_SET", "package_npm": "PACKAGE_NPM", "package_pypi": "PACKAGE_PYPI",
    "build_agent_plugin": "BUILD_AGENT_PLUGIN", "darwin_builder": "DARWIN_BUILDER",
    "verify_linux_arm64": "VERIFY_LINUX_ARM64", "lto": "LTO", "artifact_prefix": "ARTIFACT_PREFIX",
    "nightly_runner": "NIGHTLY_RUNNER", "macos_runner": "MACOS_RUNNER", "linux_arm64_runner": "LINUX_ARM64_RUNNER",
    "linux_fat_runner": "LINUX_FAT_RUNNER_LABEL",
}


def matrix(**env: str) -> list[dict]:
    line = next(l for l in sel.plan(env) if l.startswith("matrix="))
    return json.loads(line.removeprefix("matrix="))["include"]


CHANNEL_ENV = dict(TARGET_SET="linux-x86_64", LTO="thin", ARTIFACT_PREFIX="machine-channel-", PACKAGE_NPM="false",
                   PACKAGE_PYPI="false", REPO_OWNER="manaflow-ai", EVENT_NAME="push", GIT_REF="refs/heads/feat-cmux-next")


class SelectTargets(unittest.TestCase):
    def test_defaults_are_the_workflow_input_defaults(self):
        text = BUILD.read_text()
        block = text[text.index("  workflow_call:"):text.index("\njobs:")]
        for name, env in INPUT_ENV.items():
            m = re.search(rf"\n      {name}:\n((?:        .*\n)+)", block)
            self.assertIsNotNone(m, name)
            d = re.search(r"default: (.*)", m.group(1))
            want = d.group(1).strip().strip('"').strip("'") if d else ""
            self.assertEqual(sel.DEFAULTS[env], want.lower() if want in ("true", "false") else want, name)

    def test_linux_runners_match_plan_builds_expressions(self):
        text = BUILD.read_text()
        self.assertIn(f"          LINUX_RUNNER: {LINUX_RUNNER_EXPR}\n", text)
        self.assertTrue(any(f"          LINUX_FAT_RUNNER: {expr}\n" in text
                            for expr in (LINUX_FAT_RUNNER_EXPR, LINUX_FAT_RUNNER_BEFORE, LINUX_FAT_RUNNER_SPILL)), "LINUX_FAT_RUNNER changed")
        for owner in ("manaflow-ai", "someone"):
            for event, fork in (("push", "false"), ("pull_request", "false"), ("pull_request", "true")):
                for ref in ("refs/heads/feat-cmux-next", "refs/heads/other"):
                    for nightly in ("true", "false"):
                        for lto, label in (("thin", ""), ("fat", ""), ("thin", "cmux-need-build-highmem"), ("fat", "x")):
                            linux = "ubuntu-24.04" if owner != "manaflow-ai" or (event == "pull_request" and fork == "true") else "cmux-linux"
                            fat = (label or "cmux-owned-build-x64") if owner == "manaflow-ai" and (
                                nightly == "true" and lto != "thin" or lto == "thin" and event == "push" and ref == "refs/heads/feat-cmux-next") else ""
                            got = sel.linux_runners(dict(REPO_OWNER=owner, EVENT_NAME=event, FORK_PR=fork, GIT_REF=ref, NIGHTLY_RUNNER=nightly, LTO=lto,
                                                         LINUX_FAT_RUNNER_LABEL=label))
                            self.assertEqual(got, (linux, fat), (owner, event, fork, ref, nightly, lto, label))

    def test_the_linux_switch_spills_both_legs_off_nightly_next(self):
        # #79603: with the overflow switch on, both legs take its 16 vCPU label; the NIGHTLY feed keeps owned labels.
        on = dict(REPO_OWNER="manaflow-ai", EVENT_NAME="push", FORK_PR="false", NIGHTLY_RUNNER="true", LTO="fat",
                  CI_OVERFLOW_LINUX="overflow-4vcpu", CI_OVERFLOW_LINUX_L="overflow-16vcpu")
        self.assertEqual(sel.linux_runners({**on, "GIT_REF": "refs/heads/feat-cmux-next"}), ("overflow-16vcpu", "overflow-16vcpu"))
        self.assertEqual(sel.linux_runners({**on, "GIT_REF": "refs/heads/nightly-next"}), ("cmux-linux", "cmux-owned-build-x64"))

    def test_the_channel_legs_take_the_owned_build_slot(self):
        # #71130: the tree legs take cmux-owned-build-x64 (a 24G+ slot on our own boxes), not the build JIT VMs.
        for arch in ("x86_64", "aarch64"):
            legs = matrix(**{**CHANNEL_ENV, "TARGET_SET": f"linux-{arch}"})
            self.assertEqual([(l["target"], l["runner"]) for l in legs], [(f"{arch}-unknown-linux-musl", "cmux-owned-build-x64")])

    def test_the_channel_runner_override_never_names_a_dead_pool_label(self):
        # LIVE_POOL_RUNNER: a repo variable naming a label with no runner held the channel 61 min (2026-12-11).
        given = re.search(r"\n      linux_fat_runner: (.*)\n", CHANNEL.read_text()).group(1)
        self.assertIn("fromJSON(vars.RUNNER_POOLS)._dead", given)
        self.assertIn("|| fromJSON(vars.RUNNER_POOLS).linux_16", given)
        self.assertNotIn("cmux-need-build-l'", given)

    def test_the_channel_x86_64_matrix_takes_its_linux_fat_runner(self):
        # The channel's plan job hands the script build-x86_64's linux_fat_runner, so the prebuilt matrix picks the
        # runner plan-build would have (the highmem VM), not the owned build slot default.
        text = CHANNEL.read_text()
        given = re.search(r"\n      linux_fat_runner: (.*)\n", text).group(1)
        self.assertIn(f"          CHANNEL_X86_64_FAT_RUNNER: {given}\n", text)
        self.assertIn('LINUX_FAT_RUNNER_LABEL="$fat_label"', text)
        legs = matrix(**CHANNEL_ENV, LINUX_FAT_RUNNER_LABEL="cmux-need-build-highmem")
        self.assertEqual(legs[0]["runner"], "cmux-need-build-highmem")

    def test_given_runner_env_wins(self):
        legs = matrix(**CHANNEL_ENV, LINUX_RUNNER="cmux-linux", LINUX_FAT_RUNNER="")
        self.assertEqual(legs[0]["runner"], "cmux-linux")

    def test_thin_outside_the_channel_shape_is_refused(self):
        with self.assertRaises(SystemExit):
            sel.plan({**CHANNEL_ENV, "PACKAGE_NPM": "true"})
        out = subprocess.run([sys.executable, "-I", str(SCRIPT)], env={**CHANNEL_ENV, "ARTIFACT_PREFIX": ""},
                             capture_output=True, text=True, stdin=subprocess.DEVNULL)
        self.assertEqual(out.returncode, 1)
        self.assertIn("lto=thin needs", out.stderr)

    def test_plan_build_runs_the_script_and_skips_on_targets_matrix(self):
        text = BUILD.read_text()
        self.assertIn('python3 -I scripts/ci/cmux_tui_select_targets.py >> "$GITHUB_OUTPUT"', text)
        self.assertIn("    if: inputs.targets_matrix == ''\n", text)
        self.assertIn("fromJSON(inputs.targets_matrix || needs.plan-build.outputs.matrix)", text)
        self.assertIn("inputs.targets_matrix != '' && needs.plan-build.result == 'skipped'", text)

    def test_the_channel_passes_each_legs_matrix(self):
        text = CHANNEL.read_text()
        for arch in ("x86_64", "aarch64"):
            self.assertIn(f"      targets_matrix: ${{{{ needs.plan.outputs.{arch}_matrix }}}}\n", text)
        self.assertIn("python3 -I scripts/ci/cmux_tui_select_targets.py", text)
        # No other caller passes it, except the Linux build bench (#80256), whose one leg
        # test_the_bench_passes_plan_builds_x86_64_leg pins to the script's: every other plan-build is unchanged.
        others = [p.name for p in (ROOT / ".github/workflows").glob("*.yml") if p != CHANNEL and p != BUILD
                  and "targets_matrix:" in p.read_text()]
        self.assertEqual(others, [BENCH.name])

    def test_the_bench_passes_plan_builds_x86_64_leg(self):
        # cmux-tui-linux-bench.yml builds one x86_64 musl leg on the runner named at dispatch, so it passes
        # targets_matrix itself. It must be the leg plan-build would choose for that runner: the same fields and
        # values, so a change to the script's legs reaches the bench or fails here.
        found = re.search(r"\n      targets_matrix: \$\{\{ format\('(.+)', inputs\.runner\) \}\}\n", BENCH.read_text())
        self.assertIsNotNone(found, "cmux-tui-linux-bench.yml: targets_matrix is not a format() of inputs.runner")
        runner = "bench-runner-label"
        passed = json.loads(found.group(1).replace("{{", "{").replace("}}", "}").replace("{0}", runner))["include"]
        self.assertEqual(passed, matrix(TARGET_SET="linux-x86_64", PACKAGE_NPM="false", PACKAGE_PYPI="false",
                                        LINUX_RUNNER=runner, LINUX_FAT_RUNNER=""))


if __name__ == "__main__":
    unittest.main()
