#!/usr/bin/env python3
"""scripts/ci/nightly_pr_build.py and .github/workflows/nightly-pr-build.yml: the NIGHTLY's own app
compile and Rust helper builds on a pull request.

Holds: each helper is checked with the features and profile its Nightly build script passes; the route
sends a package or helper change to its build and a docs or test change to neither; the input keys
differ by arch and are stable; the Swift job runs check-release-compile.sh with --nightly as a fleet job.
"""

from __future__ import annotations

import json
import os
import re
import subprocess
import sys
import tempfile
import unittest
from unittest import mock
from pathlib import Path
# tests/git_fixture_env.py, loaded by path: `python3 -I` puts no script folder on sys.path.
import importlib.util as _git_fixture_importlib  # noqa: E402
from os import path as _git_fixture_path  # noqa: E402
_git_fixture_spec = _git_fixture_importlib.spec_from_file_location(
    "git_fixture_env", _git_fixture_path.join(_git_fixture_path.dirname(_git_fixture_path.abspath(__file__)), "git_fixture_env.py"))
git_fixture_env = _git_fixture_importlib.module_from_spec(_git_fixture_spec)
_git_fixture_spec.loader.exec_module(git_fixture_env)

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))

import nightly_pr_build as npb  # noqa: E402
import pr_router  # noqa: E402


def helper_crates() -> list[Path]:
    """Every crate a Nightly helper builds: each helper's crate and its path dependencies (normal and
    build, any target, workspace-inherited), never dev-dependencies."""
    import tomllib

    def workspace_deps(crate: Path) -> tuple[Path | None, dict]:
        for parent in crate.parents:
            manifest = parent / "Cargo.toml"
            if manifest.is_file():
                data = tomllib.loads(manifest.read_text())
                if "workspace" in data:
                    return parent, data["workspace"].get("dependencies", {})
            if parent == ROOT:
                break
        return None, {}

    starts = [ROOT / helper["dir"] for helper in npb.HELPER_RECIPES]
    for helper in npb.HELPER_RECIPES:
        args = helper["args"]
        if "--package" in args:
            starts.remove(ROOT / helper["dir"])
            starts.append(ROOT / helper["dir"] / "crates" / args[args.index("--package") + 1])
    seen: dict[Path, None] = {}
    stack = list(starts)
    while stack:
        crate = stack.pop().resolve()
        if crate in seen:
            continue
        seen[crate] = None
        data = tomllib.loads((crate / "Cargo.toml").read_text())
        workspace_root, inherited = workspace_deps(crate)
        tables = [data.get("dependencies", {}), data.get("build-dependencies", {})]
        for target in data.get("target", {}).values():
            tables += [target.get("dependencies", {}), target.get("build-dependencies", {})]
        for table in tables:
            for name, spec in table.items():
                if not isinstance(spec, dict):
                    continue
                if "path" in spec:
                    stack.append(crate / spec["path"])
                elif spec.get("workspace") and workspace_root and "path" in inherited.get(name, {}):
                    stack.append(workspace_root / inherited[name]["path"])
    return list(seen)


def helper_build_reads() -> dict[str, str]:
    """Repo files outside the helper crates that their build reads: include_str!/include_bytes!/#[path]
    literals in build.rs and src (test-only files left out) and "../" paths in build.rs, which build.rs
    joins to CARGO_MANIFEST_DIR. Maps each repo path to one file that reads it."""
    literal = re.compile(r'(?:include_str!|include_bytes!)\(\s*"([^"]+)"|#\[path\s*=\s*"([^"]+)"\]')
    relative = re.compile(r'"((?:\.\./)+[^"]+)"')
    reads: dict[str, str] = {}
    for crate in helper_crates():
        files = [crate / "build.rs"] if (crate / "build.rs").is_file() else []
        files += [path for path in sorted((crate / "src").rglob("*.rs"))
                  if not path.name.endswith(("tests.rs", "_test.rs"))
                  and "tests" not in path.relative_to(crate).parts]
        for path in files:
            text = path.read_text(errors="replace")
            found = [path.parent / (m.group(1) or m.group(2)) for m in literal.finditer(text)]
            if path.name == "build.rs":
                found += [crate / m.group(1) for m in relative.finditer(text)]
            for target in found:
                target = target.resolve()
                if target.is_relative_to(ROOT) and target.exists():
                    reads.setdefault(target.relative_to(ROOT).as_posix(), path.relative_to(ROOT).as_posix())
    return reads


