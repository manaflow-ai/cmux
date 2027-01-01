#!/usr/bin/env python3
"""Check the iOS INTERNAL archive's verified mirror and persistent Swift package cache."""
from __future__ import annotations

import importlib.util
import os
import re
import subprocess
import tempfile
import unittest
from pathlib import Path

import yaml

_git_fixture_spec = importlib.util.spec_from_file_location(
    "git_fixture_env", Path(__file__).with_name("git_fixture_env.py")
)
git_fixture_env = importlib.util.module_from_spec(_git_fixture_spec)
_git_fixture_spec.loader.exec_module(git_fixture_env)

ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github/workflows/ios-internal-nightly.yml"
BUILD_SCRIPT = ROOT / "cmux-next-ios/scripts/testflight-build.sh"
ARCHIVE = yaml.safe_load(WORKFLOW.read_text())["jobs"]["archive"]
MIRROR_STEP = "Checkout from the verified fleet mirror"
GITHUB_STEP = "Checkout the commit"


def step(name: str) -> dict:
    return next(s for s in ARCHIVE["steps"] if s.get("name") == name)


class ArchiveCheckoutFromMirrorTest(unittest.TestCase):
    def setUp(self) -> None:
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.temp = Path(temp.name)
        (self.temp / "home").mkdir()
        (self.temp / "runner-temp").mkdir()
        self.env = git_fixture_env.fixture_env({
            "PATH": os.environ["PATH"], "HOME": str(self.temp / "home"),
            "GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1", "GIT_TERMINAL_PROMPT": "0",
            "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@t",
            "GIT_COMMITTER_NAME": "t", "GIT_COMMITTER_EMAIL": "t@t",
        })
        self.origin = self.temp / "origin"
        git_fixture_env.init_repo(self.origin, "-b", "main", env=self.env)
        self.commit({"README": "one\n", "cmux-next-ios/project.yml": "name: x\n"}, "first")
        self.sha = self.commit({"README": "two\n"}, "the build")
        self.fleet_git = self.temp / "fleet/git"
        self.fleet_git.mkdir(parents=True)
        self.mirror = self.fleet_git / "cmux.git"
        git_fixture_env.clone_repo(self.origin, self.mirror, "--mirror", env=self.env)
        (self.mirror / "glaeda-verified").write_text("ok\n")

    def git(self, cwd: Path, *args: str) -> str:
        result = subprocess.run(["git", *args], cwd=cwd, env=self.env, capture_output=True, text=True)
        if result.returncode != 0:
            self.fail(f"git {' '.join(args)}: exit {result.returncode}\n{result.stderr}")
        return result.stdout.strip()

    def commit(self, tree: dict[str, str], message: str) -> str:
        for name, text in tree.items():
            path = self.origin / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(text)
        self.git(self.origin, "add", "-A")
        self.git(self.origin, "commit", "-qm", message)
        return self.git(self.origin, "rev-parse", "HEAD")

    def run_step(self, sha: str | None = None, archive_paths: str = "/*\n",
                 repo_url: str = "https://127.0.0.1:9/manaflow-ai/cmux") -> tuple[subprocess.CompletedProcess, dict[str, str]]:
        script = self.temp / "runner-temp/mirror-checkout.sh"
        script.write_text(step(MIRROR_STEP)["run"])
        output = self.temp / "runner-temp/output"
        output.write_text("")
        env = dict(self.env)
        env.update({
            "SHA": sha or self.sha, "GITHUB_WORKSPACE": str(self.temp / "workspace"),
            "RUNNER_TEMP": str(self.temp / "runner-temp"), "GITHUB_OUTPUT": str(output),
            "GLAEDA_GIT_MIRROR_DIR": str(self.fleet_git), "ARCHIVE_PATHS": archive_paths,
            "REPO_URL": repo_url, "GH_TOKEN": "t0ken",
        })
        result = subprocess.run(["bash", str(script)], cwd=self.temp, env=env, capture_output=True, text=True, timeout=120)
        outputs: dict[str, str] = {}
        for line in output.read_text().splitlines():
            key, _, value = line.partition("=")
            outputs[key] = value
        return result, outputs

    def test_commit_checks_out_from_verified_mirror(self) -> None:
        result, outputs = self.run_step()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        directory = Path(outputs["directory"])
        self.assertEqual(self.git(directory, "rev-parse", "HEAD"), self.sha)
        self.assertEqual((directory / "README").read_text(), "two\n")
        self.assertEqual(self.git(directory, "remote", "get-url", "origin"), "https://127.0.0.1:9/manaflow-ai/cmux")

        newer = self.commit({"README": "three\n"}, "next build")
        self.git(self.mirror, "fetch", "-q", str(self.origin), "+refs/heads/*:refs/heads/*")
        result, outputs = self.run_step(newer)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.git(Path(outputs["directory"]), "rev-parse", "HEAD"), newer)

    def test_unverified_or_missing_mirror_falls_back(self) -> None:
        (self.mirror / "glaeda-verified").unlink()
        result, outputs = self.run_step()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertNotIn("directory", outputs)
        (self.mirror / "glaeda-verified").write_text("ok\n")
        (self.mirror / "glaeda-repair-pending").write_text("")
        result, outputs = self.run_step()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertNotIn("directory", outputs)

    def test_checkout_fallback_is_bounded(self) -> None:
        mirror = step(MIRROR_STEP)
        self.assertTrue(mirror.get("continue-on-error"))
        self.assertLessEqual(mirror["timeout-minutes"], 10)
        names = [s.get("name") for s in ARCHIVE["steps"]]
        self.assertLess(names.index(MIRROR_STEP), names.index(GITHUB_STEP))
        github = step(GITHUB_STEP)
        self.assertEqual(github["if"], "steps.kept.outputs.directory == ''")
        self.assertIn("--depth=1 --filter=blob:none", github["run"])
        self.assertIn("http.lowSpeedLimit=1", github["run"])
        self.assertIn("http.lowSpeedTime=60", github["run"])


