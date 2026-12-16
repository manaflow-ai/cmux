#!/usr/bin/env python3
"""Runner slots sharing one SwiftPM artifact cache never download one artifact at once.

A mini's glaeda runner slots run as one user, so every `swift build` there shares
~/Library/Caches/org.swift.swiftpm. Two that miss the same new binary artifact both download it, and the
second fails with "failed downloading '<url>' ... already exists in file system" (cmux#43892's daemon test,
2026-11-15). scripts/ci/swiftpm_prefetch_binary_artifacts.py seeds the cache first, under one host lock,
with atomic renames. This checks the seed (macOS cache path, one download for jobs seeding together, a good
cache entry left in place) and that every owned-Mac step that keeps SwiftPM builds also seeds.
"""
from __future__ import annotations

import hashlib
import importlib.util
import json
import os
import re
import sys
import tempfile
import threading
import unittest
from unittest import mock
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/ci/swiftpm_prefetch_binary_artifacts.py"
sys.path.insert(0, str(SCRIPT.parent))
import swiftpm_prefetch_binary_artifacts as PREFETCH  # by name: one module object per file (tests/test_script_module_loads.py)

URL = "https://github.com/getsentry/sentry-cocoa/releases/download/9.28.0/Sentry.xcframework.zip"
BODY = b"zip bytes" * 1000
CHECKSUM = hashlib.sha256(BODY).hexdigest()
# Workflows whose owned-Mac (glaeda) jobs build Swift packages with binary targets.
SEEDING_WORKFLOWS = (".github/workflows/cmux-next.yml", ".github/workflows/test-ios.yml")
KEEP_STEP = re.compile(r"owned_spm_scratch\.py (link|lease) ")
MOVED_STEP = re.compile(r"^bash(?: -e)? (scripts/ci/\S+\.sh)$")


