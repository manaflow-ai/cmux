#!/usr/bin/env python3
"""Nightly Rust release builds use parallel codegen; only an explicit stable rebuild uses one unit.

Every cmux-tui tree build compiles this profile, and NEXT nightly waits on the
tree. Leo chose thin over fat on 2026-11-14 ("yes"): on one fleet Mac the
shipped aarch64-apple-darwin build took 653 s against 871 s, for a stripped
binary 16.8 MB larger (116.5 -> 133.3 MB). Thin LTO with 16 codegen units made
it 24% larger in #27830, so cmux-tui, cmux-tui-core and acpmux keep one unit.

The build workflow's `lto: fat` input means "the Cargo.toml release profile".
Only cmux-machine-channel.yml's build-x86_64 and build-aarch64 pass `lto: thin`
(cmux-tui-build-package.yml: release LTO off): the Cloud machine channel's own
copy of the two Linux musl targets, one call each, artifacts machine-channel-*,
which only that workflow's point-x86_64 and point-linux (both) read
(MACHINE_CHANNEL_THIN; on the cmux-linux pool a
fat leg builds cold in 23-40 min). Every other caller, and so every shipped
app, npm, PyPI, release, R2 and tree artifact, keeps the Cargo.toml profile.
ChannelOnlyThinTest checks that.

cmux-tui-artifacts.yml's build calls take what they build (lto, target_set,
artifact_prefix, include_windows, windows_acpmux) from
scripts/cmux-next/cmux-tui-build-profiles.json, a tree-key input, never from a
literal in the workflow, which is not one: a literal there changes what gets
built and keeps the tree key (cmux#42622; handbook
reuse-key-leaves-out-an-input). BuildProfileSourceTest checks that.
"""

from __future__ import annotations

import json
import re
import subprocess
import tomllib
import unittest

import yaml
from pathlib import Path

from workflow_jobs import without_ci_infra_overlay

ROOT = Path(__file__).resolve().parents[1]
HEAVY_CRATES = ("cmux-tui", "cmux-tui-core", "cmux-tui-lib", "acpmux")


class CmuxTuiReleaseProfileTest(unittest.TestCase):
    def setUp(self):
        manifest = tomllib.loads((ROOT / "cmux-tui/Cargo.toml").read_text(encoding="utf-8"))
        self.profiles = manifest["profile"]

    def test_release_profile_uses_parallel_codegen_with_thin_lto(self):
        release = self.profiles["release"]
        self.assertEqual(release["lto"], "thin")
        self.assertEqual(release["codegen-units"], 16)
        for package, options in release.get("package", {}).items():
            with self.subTest(package=package):
                if package == "acpmux":
                    self.assertEqual(options.get("codegen-units"), 1)
                else:
                    self.assertNotIn("codegen-units", options)

    def test_stable_release_is_an_explicit_size_optimized_profile(self):
        self.assertEqual(self.profiles["release-stable"],
                         {"inherits": "release", "lto": "fat", "codegen-units": 1})

    def test_gate_overrides_inherited_release_codegen_units(self):
        release = self.profiles["release"]
        gate = self.profiles["gate"]
        self.assertEqual(gate["inherits"], "release")
        self.assertEqual(gate["codegen-units"], 16)
        for package, options in release.get("package", {}).items():
            if "codegen-units" in options:
                with self.subTest(package=package):
                    effective = gate.get("package", {}).get(package, {}).get(
                        "codegen-units", options["codegen-units"])
                    self.assertEqual(effective, gate["codegen-units"])

    def test_nightly_standalone_workspaces_use_parallel_codegen(self):
        for directory in ("Native/DiffSidecar", "Native/OptChat/optchat-chief", "cmux-tui/crates/cmux-app-ffi",
                          "cmux-tui/bindings/examples/rust-agent-screen-detection", "first-party-apps/cloud/server"):
            with self.subTest(workspace=directory):
                manifest = tomllib.loads((ROOT / directory / "Cargo.toml").read_text(encoding="utf-8"))
                profile = manifest["profile"]["release"]
                self.assertEqual(profile["codegen-units"], 16)
                self.assertEqual(profile["lto"], "thin")

    def test_heavy_crates_are_workspace_packages(self):
        # A renamed crate would leave its override silently matching nothing.
        for crate in HEAVY_CRATES:
            with self.subTest(crate=crate):
                manifest = ROOT / "cmux-tui/crates" / crate / "Cargo.toml"
                package = tomllib.loads(manifest.read_text(encoding="utf-8"))["package"]
                self.assertEqual(package["name"], crate)