class MirrorLacksTheCommitTest(ArchiveCheckoutFromMirrorTest):
    """Run 46341555105 (2026-11-30): the commit was pushed 25 s before dispatch, the mirror lacked it, and the
    GitHub checkout spent 126 s lazily fetching every blob. Now GitHub sends the commit, trees and new blobs only."""

    def setUp(self) -> None:
        super().setUp()
        self.git(self.origin, "config", "uploadpack.allowFilter", "true")
        self.git(self.origin, "config", "uploadpack.allowAnySHA1InWant", "true")
        self.kept = {f"app/kept{i}.swift": f"kept {i}\n" for i in range(20)}
        self.commit({**self.kept, "app/verify/skipped.txt": "skipped\n", "other/out.txt": "out\n"}, "kept files")
        self.git(self.mirror, "fetch", "-q", str(self.origin), "+refs/heads/*:refs/heads/*")
        self.new = self.commit({"app/new.swift": "brand new\n", "app/kept3.swift": "changed\n",
                                "other/out.txt": "out two\n"}, "just pushed")

    def run_new(self) -> tuple[subprocess.CompletedProcess, dict[str, str]]:
        self.paths = "/app/\n!/app/verify/**\n/README\n"
        return self.run_step(self.new, archive_paths=self.paths, repo_url=f"file://{self.origin}")

    def github_blobs(self, directory: Path) -> set[str]:
        blobs: set[str] = set()
        for promisor in (directory / ".git/objects/pack").glob("*.promisor"):
            listing = self.git(directory, "verify-pack", "-v", str(promisor.with_suffix(".idx")))
            blobs |= {line.split()[0] for line in listing.splitlines() if " blob " in line}
        return blobs

    def test_new_commit_takes_only_its_new_blobs_from_github(self) -> None:
        result, outputs = self.run_new()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("The mirror lacks", result.stdout)
        directory = Path(outputs["directory"])
        self.assertEqual(self.git(directory, "rev-parse", "HEAD"), self.new)
        self.assertEqual((directory / "app/new.swift").read_text(), "brand new\n")
        self.assertEqual((directory / "app/kept3.swift").read_text(), "changed\n")
        self.assertEqual((directory / "app/kept7.swift").read_text(), "kept 7\n")
        self.assertEqual((directory / "README").read_text(), "two\n")
        self.assertFalse((directory / "app/verify/skipped.txt").exists())
        self.assertFalse((directory / "other").exists())
        expected = {self.git(self.origin, "rev-parse", f"{self.new}:{p}") for p in ("app/new.swift", "app/kept3.swift")}
        self.assertEqual(self.github_blobs(directory), expected)
        self.assertFalse((directory / ".git/objects/info/alternates").exists())
        self.assertEqual(self.git(directory, "remote", "get-url", "origin"), f"file://{self.origin}")
        # The job owns every checked-out blob: none resolve through the mirror once it is gone.
        moved = self.temp / "moved"
        self.mirror.rename(moved)
        env = {**self.env, "GIT_NO_LAZY_FETCH": "1"}
        status = subprocess.run(["git", "diff", "--quiet", "HEAD"], cwd=directory, env=env, capture_output=True, text=True)
        self.assertEqual(status.returncode, 0, status.stderr)

    def test_unreachable_github_falls_back(self) -> None:
        result, outputs = self.run_step(self.new, archive_paths="/*\n", repo_url="file:///nonexistent/cmux")
        self.assertNotEqual(result.returncode, 0)
        self.assertNotIn("directory", outputs)
        stray = list((self.temp / "runner-temp").glob("ios-archive.*/.git/objects/info/alternates"))
        self.assertEqual(stray, [])

    def test_kept_step_uses_the_github_bounds(self) -> None:
        run = step(MIRROR_STEP)["run"]
        self.assertIn("http.lowSpeedLimit=1", run)
        self.assertIn("http.https://github.com/.extraheader=$auth", run)
        self.assertEqual(step(MIRROR_STEP)["env"]["GH_TOKEN"], "${{ github.token }}")