class HelpersMatchBuildScripts(unittest.TestCase):
    def test_each_helper_matches_its_build_script(self) -> None:
        for helper in npb.HELPERS:
            with self.subTest(helper=helper["name"]):
                script = (ROOT / helper["script"]).read_text()
                self.assertTrue((ROOT / helper["dir"] / "Cargo.toml").is_file(), helper["dir"])
                for name, value in helper["profile"].items():
                    self.assertIn(f"{name}={value}", script)
                profile = re.search(r"^size_profile=\(([^)]*)\)", script, re.M)
                if profile:
                    self.assertEqual(sorted(profile.group(1).split()),
                                     sorted(f"{k}={v}" for k, v in helper["profile"].items()))
                args = helper["args"]
                if "--features" in args:
                    features = args[args.index("--features") + 1]
                    self.assertIn(f'features="{features}"', script)
                    self.assertIn('--features "$features"', script)
                for flag in ("--bin", "--package"):
                    if flag in args:
                        self.assertIn(f"{flag} {args[args.index(flag) + 1]}", script)
                if "--no-default-features" in args:
                    self.assertIn("--no-default-features", script)


class HelperExecution(unittest.TestCase):
    @staticmethod
    def _cargo(status: int) -> mock.Mock:
        return mock.Mock(stdout=iter(["Finished\n"]), wait=mock.Mock(return_value=status))

    def test_runs_each_helper_and_returns_success(self) -> None:
        # The helpers run concurrently through Popen (cmux-infra#3924), each in its own Cargo workspace, with the
        # release profile its Nightly build script sets.
        with mock.patch.object(npb.subprocess, "Popen", side_effect=lambda *a, **k: self._cargo(0)) as popen:
            self.assertEqual(npb.run_helpers(ROOT), 0)
        self.assertEqual(popen.call_count, len(npb.HELPERS))
        self.assertEqual({call.kwargs["cwd"] for call in popen.call_args_list},
                         {ROOT / helper["dir"] for helper in npb.HELPERS})
        by_dir = {call.kwargs["cwd"]: call for call in popen.call_args_list}
        for helper in npb.HELPERS:
            call = by_dir[ROOT / helper["dir"]]
            self.assertEqual(call.args[0], ["cargo", "check", "--locked", "--release", *helper["args"]])
            for name, value in helper["profile"].items():
                self.assertEqual(call.kwargs["env"][name], value)

    def test_one_failing_helper_fails_the_run_and_the_others_still_run(self) -> None:
        failing = npb.HELPERS[0]["dir"]
        with mock.patch.object(npb.subprocess, "Popen",
                               side_effect=lambda *a, **k: self._cargo(101 if k["cwd"] == ROOT / failing else 0)) as popen:
            self.assertEqual(npb.run_helpers(ROOT), 1)
        self.assertEqual(popen.call_count, len(npb.HELPERS))