BUILD_PACKAGE = "./.github/workflows/cmux-tui-build-package.yml"
MACHINE_PREFIX = "machine-channel-"
SEED_PREFIX = "machine-channel-seed-"
SEED_WORKFLOW = "cmux-machine-channel-cargo-seed.yml"
PROFILES_PATH = ROOT / "scripts/cmux-next/cmux-tui-build-profiles.json"
PROFILE_REF = re.compile(r"fromJSON\(needs\.tree-preflight\.outputs\.build_profiles\)\.([a-z_]+)\.([a-z0-9_]+)")
# The build-package inputs that decide what a tree build makes.
BUILD_DEFINING = ("lto", "release_profile", "target_set", "artifact_prefix", "include_windows", "windows_acpmux",
                  "build_cmux_rd")


def workflow(path):
    return yaml.safe_load(path.read_text(encoding="utf-8"))


def profiles():
    return json.loads(PROFILES_PATH.read_text(encoding="utf-8"))


def resolve(value):
    """A `${{ fromJSON(...build_profiles).P.K }}` input as the profile value it reads; else unchanged."""
    if isinstance(value, str):
        whole = re.fullmatch(r"\$\{\{\s*" + PROFILE_REF.pattern + r"\s*\}\}", value)
        if whole:
            return profiles()[whole.group(1)][whole.group(2)]
        # cmux-machine-channel.yml's plan job prints the machine_channel profile as its outputs. On a pull
        # request pr-router.yml passes `inputs.K` first, from the same profile (its route job runs
        # scripts/ci/cmux-machine-channel-pr-plan.sh, which prints machine_channel), so
        # `inputs.K || needs.plan.outputs.K` reads that profile value too.
        plan = re.fullmatch(r"\$\{\{\s*(?:inputs\.([a-z0-9_]+)\s*\|\|\s*)?needs\.plan\.outputs\.([a-z0-9_]+)\s*\}\}", value)
        # Plan outputs that are not profile keys (x86_64_matrix: the push's prebuilt targets_matrix) stay as is.
        if plan and plan.group(1) in (None, plan.group(2)) and plan.group(2) in profiles()["machine_channel"]:
            return profiles()["machine_channel"][plan.group(2)]
    return value