class ArchiveKeepsSwiftPackagesTest(unittest.TestCase):
    def test_fallback_keeps_package_clones_under_home(self) -> None:
        run = step("Archive")["run"]
        match = re.search(r'export CMUX_MOBILE_SPM_CACHE="([^"]+)"', run)
        self.assertIsNotNone(match, "the archive names a kept Swift package directory")
        self.assertNotIn("RUNNER_TEMP", match.group(1))
        self.assertTrue(match.group(1).startswith("$HOME/"))

    def test_fallback_keeps_cargo_target_under_home(self) -> None:
        run = step("Archive")["run"]
        match = re.search(r'export CMUX_MOBILE_RUST_TARGET="([^"]+)"', run)
        self.assertIsNotNone(match, "the archive names a kept cargo target directory")
        self.assertNotIn("RUNNER_TEMP", match.group(1))
        self.assertTrue(match.group(1).startswith("$HOME/"))
        text = BUILD_SCRIPT.read_text()
        self.assertIn("rust_target=${CMUX_MOBILE_RUST_TARGET:-$cache/cmux-mobile-rust-target}", text)
        self.assertIn('ln -s "$rust_target" "$work/src/cmux-next-ios/rust/target"', text)
        self.assertNotIn('ln -s "$cache/cmux-mobile-rust-target"', text)
        self.assertIn("CMUX_MOBILE_RUST_TARGET_MAX_GB", text)

    def test_build_script_resolves_from_kept_clones_before_network(self) -> None:
        text = BUILD_SCRIPT.read_text()
        self.assertIn("spm_cache=${CMUX_MOBILE_SPM_CACHE:-$cache/spm}", text)
        self.assertNotIn('-clonedSourcePackagesDirPath "$cache/spm"', text)
        self.assertEqual(text.count('-clonedSourcePackagesDirPath "$spm_cache"'), 5)
        kept = text.index('-skipPackageUpdates > "$out/logs/resolve.log"')
        network = text.index('for i in "${!resolve_waits[@]}"')
        self.assertLess(kept, network)
        self.assertLess(text.index("GIT_CONFIG_KEY_0=http.lowSpeedLimit"), kept)
        self.assertIn("early EOF", text[network:text.index("-disableAutomaticPackageResolution")])


class ResolveGoesDirectWhenTheGitProxyIsDownTest(unittest.TestCase):
    """Run 46063492254 (2026-11-27): every SwiftPM clone failed with "Failed to connect to 127.0.0.1 port 18434"
    (a fleet Mac's dead loopback git proxy) and the archive died after its xcframework build."""

    def run_resolve(self, fake: str) -> tuple[subprocess.CompletedProcess, Path]:
        text = BUILD_SCRIPT.read_text()
        block = text[text.index('mkdir -p "$spm_cache"'):text.index("args+=(-disableAutomaticPackageResolution)")]
        holder = tempfile.TemporaryDirectory()
        self.addCleanup(holder.cleanup)
        temp = Path(holder.name)
        (temp / "bin").mkdir()
        (temp / "logs").mkdir()
        xcodebuild = temp / "bin/xcodebuild"
        xcodebuild.write_text("#!/bin/bash\necho call >> \"$CALLS\"\n" + fake)
        xcodebuild.chmod(0o755)
        script = ("set -euo pipefail\nlog() { echo \"==> $*\"; }\ndie() { echo \"error: $*\" >&2; exit 1; }\n"
                  "sleep() { echo \"slept $1\" >> \"$CALLS\"; }\n" + block + "\necho resolved\n")
        env = git_fixture_env.fixture_env({"PATH": f"{temp / 'bin'}:/usr/bin:/bin", "CALLS": str(temp / "calls"),
                                           "out": str(temp), "spm_cache": str(temp / "spm"), "HOME": str(temp)})
        result = subprocess.run(["bash", "-c", script], env=env, capture_output=True, text=True, timeout=60)
        return result, temp / "calls"

    def test_a_refused_loopback_proxy_retries_direct_at_once(self) -> None:
        result, calls = self.run_resolve(
            'if [[ "${GIT_CONFIG_KEY_3:-}" == "http.https://github.com/.proxy" && -z "${GIT_CONFIG_VALUE_3-x}" ]]; then exit 0; fi\n'
            "echo \"fatal: unable to access 'https://github.com/apple/swift-asn1.git/': Failed to connect to 127.0.0.1 "
            'port 18434 after 0 ms: Couldn\'t connect to server"\nexit 1\n')
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("the git proxy is down; resolving direct", result.stdout)
        self.assertEqual(calls.read_text().split("\n").count("call"), 2)
        self.assertNotIn("slept", calls.read_text())

    def test_another_failure_keeps_the_proxy(self) -> None:
        result, calls = self.run_resolve('echo "error: no such product Foo"\nexit 1\n')
        self.assertNotEqual(result.returncode, 0)
        self.assertNotIn("resolving direct", result.stdout)
        self.assertEqual(calls.read_text().split("\n").count("call"), 1)


if __name__ == "__main__":
    unittest.main()
