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
import gh_expressions  # noqa: E402  (finds each ${{ }}: a regex cuts at a }} in a string)

# plan-build's expressions, as linux_runners() reproduces them. Edit one, edit the other and this.
LINUX_RUNNER_EXPR = (
    "${{ github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || github.event_name == 'pull_request' && "
    "github.event.pull_request.head.repo.full_name != github.repository && 'ubuntu-24.04' || 'cmux-linux' }}"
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
# 2026-12-10: the Linux overflow switch spills both legs off nightly-next (owned first; the switch on means owned is full).
# Leo: "why isn't it overflowing to namespace or hell any of our like 7 + fucking servers". The plan-build forms
# above stay accepted until cmux's workflow carries these; the NIGHTLY feed (nightly-next) keeps the owned labels.
LINUX_RUNNER_SPILL = (
    "${{ github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || github.event_name == 'pull_request' && "
    "github.event.pull_request.head.repo.full_name != github.repository && 'ubuntu-24.04' || "
    "github.ref != 'refs/heads/nightly-next' && vars.CI_OVERFLOW_LINUX && vars.CI_OVERFLOW_LINUX_L || 'cmux-linux' }}"
)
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
        self.assertTrue(any(f"          LINUX_RUNNER: {expr}\n" in text
                            for expr in (LINUX_RUNNER_EXPR, LINUX_RUNNER_SPILL)), "LINUX_RUNNER changed")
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
        # Leo, 2026-12-10: "why isn't it overflowing to namespace or hell any of our like 7 + fucking servers".
        on = dict(REPO_OWNER="manaflow-ai", EVENT_NAME="push", FORK_PR="false", NIGHTLY_RUNNER="true", LTO="fat",
                  CI_OVERFLOW_LINUX="blacksmith-4vcpu-ubuntu-2404", CI_OVERFLOW_LINUX_L="blacksmith-16vcpu-ubuntu-2404")
        self.assertEqual(sel.linux_runners({**on, "GIT_REF": "refs/heads/feat-cmux-next"}),
                         ("blacksmith-16vcpu-ubuntu-2404", "blacksmith-16vcpu-ubuntu-2404"))
        # The NIGHTLY feed keeps the owned labels (test_ci_linux_overflow_switch_read.py).
        self.assertEqual(sel.linux_runners({**on, "GIT_REF": "refs/heads/nightly-next"}), ("cmux-linux", "cmux-owned-build-x64"))

    def test_the_channel_legs_take_the_owned_build_slot(self):
        # #71130: the tree legs take cmux-owned-build-x64 (a 24G+ slot on our own boxes), not the build JIT VMs.
        for arch in ("x86_64", "aarch64"):
            legs = matrix(**{**CHANNEL_ENV, "TARGET_SET": f"linux-{arch}"})
            self.assertEqual([(l["target"], l["runner"]) for l in legs], [(f"{arch}-unknown-linux-musl", "cmux-owned-build-x64")])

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
        # No other caller passes it but the bench, which the next test holds to the script: the rest keep plan-build.
        others = [p.name for p in (ROOT / ".github/workflows").glob("*.yml") if p not in (CHANNEL, BUILD, BENCH)
                  and "targets_matrix:" in p.read_text()]
        self.assertEqual(others, [])

    def test_the_bench_leg_is_the_scripts_leg_on_its_named_runner(self):
        # cmux-tui-linux-bench.yml (cmux#80256) times one shipped fat x86_64 musl leg on a runner named at dispatch,
        # so it writes that leg inline instead of waiting on a plan job for a runner. The leg must stay the one the
        # script plans on that runner: a key the script adds or changes fails here, not in a bench run that silently
        # builds another shape.
        text = BENCH.read_text()
        values = [gh_expressions.STRIPPED.fullmatch(line[len("      targets_matrix: "):])
                  for line in text.splitlines() if line.startswith("      targets_matrix: ")]
        found = next((re.fullmatch(r"format\('(.*)', inputs\.runner\)", value.group(1)) for value in values if value), None)
        self.assertIsNotNone(found, "the bench passes its one leg as format('...', inputs.runner)")
        runner = "bench-runner-label"
        given = json.loads(found.group(1).replace("{{", "{").replace("}}", "}").replace("{0}", runner))
        legs = matrix(TARGET_SET="linux-x86_64", LTO="fat", PACKAGE_NPM="false", PACKAGE_PYPI="false",
                      ARTIFACT_PREFIX="bench-", REPO_OWNER="manaflow-ai", EVENT_NAME="workflow_dispatch",
                      LINUX_RUNNER=runner, LINUX_FAT_RUNNER="")
        self.assertEqual(given, {"include": legs})
        self.assertNotIn("      lto: thin\n", text)
        self.assertIn("      package_npm: false\n", text)
        self.assertIn("      package_pypi: false\n", text)


    def test_stalled_fat_runner_reroutes_to_started_label_in_cloud_health(self):
        import datetime as dt
        now = dt.datetime.now(dt.timezone.utc)
        fresh = (now - dt.timedelta(minutes=3)).strftime("%Y-%m-%dT%H:%M:%SZ")
        stale = (now - dt.timedelta(hours=2)).strftime("%Y-%m-%dT%H:%M:%SZ")
        health = json.dumps({
            "checked": fresh,
            "labels": {
                "blacksmith-32vcpu-ubuntu-2404": "stalled",
                "blacksmith-16vcpu-ubuntu-2404": "stalled",
                "blacksmith-8vcpu-ubuntu-2404": "started",
                "nscloud-ubuntu-24.04-amd64-32x64": "started",
                "nscloud-ubuntu-24.04-amd64-16x32": "started",
            },
        })
        # Stalled 32vcpu prefers healthy CI_OVERFLOW_LINUX_XL.
        legs = matrix(TARGET_SET="macos", DARWIN_BUILDER="linux", PACKAGE_NPM="false", PACKAGE_PYPI="false",
                      LINUX_RUNNER="cmux-linux", LINUX_FAT_RUNNER="blacksmith-32vcpu-ubuntu-2404",
                      CI_CLOUD_LABEL_HEALTH=health, CI_OVERFLOW_LINUX_XL="nscloud-ubuntu-24.04-amd64-32x64")
        self.assertEqual([l["runner"] for l in legs], ["nscloud-ubuntu-24.04-amd64-32x64"] * 2)
        # Stalled 16vcpu without XL env still falls back to Namespace 32x64 from the chain.
        legs = matrix(TARGET_SET="linux", PACKAGE_NPM="false", PACKAGE_PYPI="false",
                      LINUX_RUNNER="cmux-linux", LINUX_FAT_RUNNER="blacksmith-16vcpu-ubuntu-2404",
                      CI_CLOUD_LABEL_HEALTH=health)
        self.assertEqual([l["runner"] for l in legs], ["nscloud-ubuntu-24.04-amd64-32x64"] * 2)
        # Owned runner (absent from CI_CLOUD_LABEL_HEALTH) stays untouched.
        legs = matrix(TARGET_SET="linux", PACKAGE_NPM="false", PACKAGE_PYPI="false",
                      LINUX_RUNNER="cmux-linux", LINUX_FAT_RUNNER="cmux-owned-build-x64",
                      CI_CLOUD_LABEL_HEALTH=health)
        self.assertEqual([l["runner"] for l in legs], ["cmux-owned-build-x64"] * 2)
        # Healthy started label stays untouched.
        legs = matrix(TARGET_SET="linux", PACKAGE_NPM="false", PACKAGE_PYPI="false",
                      LINUX_RUNNER="cmux-linux", LINUX_FAT_RUNNER="blacksmith-8vcpu-ubuntu-2404",
                      CI_CLOUD_LABEL_HEALTH=health)
        self.assertEqual([l["runner"] for l in legs], ["blacksmith-8vcpu-ubuntu-2404"] * 2)
        # Stale probe never reroutes.
        stale_health = json.dumps({"checked": stale, "labels": {"blacksmith-32vcpu-ubuntu-2404": "stalled", "nscloud-ubuntu-24.04-amd64-32x64": "started"}})
        legs = matrix(TARGET_SET="linux", PACKAGE_NPM="false", PACKAGE_PYPI="false",
                      LINUX_RUNNER="cmux-linux", LINUX_FAT_RUNNER="blacksmith-32vcpu-ubuntu-2404",
                      CI_CLOUD_LABEL_HEALTH=stale_health)
        self.assertEqual([l["runner"] for l in legs], ["blacksmith-32vcpu-ubuntu-2404"] * 2)


if __name__ == "__main__":
    unittest.main()