class ChannelOnlyThinTest(unittest.TestCase):
    """Only the Cloud machine channel's own Linux copy is thin (MACHINE_CHANNEL_THIN); every shipped build keeps the profile."""

    def callers(self):
        for path in sorted((ROOT / ".github/workflows").glob("*.yml")):
            for name, job in (workflow(path).get("jobs") or {}).items():
                if isinstance(job, dict) and job.get("uses") == BUILD_PACKAGE:
                    yield path.name, name, {k: resolve(v) for k, v in (job.get("with") or {}).items()}

    def test_only_the_machine_channel_legs_build_thin(self):
        thin = []
        callers = list(self.callers())
        self.assertGreater(len(callers), 5)
        for file, name, inputs in callers:
            lto = inputs.get("lto", "fat")
            with self.subTest(caller=f"{file}:{name}"):
                self.assertIn(lto, ("fat", "thin"))
                if lto == "thin":
                    thin.append((file, name))
                    self.assertIn(inputs.get("target_set"), ("linux-x86_64", "linux-aarch64"))
                    # cmux-machine-channel-cargo-seed.yml (cmux#59403) builds the same thin legs to seed the R2
                    # cargo cache; its artifacts are machine-channel-seed-*, which no point downloads.
                    self.assertEqual(inputs.get("artifact_prefix"),
                                     SEED_PREFIX if file == SEED_WORKFLOW else MACHINE_PREFIX)
                    self.assertFalse(inputs.get("package_npm", True))
                    self.assertFalse(inputs.get("package_pypi", True))
                elif (file, name) == ("cmux-tui-linux-bench.yml", "build"):
                    # The isolated carrier benchmark uses fat builds and its own artifact names.
                    self.assertEqual(inputs.get("artifact_prefix"), "bench-")
                    self.assertFalse(inputs.get("package_npm", True))
                    self.assertFalse(inputs.get("package_pypi", True))
                    self.assertFalse(inputs.get("reuse_by_tree", True))
                    self.assertEqual(inputs.get("retention_days"), 1)
                else:
                    # A fat build's artifacts keep the names every shipped download reads.
                    self.assertEqual(inputs.get("artifact_prefix", ""), "")
        # MACHINE_CHANNEL_THIN: the Cloud machine channel's own copy of the Linux targets, alone.
        # LINUX_X86_64_FIRST: one call per target, so the x86_64 point waits for no aarch64 leg.
        self.assertEqual(thin, [(SEED_WORKFLOW, "seed-x86_64"),
                                (SEED_WORKFLOW, "seed-aarch64"),
                                ("cmux-machine-channel.yml", "build-x86_64"),
                                ("cmux-machine-channel.yml", "build-aarch64")])
        plan = workflow(ROOT / ".github/workflows/cmux-machine-channel.yml")["jobs"]["plan"]
        self.assertIn('["machine_channel"]', "\n".join(str(st.get("run", "")) for st in plan["steps"]))

    def test_the_shipped_linux_binaries_come_from_the_fat_build(self):
        jobs = workflow(ROOT / ".github/workflows/cmux-tui-artifacts.yml")["jobs"]
        # Fat and every shipped Linux target: all on main and rc/**, Linux plus arm64 Mac elsewhere.
        target_set = jobs["build"]["with"]["target_set"]
        refs = PROFILE_REF.findall(target_set)
        self.assertEqual(refs, [("shipped", "target_set_main"), ("shipped", "target_set")])
        self.assertEqual(profiles()["shipped"]["target_set_main"], "macos")
        self.assertEqual(profiles()["shipped"]["target_set"], "macos-arm64")
        self.assertEqual(resolve(jobs["build"]["with"]["lto"]), "fat")
        # The shipped Linux targets: build-linux, fat, from shipped.linux_target_set.
        linux = jobs["build-linux"]["with"]
        self.assertEqual(PROFILE_REF.findall(linux["target_set"]), [("shipped", "linux_target_set")])
        self.assertEqual(profiles()["shipped"]["linux_target_set"], "linux")
        self.assertEqual(resolve(linux["lto"]), "fat")
        self.assertIn("build-linux", jobs["publish"]["needs"])
        # FALLBACK_STARTS_WHEN_BUILD_FAILS: the macOS fallback plan starts when build fails, not
        # after build-linux (a running Linux leg counts as not failed).
        self.assertNotIn("build-linux", jobs["darwin-fallback-plan"]["needs"])

    def test_only_the_early_channel_reads_thin_artifacts(self):
        readers = []
        for path in sorted((ROOT / ".github/workflows").glob("*.yml")):
            for name, job in (workflow(path).get("jobs") or {}).items():
                for step in (job.get("steps") or []) if isinstance(job, dict) else []:
                    # An artifact download (actions/download-artifact or gh run download) of a
                    # machine-channel-* name or pattern.
                    w = step.get("with") or {}
                    names = [str(w.get(k, "")) for k in ("name", "pattern")] if "download-artifact" in str(step.get("uses", "")) else []
                    names += re.findall(r"(?:--pattern|--name|-n)[ =]+[\"']?([^\s\"']+)", str(step.get("run", "")))
                    # cloud-machine-channel-journey.yml's machine-channel-journey-* artifacts are its own
                    # journey results (cmux#57007), not thin builds.
                    if any(n.startswith(MACHINE_PREFIX) and not n.startswith("machine-channel-journey-")
                           for n in names):
                        readers.append((path.name, name))
        self.assertEqual(readers, [("cmux-machine-channel.yml", "point-x86_64"),
                                   ("cmux-machine-channel.yml", "point-linux")])
        jobs = workflow(ROOT / ".github/workflows/cmux-machine-channel.yml")["jobs"]
        early = jobs["point-x86_64"]
        # LINUX_X86_64_FIRST: the x86_64 point waits for the x86_64 leg only: this run's build
        # (NO_SELF_WAITER) or the earlier push's, which the plan looked for once (TWIN_NO_WAITER).
        self.assertEqual(early["needs"], ["plan", "build-x86_64"])
        self.assertIn("needs.build-x86_64.result == 'success'", early["if"])
        # PR_HEAD_FAST_LANE: or the merged PR head's run, which the plan found; a pull request run points nothing.
        for job, twin, own in ((early, "plan.outputs.twin_x86_64_from", ""),
                               (jobs["point-linux"], "plan.outputs.twin_linux_from", "")):
            self.assertIn("needs.plan.outputs.from_run != ''", job["if"])
            self.assertIn(f"needs.{twin} != ''", job["if"])
            self.assertIn("github.event_name == 'push'", job["if"])
            # The ci-infra overlay is a separate same-run artifact, outside the thin-binary contract.
            downloads = [step for step in without_ci_infra_overlay(job["steps"])
                         if "download-artifact" in str(step.get("uses", ""))]
            run_ids = [step["with"].get("run-id") for step in downloads]
            self.assertEqual(run_ids, ["${{ needs.plan.outputs.from_run || needs.%s || %sgithub.run_id }}" % (twin, own)])
            # This run's own artifacts take no token (the runtime service, not REST: run 45730730942);
            # the merged PR head's or the twin's run takes the App token.
            tokens = [step["with"].get("github-token") for step in downloads]
            self.assertEqual(tokens, ["${{ (needs.plan.outputs.from_run != '' || needs.%s != '') && steps.app.outputs.token || '' }}" % twin])
        both = jobs["point-linux"]
        self.assertIn("build-x86_64", both["needs"])
        self.assertIn("build-aarch64", both["needs"])
        for job, pattern in ((early, "machine-channel-cmux-tui-x86_64-unknown-linux-musl"),
                             (both, "machine-channel-cmux-tui-*-unknown-linux-musl")):
            downloads = [step["with"]["pattern"] for step in without_ci_infra_overlay(job["steps"])
                         if "download-artifact" in str(step.get("uses", ""))]
            self.assertEqual(downloads, [pattern])
            run = "\n".join(str(step.get("run", "")) for step in job["steps"])
            # Its payload names cmux-tui/<sha>/machine/, never the shipped names.
            self.assertIn("--machine-path", run)
            self.assertIn("cmux-machine-linux-bytes.sh early", run)

    def test_the_build_workflow_refuses_thin_outside_the_channel_shape(self):
        jobs = workflow(ROOT / ".github/workflows/cmux-tui-build-package.yml")["jobs"]
        plan = next(step["run"] for step in jobs["plan-build"]["steps"] if step.get("id") == "targets")
        self.assertIn("scripts/ci/cmux_tui_select_targets.py", plan)
        script = (ROOT / "scripts/ci/cmux_tui_select_targets.py").read_text()
        self.assertIn('lto=thin needs a Linux target_set (linux, linux-x86_64, linux-aarch64), no packages and an artifact_prefix', script)
        inputs = workflow(ROOT / ".github/workflows/cmux-tui-build-package.yml")[True]["workflow_call"]["inputs"]
        self.assertEqual(inputs["lto"]["default"], "fat")
        self.assertEqual(inputs["artifact_prefix"]["default"], "")


