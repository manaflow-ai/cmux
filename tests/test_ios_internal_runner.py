#!/usr/bin/env python3
"""The iPhone INTERNAL archive asks for what it needs and the fleet scheduler places it.

No job waits on one reserved machine (Leo, 2026-10-24). The archive used to run a
picker job first (scripts/ci/ios_internal_runner.py) to prefer a dedicated mini;
CI v2 deletes it: runs-on states cmux-mac + xcode-27.2 and the controller picks
the host (Kumquat: "make the controller place these jobs, with each workflow
asking only for resources and the controller choosing the host").
"""

from __future__ import annotations

import base64
import contextlib
import datetime as dt
import gzip
import io
import json
import os
import re
import subprocess
import sys
import tempfile
import time
import unittest
from unittest import mock
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))
sys.path.insert(0, str(ROOT / "tests"))

import workflow_jobs  # noqa: E402

# tests/git_fixture_env.py, loaded by path: `python3 -I` puts no script folder on sys.path.
import importlib.util as _git_fixture_importlib  # noqa: E402
from os import path as _git_fixture_path  # noqa: E402
_git_fixture_spec = _git_fixture_importlib.spec_from_file_location(
    "git_fixture_env", _git_fixture_path.join(_git_fixture_path.dirname(_git_fixture_path.abspath(__file__)), "git_fixture_env.py"))
git_fixture_env = _git_fixture_importlib.module_from_spec(_git_fixture_spec)
_git_fixture_spec.loader.exec_module(git_fixture_env)

WORKFLOW = ROOT / ".github" / "workflows" / "ios-internal-nightly.yml"


class Workflow(unittest.TestCase):
    def test_runs_on_states_resources_and_no_picker(self) -> None:
        jobs = yaml.load(WORKFLOW.read_text(encoding="utf-8"), Loader=yaml.BaseLoader)["jobs"]
        self.assertNotIn("pick-archive-runner", jobs)
        archive = jobs["archive"]
        cells = workflow_jobs.runs_on_cells(archive)
        self.assertIsNotNone(cells, "archive: runs-on reads a matrix value nothing resolves")
        self.assertEqual(len(cells), 1, cells)
        (runs_on,) = cells
        self.assertNotIn("CI_IOS_INTERNAL_RUNNER", runs_on)
        self.assertNotIn("needs.", runs_on)
        # The archive must land on an Xcode 27 Mac: plain cmux-mac took 26.6-only Macs.
        self.assertTrue(runs_on.rstrip("} ").endswith(
            "|| fromJSON('[\"cmux-mac\",\"xcode-27.2\"]')"), runs_on)
        self.assertIn("!cancelled()", archive["if"])