class Route(unittest.TestCase):
    def test_package_source_routes_swift_only(self) -> None:
        self.assertEqual(npb.route(["Packages/macOS/CmuxNext/Sources/CmuxNext/App.swift"]),
                         {"swift": True, "helpers": False})

    def test_helper_crate_routes_helpers_only(self) -> None:
        self.assertEqual(npb.route(["cmux-tui/crates/cmux-rd-host/src/main.rs"]),
                         {"swift": False, "helpers": True})

    def test_tests_and_docs_route_nothing(self) -> None:
        self.assertEqual(npb.route(["docs/ci/landing.md", "Packages/macOS/CmuxNext/Tests/X/YTests.swift"]),
                         {"swift": False, "helpers": False})

    def test_own_files_route_both(self) -> None:
        self.assertEqual(npb.route([npb.WORKFLOW]), {"swift": True, "helpers": True})
        self.assertEqual(npb.route(["scripts/ci/nightly_pr_build.py"]), {"swift": True, "helpers": True})

    def test_trunk_only_starts_on_no_pull_request_unless_per_pr(self) -> None:
        # The tip's coalesced push runs it; no PR head starts it (land's ask, the train's tip) unless the switch is 1.
        name = "nightly-pr-build.yml"
        callees = pr_router.load_manifest()
        self.assertTrue(callees[name].get("trunk_only"))
        repo = {"full_name": "manaflow-ai/cmux"}
        pr = {"draft": False, "head": {"repo": repo}, "base": {"ref": "feat-cmux-next", "repo": repo},
              "labels": [{"name": "ready-to-land"}]}
        tip = {**pr, "head": {"repo": repo, "ref": pr_router.TRAIN_TIP}}
        for event in ({"action": "labeled", "label": {"name": "ready-to-land"}, "pull_request": pr},
                      {"action": "labeled", "label": {"name": "full-ci"}, "pull_request": pr},
                      {"action": "synchronize", "pull_request": tip},
                      {"action": "opened", "pull_request": {**pr, "labels": []}}):
            tier = pr_router.head_tier.tier("pull_request", event, land_switch="1", land_full_switch="0")
            for per_pr, at_land in (("0", "1"), ("", "0"), ("1", "1")):
                env = {"CI_NIGHTLY_PR_BUILD_AT_LAND": at_land}
                if per_pr:
                    env["CI_NIGHTLY_PR_BUILD_PER_PR"] = per_pr
                with self.subTest(action=event["action"], per_pr=per_pr), mock.patch.dict(os.environ, env):
                    if not per_pr:
                        os.environ.pop("CI_NIGHTLY_PR_BUILD_PER_PR", None)
                    start, why = pr_router.route(event, callees, [npb.WORKFLOW], decided=tier)
                    if per_pr != "1":
                        self.assertNotIn(name, start)
                        self.assertIn("trunk only", why[name])
        router = (ROOT / ".github/workflows/pr-router.yml").read_text()
        self.assertIn("CI_NIGHTLY_PR_BUILD_PER_PR: ${{ vars.CI_NIGHTLY_PR_BUILD_PER_PR || '0' }}", router)

    def test_tip_push_runs_once_per_window_from_the_last_tested_tip(self) -> None:
        text = (ROOT / npb.WORKFLOW).read_text()
        self.assertRegex(text, r"on:\n  push:\n    branches: \[feat-cmux-next\]\n  workflow_call:")
        coalesce = re.search(r"^  coalesce:\n((?:    .*\n|\n)*?)(?=^  [a-z])", text, re.M).group(1)
        self.assertIn("uses: ./.github/workflows/base-coalesce.yml", coalesce)
        self.assertIn("key: nightly-pr-build", coalesce)
        self.assertIn("hold_minutes: 30", coalesce)
        self.assertIn("vars.CI_NIGHTLY_PR_BUILD_COALESCE", coalesce)
        route = re.search(r"^  route:\n((?:    .*\n|\n)*?)(?=^  [a-z#])", text, re.M).group(1)
        # The route waits for the coalesce window and for the ci-stable scripts/ci it lays (RFD 0284, #79189).
        self.assertIn("needs: [ci-infra-overlay, coalesce]", route)
        self.assertIn("needs.coalesce.outputs.run != 'false'", route)
        self.assertIn("needs.coalesce.outputs.base", route)
        # A tip push builds and reports on its own sha; no step reads only the pull request's head.
        self.assertNotRegex(text, r"github\.event\.pull_request\.head\.sha \}\}")

    def test_helper_job_uses_a_sparse_source_checkout(self) -> None:
        text = (ROOT / npb.WORKFLOW).read_text()
        helpers = text.split("\n  helpers:\n", 1)[1]
        checkout = helpers.split("\n      - name: Use the merge ref's Nightly driver", 1)[0]
        self.assertIn("filter: blob:none", checkout)
        self.assertIn("sparse-checkout-cone-mode: false", checkout)
        for path in ("/.cargo/", "/cmux-tui/", "/cmux-next-ios/rust/", "/Native/OptChat/", "/scripts/"):
            self.assertIn(f"            {path}", checkout)

    def test_helper_sparse_checkout_holds_every_file_the_helpers_compile_in(self) -> None:
        # A file outside the sparse set that a helper crate reads at build time (include_str!, #[path], a
        # build.rs path) is missing on the runner: cmux-motion's build.rs panicked on design-tokens.json.
        text = (ROOT / npb.WORKFLOW).read_text()
        helpers = text.split("\n  helpers:\n", 1)[1]
        checkout = helpers.split("\n      - name: Use the merge ref's Nightly driver", 1)[0]
        block = checkout.split("sparse-checkout: |\n", 1)[1]
        patterns = [line.strip() for line in block.splitlines()
                    if line.startswith("            /")]
        self.assertTrue(patterns)

        def covered(path: str) -> bool:
            return any(path.startswith(pattern[1:]) if pattern.endswith("/") else path == pattern[1:]
                       for pattern in patterns)

        reads = helper_build_reads()
        self.assertIn("plans/cmux-next/spec-proposals/visuals/design-tokens.json", reads)
        missing = sorted(f"{path} (read by {reads[path]})" for path in reads if not covered(path))
        self.assertEqual(missing, [], "add these to the helpers job's sparse-checkout")

    def test_landing_routes_changed_inputs_without_the_full_tier(self) -> None:
        name = "nightly-pr-build.yml"
        # The per-PR path (CI_NIGHTLY_PR_BUILD_PER_PR=1) keeps the land-ask rule below.
        patch = mock.patch.dict(os.environ, {"CI_NIGHTLY_PR_BUILD_PER_PR": "1"})
        patch.start()
        self.addCleanup(patch.stop)
        callees = pr_router.load_manifest()
        repo = {"full_name": "manaflow-ai/cmux"}
        pr = {"draft": False, "head": {"repo": repo}, "base": {"ref": "feat-cmux-next", "repo": repo},
              "labels": [{"name": "ready-to-land"}]}
        # The land handoff starts it; a push of a labelled PR waits for land's ask unless the switch is 0.
        for action, at_land, starts in (("labeled", "1", True), ("synchronize", "1", False),
                                        ("labeled", "0", True), ("synchronize", "0", True)):
            event = {"action": action, "label": {"name": "ready-to-land"}, "pull_request": pr}
            tier = pr_router.head_tier.tier("pull_request", event, land_switch="1", land_full_switch="0")
            self.assertTrue(pr_router.head_tier.land_affected(tier))
            for path, expected in ((npb.WORKFLOW, starts), ("Packages/macOS/CmuxNext/Sources/X.swift", starts),
                                   ("docs/readme.md", False)):
                with self.subTest(action=action, at_land=at_land, path=path), \
                        mock.patch.dict(os.environ, {"CI_NIGHTLY_PR_BUILD_AT_LAND": at_land}):
                    start, why = pr_router.route(event, callees, [path], decided=tier)
                    self.assertEqual(name in start, expected, why[name])
        # full-ci (a lane VM's handoff pulse) is land's ask too; the merge train's tip builds on its push.
        event = {"action": "labeled", "label": {"name": "full-ci"}, "pull_request": pr}
        tier = pr_router.head_tier.tier("pull_request", event, land_switch="1", land_full_switch="0")
        self.assertIn(name, pr_router.route(event, callees, [npb.WORKFLOW], decided=tier)[0])
        tip = {**pr, "head": {"repo": repo, "ref": pr_router.TRAIN_TIP}}
        event = {"action": "synchronize", "pull_request": tip}
        tier = pr_router.head_tier.tier("pull_request", event, land_switch="1", land_full_switch="0")
        if pr_router.head_tier.land_affected(tier):
            self.assertIn(name, pr_router.route(event, callees, [npb.WORKFLOW], decided=tier)[0])
        for changes in ({"draft": True}, {"labels": []}):
            event = {"action": "synchronize", "pull_request": {**pr, **changes}}
            tier = pr_router.head_tier.tier("pull_request", event, land_switch="1", land_full_switch="0")
            start, _ = pr_router.route(event, callees, [npb.WORKFLOW], decided=tier)
            self.assertNotIn(name, start)

    def test_outer_router_admits_compile_and_helper_inputs(self) -> None:
        config = pr_router.load_manifest()["nightly-pr-build.yml"]
        for root in npb.HELPER_INPUTS:
            path = root + "/action.yml" if (ROOT / root).is_dir() else root
            self.assertTrue(npb.route([path])["helpers"], path)
            self.assertTrue(pr_router.matches_filter(config, [path]) and pr_router.affects(config, [path]), path)
        for pattern in (*npb.SWIFT_INPUTS, *npb.job_input_fingerprint.route.MAC_RELEASE_INPUTS):
            path = pattern.replace("*", "Example")
            self.assertTrue(npb.route([path])["swift"], path)
            self.assertTrue(pr_router.matches_filter(config, [path]) and pr_router.affects(config, [path]), path)