class NightlyReleaseProfileTest(unittest.TestCase):
    """The shipped legs pin the largest packages to 16 codegen units, even with Cargo package overrides."""

    SCRIPT = ROOT / "scripts/ci/cmux-tui-release-profile.sh"

    def args(self, name):
        out = subprocess.run(["bash", "-c", 'source "$1" "$2" >/dev/null && printf "%s\n" ${CMUX_TUI_RELEASE_PROFILE_ARGV[@]+"${CMUX_TUI_RELEASE_PROFILE_ARGV[@]}"} && echo "ARGS=$CMUX_TUI_RELEASE_PROFILE_ARGS"',
                              "_", str(self.SCRIPT), name], capture_output=True, text=True)
        return out.returncode, out.stdout.splitlines()

    def test_release_adds_nothing(self):
        self.assertEqual(self.args("release"), (0, ["", "ARGS="]))

    def test_nightly_splits_every_giant_package_and_keeps_thin_lto(self):
        rc, lines = self.args("nightly")
        self.assertEqual(rc, 0)
        lib = tomllib.loads((ROOT / "cmux-tui/crates/cmux-tui-lib/Cargo.toml").read_text(encoding="utf-8"))
        self.assertEqual((lib["package"]["name"], lib["lib"]["name"]), ("cmux-tui-lib", "cmux_tui"))
        argv, quoted = lines[:-1], lines[-1]
        self.assertEqual(argv[0::2], ["--config"] * len(HEAVY_CRATES))
        self.assertEqual(sorted(argv[1::2]), sorted(f"profile.release.package.{name}.codegen-units=16" for name in HEAVY_CRATES))
        self.assertNotIn("lto", quoted)
        # The quoted string is the same arguments once bash evaluates it (cargo-groups.sh group commands).
        again = subprocess.run(["bash", "-c", f"printf '%s\\n' {quoted[len('ARGS='):]}"], capture_output=True, text=True)
        self.assertEqual(again.stdout.splitlines(), argv)

    def test_an_unknown_profile_is_refused(self):
        rc, _ = self.args("fast")
        self.assertEqual(rc, 2)

    def test_main_and_rc_build_the_nightly_profile_too(self):
        # Leo, 2026-12-08, before a release cut with dozens of builds: "if going to 16 lets us do that
        # We should". main, rc/** and the rc-dry/** dry run build the giants at 16 units like every other ref.
        shipped = profiles()["shipped"]
        self.assertEqual(shipped["release_profile_main"], "nightly")
        self.assertEqual(shipped["release_profile"], "nightly")
        jobs = workflow(ROOT / ".github/workflows/cmux-tui-artifacts.yml")["jobs"]
        for name in ("build", "build-linux", "build-linux-retry", "build-darwin-fallback"):
            with self.subTest(job=name):
                value = jobs[name]["with"]["release_profile"]
                self.assertEqual(PROFILE_REF.findall(value),
                                 [("shipped", "release_profile_main"), ("shipped", "release_profile")])
                self.assertTrue(value.startswith("${{ (github.ref == 'refs/heads/main' || (startsWith(github.ref, 'refs/heads/rc/') || (startsWith(github.ref, 'refs/heads/rc-dry/') || inputs.rc_dry == 'intel'))) && "), value)
        inputs = workflow(ROOT / ".github/workflows/cmux-tui-build-package.yml")[True]["workflow_call"]["inputs"]
        self.assertEqual(inputs["release_profile"]["default"], "release")

    def test_every_shipped_leg_reads_the_profile(self):
        build = (ROOT / ".github/workflows/cmux-tui-build-package.yml").read_text(encoding="utf-8")
        # The Linux musl legs and the macOS-on-Linux leg source the script; the Mac legs' script does.
        self.assertIn('source ../scripts/ci/cmux-tui-release-profile.sh "$RELEASE_PROFILE"', build)
        self.assertIn('source scripts/ci/cmux-tui-release-profile.sh "$RELEASE_PROFILE"', build)
        self.assertEqual(build.count("RELEASE_PROFILE: ${{ inputs.release_profile }}"), 4)
        self.assertIn("${CMUX_TUI_RELEASE_PROFILE_ARGS:-}", (ROOT / "scripts/ci/macos-cross.sh").read_text(encoding="utf-8"))
        mac = (ROOT / "scripts/ci/cmux-tui-mac-cargo-builds.sh").read_text(encoding="utf-8")
        self.assertIn('cmux-tui-release-profile.sh "${CMUX_TUI_RELEASE_PROFILE:-release}"', mac)
        self.assertIn("$CMUX_TUI_RELEASE_PROFILE_ARGS", mac)
        fast = (ROOT / "scripts/ci/nightly-steps/app-build-fast-cmux-tui.sh").read_text(encoding="utf-8")
        self.assertIn('["shipped"]["release_profile"]', fast)

    def test_tree_key_includes_the_release_profile_adapter(self):
        inputs = (ROOT / "scripts/cmux-next/cmux-tui-tree-inputs.txt").read_text(encoding="utf-8").splitlines()
        self.assertIn("blob scripts/ci/cmux-tui-release-profile.sh", inputs)