class ArchiveSource(unittest.TestCase):
    def test_same_commit_full_remote_sparse_remote_and_verified_mirror(self):
        archive = yaml.safe_load(WORKFLOW.read_text())["jobs"]["archive"]
        steps = {step.get("name"): step for step in archive["steps"]}
        kept = steps["Checkout from the verified fleet mirror"]["run"]
        cold = steps["Checkout the commit"]["run"]
        patterns = archive["env"]["ARCHIVE_PATHS"]
        self.assertIn('git sparse-checkout set --no-cone --stdin <<< "$ARCHIVE_PATHS"', cold)
        self.assertIn("--filter=blob:none", cold)
        # #61052 (Leo): every checkout fetch aborts at 1 B/s for 60 s, bounded and retried.
        self.assertIn("http.lowSpeedLimit=1 ", cold)
        self.assertIn("http.lowSpeedTime=60", cold)
        self.assertIn("for wait in 0 10 30 60 120", cold)
        self.assertIn("git checkout -q --force --detach \"$SHA\"", cold)
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            def git(cwd, *args, input=None):
                return subprocess.check_output(["git", *args],
                                               cwd=cwd, text=True, input=input).strip()

            git(root, "init", "-q", "seed")
            seed = root / "seed"
            input_file = "cmux-next-ios/App/Info.plist"
            catalog = "cmux-next-ios/verify/nested/example.xcstrings"
            media = "cmux-next-ios/verify/nested/recording.mp4"
            # The source step's own list (testflight-build.sh `paths=(...)`), read here rather than copied: #67207 added
            # two files to it that a hand-kept copy lacked, and the step's `ls-files --error-unmatch` failed on them.
            listed = re.search(r"^paths=\((.*?)\)", (ROOT / "cmux-next-ios/scripts/testflight-build.sh").read_text(),
                               re.M | re.S)
            build_inputs = [name if (ROOT / name).is_file() else f"{name}/input"
                            for name in listed.group(1).split() if name != "cmux-next-ios"]
            for name in [input_file, catalog, media, "web/unrelated.bin", ".gitmodules", *build_inputs]:
                path = seed / name
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_bytes(os.urandom(2**20) if name.endswith((".bin", ".mp4")) else b"")
            git(seed, "add", ".")
            git(seed, "-c", "user.name=test", "-c", "user.email=test@example.org", "commit", "-qm", "fixture")
            sha = git(seed, "rev-parse", "HEAD")
            mirror = root / "cmux.git"
            git_fixture_env.clone_repo("seed", mirror, "--bare", cwd=root)
            marker = mirror / "glaeda-verified"
            output = root / "output"
            env = dict(os.environ, ARCHIVE_PATHS=patterns, SHA=sha, RUNNER_TEMP=tmp,
                       GITHUB_OUTPUT=str(output), GLAEDA_GIT_MIRROR_DIR=tmp, REPO_URL="https://invalid.example/cmux")
            def warm():
                output.write_text("")
                subprocess.run(["bash", "-c", kept], cwd=root, env=env, check=True)
                return output.read_text().strip()
            self.assertEqual(warm(), "")
            marker.touch()
            (mirror / "glaeda-repair-pending").touch()
            self.assertEqual(warm(), "")
            (mirror / "glaeda-repair-pending").unlink()
            # #69216: a commit the mirror lacks takes its commit and trees from GitHub. When that fetch fails the
            # step fails (it is continue-on-error) with no directory, so "Checkout the commit" takes over.
            env["SHA"] = "1" * 40
            env["GH_TOKEN"] = "unused"
            output.write_text("")
            miss = subprocess.run(["bash", "-c", kept], cwd=root, env=env, capture_output=True, text=True)
            self.assertNotEqual(miss.returncode, 0, miss.stdout)
            self.assertIn(f"could not fetch {env['SHA']} from GitHub", miss.stdout)
            self.assertEqual(output.read_text().strip(), "")
            env["SHA"] = sha
            for mode in ("full", "sparse", "mirror"):
                start = time.monotonic()
                if mode == "mirror":
                    result = warm()
                    self.assertTrue(result.startswith("directory="), result)
                    src = Path(result.split("=", 1)[1])
                    self.assertEqual(git(src, "remote", "get-url", "origin"), env["REPO_URL"])
                    self.assertFalse((src / ".git/objects/info/alternates").exists())
                else:
                    src = root / mode
                    git(root, "init", "-q", mode)
                    git(src, "remote", "add", "origin", mirror.as_uri())
                    git(src, "config", "remote.origin.uploadpack", "git -c uploadpack.allowFilter=true upload-pack")
                    args = []
                    if mode == "sparse":
                        git(src, "sparse-checkout", "set", "--no-cone", "--stdin", input=patterns)
                        args.append("--filter=blob:none")
                    git(src, "fetch", "-q", "--depth=1", "--no-tags", *args, "origin", sha)
                    git(src, "checkout", "-q", "--detach", sha)
                elapsed = time.monotonic() - start
                self.assertEqual(git(src, "rev-parse", "HEAD"), sha)
                self.assertTrue((src / input_file).is_file())
                self.assertTrue((src / catalog).is_file())
                self.assertEqual((src / media).exists(), mode == "full")
                self.assertEqual((src / "web/unrelated.bin").exists(), mode == "full")
                if mode != "full":
                    # The archive step must work even when neither origin nor the mirror
                    # is accessible. Exercise the build script's exclusion of verification media.
                    git(src, "remote", "set-url", "origin", str(root / "offline.git"))
                    build_script = (ROOT / "cmux-next-ios/scripts/testflight-build.sh").read_text()
                    source_step = build_script.split("# --- Source (the commit only)", 1)[1].split("\n", 1)[1]
                    source_step = source_step.split("# --- CmuxMobileLinkFFI", 1)[0]
                    work = root / (mode + "-build")
                    (work / "src").mkdir(parents=True)
                    (src / input_file).write_text("local edit")
                    subprocess.run(["bash", "-euo", "pipefail", "-c", source_step], cwd=src, check=True,
                                   env=dict(os.environ, repo=str(src), sha=sha, private=str(work), work=str(work),
                                            CMUX_INTERNAL_SPARSE_ARCHIVE=steps["Archive"]["env"]["CMUX_INTERNAL_SPARSE_ARCHIVE"]))
                    self.assertEqual((work / "src" / input_file).read_bytes(), b"")
                    for name in build_inputs:
                        self.assertTrue((work / "src" / name).is_file(), name)
                    self.assertFalse((work / "src" / media).exists())
                size = sum(p.stat().st_size for p in (src / ".git/objects").rglob("*") if p.is_file())
                print(f"archive fixture {sha} {mode}: {elapsed:.3f}s, {size} object bytes")
                if mode != "full":
                    self.assertLess(size, 2**20)