class Record(unittest.TestCase):
    """A detached compile's green verdict saves the key the compile job looks up (#62619 stopped saving it)."""

    def test_recorder_key_matches_the_compile_job_key(self) -> None:
        key = npb.keys("HEAD")["arm64"]
        self.assertTrue(key.startswith("nightly-pr-build-arm64-"))
        self.assertEqual(key, json.loads(subprocess.check_output(
            [sys.executable, str(ROOT / "scripts/ci/nightly_pr_build.py"), "keys", "--rev", "HEAD"],
            text=True, cwd=ROOT).split("keys=", 1)[1].splitlines()[0])["arm64"])


class Keys(unittest.TestCase):
    def test_keys_differ_by_arch_and_are_stable(self) -> None:
        first = npb.keys("HEAD")
        self.assertEqual(sorted(first), sorted([*npb.ARCHS, "helpers"]))
        self.assertTrue(first["arm64"].startswith("nightly-pr-build-arm64-"))
        self.assertEqual(len(set(first.values())), len(first))
        self.assertEqual(first, npb.keys("HEAD"))

    def test_source_head_can_predate_the_merge_ref_recipe(self) -> None:
        # Keep this fixture independent of the checkout depth. The source commit has neither the
        # reusable workflow nor the driver, while the merge-ref recipe adds both.
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            for args in (("git", "init", "-q"), ("git", "config", "user.email", "test@example.com"),
                         ("git", "config", "user.name", "Nightly test")):
                subprocess.run([*args, str(root)] if args[1] == "init" else [*args], cwd=root,
                               check=True, capture_output=True)
            (root / "README").write_text("source\n")
            subprocess.run(["git", "add", "README"], cwd=root, check=True, capture_output=True)
            subprocess.run(["git", "commit", "-qm", "source"], cwd=root, check=True, capture_output=True)
            source = subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=root, text=True).strip()
            (root / ".github/workflows").mkdir(parents=True)
            (root / "scripts/ci").mkdir(parents=True)
            (root / ".github/workflows/nightly-pr-build.yml").write_text("on: workflow_call\n")
            (root / "scripts/ci/nightly_pr_build.py").write_text("# trusted recipe\n")
            subprocess.run(["git", "add", "."], cwd=root, check=True, capture_output=True)
            subprocess.run(["git", "commit", "-qm", "recipe"], cwd=root, check=True, capture_output=True)
            recipe = subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=root, text=True).strip()
            keys = npb.keys(source, root, recipe_rev=recipe)
        self.assertEqual(sorted(keys), sorted([*npb.ARCHS, "helpers"]))
        self.assertTrue(all(keys.values()))