class BuildProfileSourceTest(unittest.TestCase):
    """What a tree build makes comes from the keyed profile file, not a workflow literal."""

    def test_artifacts_build_calls_read_the_profile_file(self):
        jobs = workflow(ROOT / ".github/workflows/cmux-tui-artifacts.yml")["jobs"]
        calls = {name: job.get("with") or {} for name, job in jobs.items()
                 if isinstance(job, dict) and job.get("uses") == BUILD_PACKAGE}
        self.assertEqual(sorted(calls), ["build", "build-darwin-fallback", "build-linux", "build-linux-retry", "build-windows"])
        keyed = profiles()
        # A fallback or retry builds the targets its plan found missing, under the same profile.
        planned_targets = {"build-darwin-fallback": "${{ needs.darwin-fallback-plan.outputs.target_set }}",
                           "build-linux-retry": "${{ needs.linux-retry-plan.outputs.target_set }}"}
        for name, inputs in calls.items():
            for key in BUILD_DEFINING:
                if key not in inputs:
                    continue
                value = str(inputs[key])
                with self.subTest(job=name, input=key):
                    if name in planned_targets and key == "target_set":
                        self.assertEqual(value, planned_targets[name])
                        continue
                    if key == "include_windows" and inputs[key] is False:
                        continue  # no Windows leg: those are build-windows' own call
                    refs = PROFILE_REF.findall(value)
                    self.assertTrue(refs, f"{name}.{key} is {value!r}: read it from {PROFILES_PATH.relative_to(ROOT)}")
                    # A condition may compare with literals (the ref picks a profile field);
                    # a literal as the value itself is a build setting the key does not see.
                    stripped = PROFILE_REF.sub("", value)
                    stripped = re.sub(r"(?:==|!=)\s*'[^']*'|startsWith\([^)]*\)", "", stripped)
                    self.assertNotRegex(stripped, r"'[^']*'",
                                        f"{name}.{key} mixes a literal into the profile read: {value!r}")
                    for profile, field in refs:
                        self.assertIn(field, keyed.get(profile, {}), f"{name}.{key} reads {profile}.{field}, which the file lacks")

    def test_the_profile_file_is_a_tree_key_input(self):
        inputs = (ROOT / "scripts/cmux-next/cmux-tui-tree-inputs.txt").read_text(encoding="utf-8").splitlines()
        self.assertIn("blob scripts/cmux-next/cmux-tui-build-profiles.json", inputs)


if __name__ == "__main__":
    unittest.main()
