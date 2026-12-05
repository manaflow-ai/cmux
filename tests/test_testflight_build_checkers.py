#!/usr/bin/env python3
"""testflight-build.sh judges an archive with the built commit's checkers, not its own copies.

The cmux INTERNAL builder runs testflight-build.sh from rc/cnx-ios-builder, which moves only when
an admin fast-forwards it. From 2026-11-24 every nightly failed signing: the builder's stale
check-production-binary.sh still forbade the App Review demo's MockTerminalSession, which #47190
ships in every build and #53308 allowed on feat-cmux-next. This test runs the script's
built_checker against a scratch repo whose built commit carries a different checker than the
checkout, and checks that check_app calls both checkers through it.
"""
from __future__ import annotations

import os
import plistlib
import re
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path
# tests/git_fixture_env.py, loaded by path: `python3 -I` puts no script folder on sys.path.
import importlib.util as _git_fixture_importlib  # noqa: E402
from os import path as _git_fixture_path  # noqa: E402
_git_fixture_spec = _git_fixture_importlib.spec_from_file_location(
    "git_fixture_env", _git_fixture_path.join(_git_fixture_path.dirname(_git_fixture_path.abspath(__file__)), "git_fixture_env.py"))
git_fixture_env = _git_fixture_importlib.module_from_spec(_git_fixture_spec)
_git_fixture_spec.loader.exec_module(git_fixture_env)

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "cmux-next-ios/scripts/testflight-build.sh"
CHECKER = "cmux-next-ios/scripts/check-production-binary.sh"
USAGE_CHECKER = ROOT / "cmux-next-ios/scripts/check-usage-strings.sh"
# The keys every shipping build carries whatever it links (check-usage-strings.sh's fixed list).
BASE_KEYS = {"NSCameraUsageDescription": "x", "NSPhotoLibraryUsageDescription": "x",
             "NSPhotoLibraryAddUsageDescription": "x", "NSLocalNetworkUsageDescription": "x", "UILaunchScreen": {}}


def function_body(name: str) -> str:
    text = SCRIPT.read_text()
    m = re.search(rf"^{name}\(\) \{{.*?^\}}$", text, re.S | re.M)
    assert m, f"{name} not found in {SCRIPT}"
    return m.group(0)


def git(repo: Path, *args: str) -> str:
    return subprocess.run(["git", "-C", str(repo), *args], check=True, capture_output=True,
                          text=True).stdout.strip()