class StoreSdk(unittest.TestCase):
    """ITMS-90725 (2026-11-22): every INTERNAL upload built with Xcode 26.6 (iOS 26.5 SDK)
    mailed the team. The archive and the signer pin a released Xcode 27 before Select Xcode,
    and the archive refuses an app whose DTSDKName is below iphoneos27."""

    def steps(self, job: str) -> list[dict]:
        return yaml.safe_load(WORKFLOW.read_text())["jobs"][job]["steps"]

    def test_archive_and_signer_try_usable_release_sdks(self) -> None:
        steps = [next(s for s in self.steps(job) if s.get("name") == "Select Xcode")
                 for job in ("archive", "upload")]
        self.assertEqual(steps[0]["run"], steps[1]["run"])
        for step in steps:
            self.assertEqual(step["env"]["CMUX_CI_SKIP_XCODE_SELECT"], "1")
            self.assertIn("./scripts/select-ci-xcode.sh", step["shell"])
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            select = root / "select"
            select.write_text('#!/bin/sh\nprintf "%s" "$CMUX_CI_XCODE_APP" > "$PICK"\n')
            select.chmod(0o755)
            for tool, body in {"xcodebuild": 'cat "$DEVELOPER_DIR/version"',
                               "xcrun": 'cat "$DEVELOPER_DIR/$2"'}.items():
                stub = root / tool
                stub.write_text("#!/bin/sh\n" + body + "\n")
                stub.chmod(0o755)
            def install(name, version, sdk):
                dev = root / name / "Contents/Developer"
                dev.mkdir(parents=True)
                (dev / "version").write_text("Xcode " + version)
                (dev / "iphoneos").write_text(sdk)
                (dev / "macosx").write_text("27.0")
                return root / name
            install("Xcode_27.1.app", "27.1", "26.5")
            install("Xcode_27.4.app", "27.4", "26.5")
            broken = install("Xcode_broken.app", "27", "27")
            (broken / "Contents/Developer/version").unlink()
            beta = install("Xcode_27.8_Beta.app", "27.8", "27.8")
            install("Xcode_new.app", "27.9 beta 1", "27.9")
            (root / "Xcode.app").symlink_to(beta)
            release = install("Xcode_27.3.app", "27.3", "27.3")
            env = dict(os.environ, CMUX_XCODE_APPLICATIONS_DIR=tmp, PICK=str(root / "pick"),
                       PATH=tmp + os.pathsep + os.environ["PATH"])
            for configured in (root / "missing.app", root / "Xcode.app", release):
                env["IOS_STORE_XCODE_APP"] = str(configured)
                subprocess.run([sys.executable, "-I", "-c", steps[0]["run"], str(select)], env=env, check=True)
                self.assertEqual((root / "pick").read_text(), str(release))
            (release / "Contents/Developer/iphoneos").unlink()
            failed = subprocess.run([sys.executable, "-I", "-c", steps[0]["run"], str(select)],
                                    env=env, capture_output=True, text=True)
            self.assertNotEqual(failed.returncode, 0)
            self.assertIn("xcode-pin-missing", failed.stderr)

    def test_archive_refuses_an_sdk_below_ios_27(self) -> None:
        run = next(s["run"] for s in self.steps("archive") if s.get("name") == "App Store review rules (built app)")
        self.assertIn("Print :DTSDKName", run)
        self.assertIn("iphoneos27*", run)



class SignerStartsAfterTheArchive(unittest.TestCase):
    """The signer held a Mac ~13.5 min a run polling for the archive's hand-off; it now starts after it."""

    def test_signers_need_the_archive(self) -> None:
        for name, timeout in (("ios-internal-nightly.yml", 40), ("ios-cmux-testflight.yml", 60)):
            jobs = yaml.safe_load((WORKFLOW.parent / name).read_text())["jobs"]
            upload = jobs["upload"]
            needs = upload["needs"] if isinstance(upload["needs"], list) else [upload["needs"]]
            self.assertIn("archive", needs, name)
            self.assertIn("needs.archive.result == 'success'", upload["if"], name)
            self.assertLessEqual(upload["timeout-minutes"], timeout, name)
            wait = next(s for s in upload["steps"] if s.get("name") == "Wait for the archive")
            self.assertLessEqual(wait["timeout-minutes"], 10, name)

if __name__ == "__main__":
    unittest.main()