class Workflow(unittest.TestCase):
    def test_archs_are_slices_the_default_ffi_release_builds(self) -> None:
        # The app links the pinned CCmuxAppFFI xcframework; an arch it lacks fails every link
        # (run 46060630916 job 140714069102: x86_64 against the arm64-only pin).
        self.assertLessEqual(set(npb.ARCHS), self.released_archs(),
                             "nightly_pr_build.ARCHS asks for an arch the pinned FFI lacks")

    @staticmethod
    def released_archs() -> set[str]:
        release = (ROOT / ".github/workflows/app-ffi-release.yml").read_text()
        match = re.search(r"^\s*CMUX_APP_FFI_ARCHS: ([a-z0-9_,]+)\s*$", release, re.M)
        assert match, "app-ffi-release.yml CMUX_APP_FFI_ARCHS is no longer one literal arch list"
        return set(match.group(1).split(","))

    def test_every_ffi_release_is_universal_so_an_intel_release_links(self) -> None:
        # Leo, 2026-12-04: "we do want intel capale for release tho". An arm64-only release failed every
        # x86_64 Release link (cmux PR #62655, compile-check step a4d0b380 on aws-m4pro-2, exit 65:
        # "found architecture 'arm64', required architecture 'x86_64'"). Every release, push or dispatch,
        # builds, checks, publishes and re-pins both slices; nothing gates the publish on an input.
        release = (ROOT / ".github/workflows/app-ffi-release.yml").read_text()
        self.assertEqual(self.released_archs(), {"arm64", "x86_64"})
        self.assertIn("rustup target add aarch64-apple-darwin x86_64-apple-darwin", release)
        self.assertIn("FFI_ARCHS: arm64 x86_64", release)
        self.assertEqual(re.findall(r"FFI_SLICE: (\S+)", release), ["macos-arm64_x86_64", "macos-arm64_x86_64"])
        self.assertIn("XC_TARGETS: aarch64-apple-darwin x86_64-apple-darwin", release)
        self.assertNotIn("inputs.universal", release)

    def test_keys_prints_the_matrix_archs(self) -> None:
        out = subprocess.run([sys.executable, str(ROOT / "scripts/ci/nightly_pr_build.py"), "keys", "--rev", "HEAD"],
                             cwd=ROOT, check=True, capture_output=True, text=True).stdout
        archs = [line for line in out.splitlines() if line.startswith("archs=")]
        self.assertEqual(archs, ["archs=" + json.dumps(list(npb.ARCHS), separators=(",", ":"))])

    def test_swift_job_is_the_nightly_compile_as_a_fleet_job(self) -> None:
        text = (ROOT / npb.WORKFLOW).read_text()
        self.assertIn("--script scripts/cmux-next/check-release-compile.sh", text)
        self.assertIn("--arg=--nightly", text)
        self.assertIn("arch: ${{ fromJSON(needs.route.outputs.archs) }}", text)
        self.assertIn("archs: ${{ steps.keys.outputs.archs }}", text)
        # One arch's red cancels the other arch's wait (the reds are arch-independent).
        self.assertIn("fail-fast: true", text)
        # A cancelled arch cancels its fleet step too, so it does not build for nobody.
        self.assertIn(
            "if: ${{ cancelled() && steps.cache.outputs.cache-hit != 'true' && steps.verdict.outputs.passed != 'true' }}", text
        )
        self.assertIn('"$client" cancel "$step" --reason "nightly pr build: job cancelled"', text)
        self.assertIn("arm64", npb.ARCHS)
        # The gateway runner refuses any job whose id does not end in -fleet.
        gateway = re.findall(r"^  ([a-z0-9_-]+):\n(?:    .*\n)*?    runs-on: .*'mac-gateway'", text, re.M)
        self.assertTrue(gateway)
        for job in gateway:
            self.assertTrue(job.endswith("-fleet"), job)
        self.assertIn("69|75|124)", text)
        for name in re.findall(r"^    name: (.*)$", text, re.M):
            self.assertIn("(advisory)", name)

    def test_release_compile_nightly_applies_size_opt(self) -> None:
        text = (ROOT / "scripts/cmux-next/check-release-compile.sh").read_text()
        self.assertIn("swift-size-opt.sh", text)
        self.assertIn("nightly-swift-defines.sh", text)

    def test_gateway_job_keeps_the_runner_fallback_reachable(self) -> None:
        text = (ROOT / npb.WORKFLOW).read_text()
        match = re.search(r"(?ms)^  swift-fleet:\n(.*?)(?=^  [A-Za-z0-9_-]+:\n|\Z)", text)
        self.assertIsNotNone(match)
        # route runs past a skipped coalesce job (#63705), so the gate also says !cancelled() and route succeeded
        # (tests/test_ci_needs_skip_propagation.py, #63984).
        self.assertIn(
            "if: ${{ !cancelled() && needs.route.result == 'success' && needs.route.outputs.swift == 'true' }}",
            match.group(1),
        )
        # The fleet controller is tailnet-only: the job stays on the gateway label, never a variable.
        self.assertIn("|| 'mac-gateway' }}", match.group(1))
        self.assertNotIn("vars.", re.search(r"runs-on: (.*)", match.group(1)).group(1))

    def test_queue_wait_is_bounded_and_an_unstarted_step_is_cancelled(self) -> None:
        # Leo, 2026-11-25: "Ok well we can't be letting important rfds like that take breaks unless I put in
        # fleet wide pauses, esp when this is stuff that materially improves the app". A 3600 s queue wait held a
        # Mac mini gateway runner for an hour per arch and gave no verdict (36 of 102 jobs, 2026-11-27).
        text = (ROOT / npb.WORKFLOW).read_text()
        match = re.search(r'QUEUE_WAIT_S: "(\d+)"', text)
        self.assertIsNotNone(match)
        self.assertLessEqual(int(match.group(1)), 1200)
        self.assertIn('--queue-timeout "$QUEUE_WAIT_S"', text)
        self.assertNotRegex(text, r"--queue-timeout [0-9]{4,}")
        self.assertIn('"$client" cancel "$step"', text)
        timeout = re.search(r"(?ms)^  swift-fleet:\n.*?timeout-minutes: (\d+)", text)
        self.assertIsNotNone(timeout)
        self.assertLessEqual(int(timeout.group(1)), 90)

    def test_swift_job_detaches_and_the_fleet_posts_the_verdict(self) -> None:
        # Leo, 2026-11-27: "de facto, im asking for 99% fewer minutes of ci time, period." The job held a runner
        # ~20 min per arch while its step sat queued (run 46030977376 job 140614747339), ~20k runner-min/day.
        text = (ROOT / npb.WORKFLOW).read_text()
        self.assertIn("DETACH: ${{ vars.CI_NIGHTLY_PR_BUILD_DETACH || '1' }}", text)
        self.assertIn('detach=(--report-check "$REPORT_CHECK" --detach)', text)
        self.assertIn('${detach[@]+"${detach[@]}"}', text)  # empty-array safe under set -u on macOS bash 3.2
        name = re.search(r"REPORT_CHECK: (.*)$", text, re.M)
        self.assertIsNotNone(name)
        self.assertIn("(advisory)", name.group(1))
        # report_check.go reportCheckName, with the matrix expression standing in for the arch.
        self.assertRegex(name.group(1).replace("${{ matrix.arch }}", "arm64"), r"^[A-Za-z0-9][A-Za-z0-9 ._()/:+-]{0,99}$")


    def test_a_head_whose_fleet_verdict_passed_is_not_compiled_again(self) -> None:
        # Leo, 2026-11-27: "we should probably just get these cuts in asap and stuff". A detached run never
        # records the input-key pass, so a ready-to-land or full-ci re-run on the same head compiled it again:
        # 17 of 74 head-arch pairs, 392 of 1,468 job-min (20:05-21:34Z). A success verdict is the pass.
        text = (ROOT / npb.WORKFLOW).read_text()
        job = text.split("\n  swift-fleet:\n", 1)[1].split("\n  helpers:\n", 1)[0]
        self.assertIn("    permissions:\n      checks: read\n", job)
        self.assertIn("/commits/$SHA/check-runs?check_name=$name&filter=all", job)
        self.assertIn('r.get("conclusion") == "success"', job)
        verdict = job.index("id: verdict")
        compile_ = job.index("id: compile")
        self.assertLess(verdict, compile_)
        self.assertIn(
            "if: ${{ steps.cache.outputs.cache-hit != 'true' && steps.verdict.outputs.passed != 'true' }}", job
        )
        self.assertIn("if: ${{ steps.compile.outputs.passed == 'true' || steps.verdict.outputs.passed == 'true' }}", job)
        # The caller grants what the callee asks for (check_reusable_workflow_permissions.py).
        router = (ROOT / ".github/workflows/pr-router.yml").read_text()
        caller = router.split("\n  nightly-pr-build:\n", 1)[1].split("\n\n", 1)[0]
        self.assertIn("      checks: read", caller)

if __name__ == "__main__":
    unittest.main()