class BuiltCheckerTests(unittest.TestCase):
    def run_built_checker(self, repo: Path, sha: str, work: Path, rel: str) -> str:
        script = f'set -euo pipefail\nrepo={repo}\nsha={sha}\nwork={work}\n' \
                 f'{function_body("built_checker")}\nbuilt_checker {rel}\n'
        return subprocess.run(["bash", "-c", script], check=True, capture_output=True,
                              text=True).stdout.strip()

    def test_takes_the_built_commits_checker(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            repo, work = Path(tmp) / "repo", Path(tmp) / "work"
            (repo / Path(CHECKER).parent).mkdir(parents=True)
            git(repo.parent, "init", "-q", str(repo))
            git(repo, "config", "user.email", "t@example.com")
            git(repo, "config", "user.name", "t")
            (repo / CHECKER).write_text("echo built\n")
            git(repo, "add", "-A")
            git(repo, "commit", "-qm", "built")
            built = git(repo, "rev-parse", "HEAD")
            # The builder checkout's own copy differs (it is older or newer than the build).
            (repo / CHECKER).write_text("echo builder\n")
            path = self.run_built_checker(repo, built, work, CHECKER)
            self.assertEqual(Path(path).read_text(), "echo built\n")
            self.assertTrue(path.startswith(str(work)))

    def test_falls_back_when_the_commit_lacks_it(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            repo, work = Path(tmp) / "repo", Path(tmp) / "work"
            repo.mkdir()
            git(repo.parent, "init", "-q", str(repo))
            git(repo, "config", "user.email", "t@example.com")
            git(repo, "config", "user.name", "t")
            (repo / "README").write_text("x\n")
            git(repo, "add", "-A")
            git(repo, "commit", "-qm", "old")
            sha = git(repo, "rev-parse", "HEAD")
            self.assertEqual(self.run_built_checker(repo, sha, work, CHECKER), f"{repo}/{CHECKER}")

    def test_check_app_uses_built_checkers(self) -> None:
        body = function_body("check_app")
        self.assertIn("built_checker cmux-next-ios/scripts/check-production-binary.sh", body)
        self.assertIn("built_checker scripts/cmux-next/check-app-store-rules.py", body)
        self.assertNotIn('"$script_dir/check-production-binary.sh"', body)
        # The purpose strings follow the built code too: the builder's stale copy demanded
        # NSMicrophoneUsageDescription after #74637 took it out of Release (runs 47431947551, 47434374724).
        self.assertIn("built_checker cmux-next-ios/scripts/check-usage-strings.sh", body)
        self.assertNotRegex(body, r"NS\w+UsageDescription", "purpose-string keys belong in check-usage-strings.sh")


# `plutil -extract KEY raw FILE` for Linux runners (macOS has the real one): enough for check-usage-strings.sh.
PLUTIL_SHIM = """#!/usr/bin/env python3
import plistlib, sys
args = sys.argv[1:]
if args[:1] != ["-extract"]:
    sys.exit(2)
info = plistlib.load(open(args[-1], "rb"))
value = info.get(args[1])
if value is None:
    sys.exit(1)
print(value)
"""


class VoiceKeysTests(unittest.TestCase):
    """I56: the microphone and speech purpose strings follow the binary. A Release build with voice
    compiled out carries neither key and passes; a binary that links either API without its key
    fails (ITMS-90683); a DEV build that links them with the keys passes."""

    def run_check(self, binary: bytes, framework: bytes = b"", **info: str) -> list[str]:
        with tempfile.TemporaryDirectory() as tmp:
            app = Path(tmp) / "CmuxMobileApp.app"
            (app / "Frameworks/WebRTC.framework").mkdir(parents=True)
            (app / "Info.plist").write_bytes(plistlib.dumps({"CFBundleExecutable": "CmuxMobileApp", **BASE_KEYS, **info}))
            (app / "CmuxMobileApp").write_bytes(b"\x00\xcf\xfa" + binary)
            (app / "Frameworks/WebRTC.framework/WebRTC").write_bytes(b"\x00" + framework)
            env = dict(os.environ)
            if not shutil.which("plutil"):
                shim = Path(tmp) / "bin/plutil"
                shim.parent.mkdir()
                shim.write_text(PLUTIL_SHIM)
                shim.chmod(0o755)
                env["PATH"] = f"{shim.parent}:{env['PATH']}"
            out = subprocess.run(["bash", str(USAGE_CHECKER), str(app)], check=True, capture_output=True, text=True,
                                 env=env).stdout
            return [line.split(" ")[0] for line in out.splitlines() if line]

    def test_release_without_voice_passes_without_the_keys(self) -> None:
        # The WebRTC framework's playback session category is not the microphone API.
        self.assertEqual(self.run_check(b"_OBJC_CLASS_$_AVAudioPlayer", b"_AVAudioSessionCategoryPlayAndRecord"), [])

    def test_linked_microphone_without_its_key_fails(self) -> None:
        self.assertEqual(self.run_check(b"_OBJC_CLASS_$_AVAudioRecorder"), ["NSMicrophoneUsageDescription"])
        self.assertEqual(self.run_check(b"requestRecordPermissionWithCompletionHandler:"), ["NSMicrophoneUsageDescription"])
        self.assertEqual(self.run_check(b"", b"_OBJC_CLASS_$_AVAudioApplication"), ["NSMicrophoneUsageDescription"])

    def test_linked_speech_without_its_key_fails(self) -> None:
        self.assertEqual(self.run_check(b"_OBJC_CLASS_$_SFSpeechRecognizer",
                                        NSMicrophoneUsageDescription="Record audio messages."),
                         ["NSSpeechRecognitionUsageDescription"])

    def test_dev_build_with_voice_and_its_keys_passes(self) -> None:
        self.assertEqual(self.run_check(b"_OBJC_CLASS_$_AVAudioRecorder _OBJC_CLASS_$_SFSpeechRecognizer",
                                        NSMicrophoneUsageDescription="Record audio messages.",
                                        NSSpeechRecognitionUsageDescription="Turn voice notes into text."), [])

    def test_check_app_no_longer_requires_the_microphone_key(self) -> None:
        body = function_body("check_app")
        self.assertNotIn("NSMicrophoneUsageDescription", body)
        self.assertNotIn("check_voice_keys", SCRIPT.read_text())

    def test_reports_a_missing_static_purpose_string(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            app = Path(tmp) / "CmuxMobileApp.app"
            app.mkdir()
            keys = {k: v for k, v in BASE_KEYS.items() if k != "NSCameraUsageDescription"}
            (app / "Info.plist").write_bytes(plistlib.dumps({"CFBundleExecutable": "CmuxMobileApp", **keys}))
            (app / "CmuxMobileApp").write_bytes(b"\x00")
            env = dict(os.environ)
            if not shutil.which("plutil"):
                shim = Path(tmp) / "bin/plutil"
                shim.parent.mkdir()
                shim.write_text(PLUTIL_SHIM)
                shim.chmod(0o755)
                env["PATH"] = f"{shim.parent}:{env['PATH']}"
            out = subprocess.run(["bash", str(USAGE_CHECKER), str(app)], check=True, capture_output=True,
                                 text=True, env=env).stdout
            self.assertEqual(out.split(), ["NSCameraUsageDescription"])


if __name__ == "__main__":
    unittest.main()