class SeedsTheSharedCache(unittest.TestCase):
    def test_macos_cache_is_the_accounts_library_caches(self) -> None:
        cache = PREFETCH.swiftpm_artifact_cache({"HOME": "/elsewhere"}, None, platform="darwin")
        self.assertEqual(cache.parts[-4:], ("Library", "Caches", "org.swift.swiftpm", "artifacts"))
        self.assertFalse(str(cache).startswith("/elsewhere"))
        self.assertEqual(PREFETCH.swiftpm_artifact_cache({"HOME": "/h"}, "/c", platform="darwin"),
                         Path("/c/artifacts"))
        self.assertEqual(PREFETCH.swiftpm_artifact_cache({"HOME": "/h"}, None, platform="linux"),
                         Path("/h/.cache/org.swift.swiftpm/artifacts"))

    def test_jobs_seeding_together_download_once(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            store, cache, package = Path(tmp, "store"), Path(tmp, "cache"), Path(tmp, "pkg")
            package.mkdir()
            (package / "Package.swift").write_text("// swift-tools-version:5.9\n")
            downloads = []
            waiting = []
            both_waiting = threading.Event()
            real_say = PREFETCH.say

            def say(message: str) -> None:
                real_say(message)
                if message.startswith("waiting for another job's seed"):
                    waiting.append(message)
                    if len(waiting) == 2:
                        both_waiting.set()

            def download(url: str, destination: Path) -> None:
                downloads.append(url)
                # Held mid-download until the other two jobs wait on the seed lock.
                self.assertTrue(both_waiting.wait(30), "the other jobs never waited on the seed lock")
                destination.write_bytes(BODY)

            def collect(*_args, **_kwargs):
                return [(URL, CHECKSUM)]

            missed = []
            jobs = [threading.Thread(target=lambda: missed.append(
                PREFETCH.seed([package], store, cache, download=download, collect=collect))) for _ in range(3)]
            with mock.patch.object(PREFETCH, "say", side_effect=say):
                for job in jobs:
                    job.start()
                for job in jobs:
                    job.join()
            self.assertTrue(both_waiting.is_set(), "the other jobs never waited on the seed lock")
            self.assertEqual(missed, [0, 0, 0])
            self.assertEqual(downloads, [URL], "each artifact downloads once for jobs seeding together")
            entry = cache / PREFETCH.swiftpm_cache_key(URL)
            self.assertEqual(entry.read_bytes(), BODY)
            self.assertEqual([p.name for p in cache.iterdir()], [entry.name], "no temporary file left")

    def test_a_good_cache_entry_is_left_in_place(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            store, cache = Path(tmp, "store"), Path(tmp, "cache")
            blob = store / "sha256" / f"{CHECKSUM}.zip"
            blob.parent.mkdir(parents=True)
            blob.write_bytes(BODY)
            cache.mkdir()
            entry = cache / PREFETCH.swiftpm_cache_key(URL)
            entry.write_bytes(BODY)  # SwiftPM's own download of it
            inode = entry.stat().st_ino
            PREFETCH.link_into_cache(blob, cache, URL)
            self.assertEqual(entry.stat().st_ino, inode, "a reader's file is never swapped")
            entry.write_bytes(b"x" * len(BODY))  # same size, wrong bytes: replaced
            PREFETCH.link_into_cache(blob, cache, URL)
            self.assertEqual(entry.read_bytes(), BODY)

    def test_a_held_lock_is_waited_for_then_passed(self) -> None:
        # The wait runs on a fake clock: each 1 s retry sleep moves it, so the test counts the retries the
        # 3 s wait allows instead of timing them on a busy runner.
        class FakeTime:
            def __init__(self) -> None:
                self.now, self.sleeps = 0.0, []

            def monotonic(self) -> float:
                return self.now

            def sleep(self, seconds: float) -> None:
                self.sleeps.append(seconds)
                self.now += seconds

        with tempfile.TemporaryDirectory() as tmp:
            store = Path(tmp)
            import fcntl
            fake = FakeTime()
            with open(store / PREFETCH.SEED_LOCK, "a") as held, mock.patch.object(PREFETCH, "time", fake):
                fcntl.flock(held, fcntl.LOCK_EX)
                with PREFETCH.seed_lock(store, wait=3.0):
                    passed_at = list(fake.sleeps)
            self.assertEqual(passed_at, [1, 1, 1], "it retried each second for the whole wait, then went on without")


class GoldenAppFFICache(unittest.TestCase):
    def setUp(self) -> None:
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        root = Path(temporary.name)
        self.package = root / "package"
        self.source_packages = root / "SourcePackages"
        self.store = root / "store"
        self.package.mkdir()
        pin_source = ROOT / "Packages/macOS/CmuxNext"
        spec = importlib.util.spec_from_file_location("app_ffi_pin", SCRIPT.with_name("app_ffi_pin.py"))
        pin = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(pin)
        pin_text, manifest = pin.rewrite((pin_source / "app-ffi-pin.json").read_text(),
                                         (pin_source / "Package.swift").read_text(), "a" * 40, CHECKSUM)
        (self.package / "app-ffi-pin.json").write_text(pin_text)
        (self.package / "Package.swift").write_text(manifest)
        self.url = json.loads(pin_text)["url"]
        self.archive = self.source_packages / ".package-cache" / "artifacts" / PREFETCH.swiftpm_cache_key(self.url)
        self.archive.parent.mkdir(parents=True)
        old_bytes = b"previous local build"
        self.archive.write_bytes(old_bytes)
        old_source = {"type": "remote", "url": self.url, "checksum": hashlib.sha256(old_bytes).hexdigest()}
        self.unrelated = [
            {"targetName": "OtherTarget", "source": old_source},
            {"targetName": "CCmuxAppFFI", "source": {**old_source, "url": URL}},
        ]
        self.state = self.source_packages / "workspace-state.json"
        self.state.write_text(json.dumps({
            "version": 6,
            "object": {
                "dependencies": [{"identity": "keep-my-checkout"}],
                "artifacts": [{"targetName": "CCmuxAppFFI", "source": old_source}, *self.unrelated],
            },
        }))

    def test_replacing_a_local_build_preserves_other_workspace_records_and_the_warm_hit(self) -> None:
        def fetch(url: str, destination: Path) -> None:
            self.assertEqual(url, self.url)
            destination.write_bytes(BODY)

        download = mock.Mock(side_effect=fetch)
        PREFETCH.prepare_app_ffi(self.package, self.source_packages, self.store, download)
        self.assertEqual(self.archive.read_bytes(), BODY)
        self.assertEqual(json.loads(self.state.read_text()), {
            "version": 6,
            "object": {"dependencies": [{"identity": "keep-my-checkout"}], "artifacts": self.unrelated},
        })
        PREFETCH.prepare_app_ffi(self.package, self.source_packages, self.store, download)
        download.assert_called_once()

    def test_locally_built_zip_is_recovered_without_downloading_an_unpublished_release(self) -> None:
        local_zip = self.package / "local.zip"
        local_zip.write_bytes(BODY)
        PREFETCH.install_built_zip(self.url, local_zip, CHECKSUM, self.archive.parent, self.store)
        self.archive.unlink()
        download = mock.Mock(side_effect=AssertionError("the local zip is already in the store"))
        PREFETCH.prepare_app_ffi(self.package, self.source_packages, self.store, download)
        self.assertEqual(self.archive.read_bytes(), BODY)
        download.assert_not_called()

    def test_checksum_failure_preserves_the_previous_archive_and_workspace_state(self) -> None:
        old_archive = self.archive.read_bytes()
        old_state = self.state.read_bytes()

        def fetch(_url: str, destination: Path) -> None:
            destination.write_bytes(b"wrong zip")

        with self.assertRaisesRegex(ValueError, "has checksum .* the manifest says"):
            PREFETCH.prepare_app_ffi(self.package, self.source_packages, self.store, fetch)
        self.assertEqual(self.archive.read_bytes(), old_archive)
        self.assertEqual(self.state.read_bytes(), old_state)


class EveryOwnedMacKeepStepSeeds(unittest.TestCase):
    def test_keep_steps_seed_the_artifact_cache(self) -> None:
        # Each step's run as the workflow resolves it: a step that reuses another's block through a YAML alias
        # (`run: *owned-spm-scratch-prefetch`) is a keep step too.
        found = 0
        for name in SEEDING_WORKFLOWS:
            jobs = yaml.safe_load((ROOT / name).read_text()).get("jobs") or {}
            for job_name, job in jobs.items():
                for step in job.get("steps") or []:
                    run = step.get("run") or ""
                    # #73893 moved inline blocks to scripts/ci/cmux-next-steps/*.sh (`run: bash -e PATH`): read the
                    # script the step runs, or the detector stops seeing those keep steps (5 -> 3, 2026-12-05).
                    if (moved := MOVED_STEP.match(run.strip())) and (ROOT / moved[1]).is_file():
                        run = (ROOT / moved[1]).read_text()
                    if not KEEP_STEP.search(run):
                        continue
                    found += 1
                    self.assertIn("swiftpm_prefetch_binary_artifacts.py", run,
                                  f"{name} {job_name} {step.get('name')!r}: an owned-Mac step that keeps SwiftPM "
                                  "builds must seed the shared artifact cache too (python3 "
                                  "scripts/ci/swiftpm_prefetch_binary_artifacts.py --package-path Packages/macOS/CmuxNext), "
                                  "or two runner slots fail with \"already exists in file system\"")
        # Five today, all in cmux-next.yml: #57689 deleted test-ios.yml's Mac mobile-core-package job (and its
        # keep step) because those packages test on Linux only (tests/test_ios_mobile_core_linux_only.py).
        # test-ios.yml stays in SEEDING_WORKFLOWS so a keep step added there must seed too.
        self.assertGreaterEqual(found, 5)


# Owned-Mac jobs that test a package with binary targets (sentry-cocoa) straight with `swift test`, outside the
# keep steps above: each such step must follow a seed of its package, and a seed after any step that rewrites that
# package's Package.resolved (the shipping-pin step swaps the sentry-cocoa pin, so it needs the other version's
# artifacts). Terminal hang diagnostics' phase-attribution failed "already exists in file system" on 9.28.0's
# artifacts without one (run 47457284090, 2026-12-05).
DIRECT_SWIFT_TEST_WORKFLOWS = (".github/workflows/terminal-hang-diagnostics.yml",)
SWIFT_PACKAGE_STEP = re.compile(r"\bswift (?:test|build)\b.*--package-path (\S+)")
SEED_STEP = re.compile(r"swiftpm_prefetch_binary_artifacts\.py --package-path (\S+)")


class DirectSwiftTestsSeedTheirPackage(unittest.TestCase):
    def test_each_swift_test_follows_a_seed_of_its_package_and_pin(self) -> None:
        checked = 0
        for name in DIRECT_SWIFT_TEST_WORKFLOWS:
            jobs = yaml.safe_load((ROOT / name).read_text()).get("jobs") or {}
            for job_name, job in jobs.items():
                seeded: set[str] = set()
                for step in job.get("steps") or []:
                    run = step.get("run") or ""
                    seeded.update(SEED_STEP.findall(run))
                    for package in list(seeded):
                        if f"{package}/Package.resolved" in run and not SEED_STEP.search(run):
                            seeded.discard(package)  # a new pin: its artifacts are not seeded yet
                    match = SWIFT_PACKAGE_STEP.search(run)
                    if match and "Sentry" in match.group(1):
                        checked += 1
                        self.assertIn(match.group(1), seeded,
                                      f"{name} {job_name} {step.get('name')!r}: seed the shared SwiftPM artifact "
                                      f"cache first (python3 scripts/ci/swiftpm_prefetch_binary_artifacts.py "
                                      f"--package-path {match.group(1)}), after any step that rewrites its "
                                      "Package.resolved, or two runner slots fail \"already exists in file system\"")
        self.assertGreaterEqual(checked, 2)


class DownloadsThroughTheControllerWhileGitHubRefuses(unittest.TestCase):
    """GitHub answered every release download from the office Macs 403 (2026-11-26), so SwiftPM ended
    "binary target 'CCmuxAppFFI' could not be mapped"; the worker then names the controller's release proxy."""

    PROXY = {"CMUX_CI_GITHUB_RELEASE_PROXY": "http://ctl:18765/v1/github-release/"}
    OFF = {"CMUX_CI_GITHUB_RELEASE_PROXY": ""}

    def test_a_release_url_maps_onto_the_proxy(self) -> None:
        self.assertEqual(PREFETCH.release_proxy_url(URL, self.PROXY),
                         "http://ctl:18765/v1/github-release/getsentry/sentry-cocoa/9.28.0/Sentry.xcframework.zip")
        self.assertIsNone(PREFETCH.release_proxy_url(URL, self.OFF))
        self.assertIsNone(PREFETCH.release_proxy_url(URL, {"CMUX_CI_GITHUB_RELEASE_PROXY": "off"}))
        self.assertIsNone(PREFETCH.release_proxy_url("https://example.com/a.zip", self.PROXY))

    def test_the_proxy_goes_first_and_github_is_the_fallback(self) -> None:
        seen = []

        def run(args, **kwargs):
            seen.append(args[-1])
            raise PREFETCH.subprocess.CalledProcessError(22, args)

        def github(url, destination, environ, run, deadline=None):
            seen.append(url)

        PREFETCH.curl_download(URL, Path("/nonexistent"), environ=self.PROXY, run=run, fetch=github)
        self.assertEqual(seen, [PREFETCH.release_proxy_url(URL, self.PROXY), URL])
        seen.clear()
        PREFETCH.curl_download(URL, Path("/nonexistent"), environ=self.OFF, run=run, fetch=github)
        self.assertEqual(seen, [URL])

    def test_an_unset_proxy_reads_the_controller_this_host_names(self) -> None:
        """The nightly's Release build sets no proxy: a new CCmuxAppFFI zip came from GitHub alone, slowly."""
        import fleet_config
        with tempfile.TemporaryDirectory() as home, mock.patch.object(fleet_config, "from_worker_env", return_value=""):
            env = {"HOME": home, "FLEET_REGISTRY": str(Path(home) / "none.json")}
            self.assertIsNone(PREFETCH.release_proxy_url(URL, env))  # no fleet client: GitHub only
            client = Path(home) / ".local/share/cmux-fleet-client/client.json"
            client.parent.mkdir(parents=True)
            client.write_text(json.dumps({"controller": "http://ctl:18765/"}))
            self.assertEqual(PREFETCH.release_proxy_url(URL, env),
                             "http://ctl:18765/v1/github-release/getsentry/sentry-cocoa/9.28.0/Sentry.xcframework.zip")
            self.assertIsNone(PREFETCH.release_proxy_url(URL, {**env, **self.OFF}))


class ReloadSeedsBeforeXcodebuild(unittest.TestCase):
    """reload.sh's xcodebuild reads the same shared cache: cloud-chat-proof run 45797490933 failed resolving
    Sparkle and sentry-cocoa with "already exists in file system" on cmux10s-mac-mini-glaeda-13."""

    def seeded(self, env: dict[str, str]) -> list[str]:
        import subprocess
        with tempfile.TemporaryDirectory() as scratch:
            stub = Path(scratch) / "python3"
            calls = Path(scratch) / "calls"
            stub.write_text(f'#!/bin/sh\necho "$@" >> "{calls}"\n')
            stub.chmod(0o755)
            # A repo root holding what the seed reads: the seed script and the app's package directory.
            root = Path(scratch) / "repo"
            (root / "scripts/ci").mkdir(parents=True)
            (root / "scripts/ci/swiftpm_prefetch_binary_artifacts.py").write_text("")
            (root / "Packages/macOS/CmuxNext").mkdir(parents=True)
            clean = {k: v for k, v in os.environ.items() if k not in ("CI", "GITHUB_ACTIONS")}
            subprocess.run(["bash", "-c", 'source "$1"; seed_swiftpm_binary_artifacts "$2"', "seed",
                            str(ROOT / "scripts/lib/swiftpm-seed.sh"), str(root)], check=True, capture_output=True,
                           env={**clean, "PATH": f"{scratch}:{os.environ['PATH']}", **env})
            return calls.read_text().splitlines() if calls.exists() else []

    def test_ci_seeds_the_app_package_graph(self) -> None:
        for env in ({"GITHUB_ACTIONS": "true"}, {"CI": "true"}, {"CMUX_RELOAD_SEED_SWIFTPM_ARTIFACTS": "1"}):
            with self.subTest(env=env):
                [call] = self.seeded(env)
                self.assertIn("swiftpm_prefetch_binary_artifacts.py --package-path", call)
                self.assertTrue(call.endswith("Packages/macOS/CmuxNext"), call)

    def test_a_local_build_or_an_opt_out_does_not(self) -> None:
        self.assertEqual(self.seeded({}), [])
        self.assertEqual(self.seeded({"GITHUB_ACTIONS": "true", "CMUX_RELOAD_SEED_SWIFTPM_ARTIFACTS": "0"}), [])

    def test_reload_seeds_before_it_starts_xcodebuild(self) -> None:
        text = (ROOT / "scripts/reload.sh").read_text()
        self.assertIn('source "$SCRIPT_DIR/lib/swiftpm-seed.sh"', text)
        seed = text.index('seed_swiftpm_binary_artifacts "$SCRIPT_DIR/.."')
        self.assertLess(seed, text.index("XCODEBUILD_STARTED=1"))


if __name__ == "__main__":
    unittest.main()
