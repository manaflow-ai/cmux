#!/usr/bin/env python3
"""Deterministic concurrency and redundant-work tests for Wave 165 CI tooling optimizations."""
from __future__ import annotations

import contextlib
import hashlib
import importlib.util
import io
import json
import sys
import tempfile
import threading
import unittest
from pathlib import Path
from unittest import mock

CI_DIR = Path(__file__).resolve().parents[1]
if str(CI_DIR) not in sys.path:
    sys.path.insert(0, str(CI_DIR))

import nightly_pr_build  # noqa: E402
import shadow_release_publisher as shadow  # noqa: E402
import spm_artifact_preflight  # noqa: E402


def _load_stage_outer():
    spec = importlib.util.spec_from_file_location(
        "stage_outer_notarization_recovery_under_test",
        CI_DIR / "stage-outer-notarization-recovery.py",
    )
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class ShadowReleasePublisherConcurrencyTests(unittest.TestCase):
    def test_run_overlaps_pick_with_feed_fetch_and_parallelizes_shadow_puts(self) -> None:
        head = "a" * 40
        digest = "b" * 64
        bundle_sha = "c" * 64
        read_barrier = threading.Barrier(2, timeout=5)
        put_barrier = threading.Barrier(3, timeout=5)
        puts: list[str] = []
        lock = threading.Lock()

        manifest_bytes = json.dumps({
            "app_input_digest": digest,
            "commit": head,
            "bundle_sha256": bundle_sha,
            "bundle_name": "cmux-NEXT-arm64-9001.dmg",
            "notarization_submission_id": "sub-1",
        }).encode()
        feed_bytes = (
            f'<rss><channel><item><sparkle:version>9001</sparkle:version>'
            f'<cmux:sourceCommit>{head}</cmux:sourceCommit></item></channel></rss>'
        ).encode()

        def fake_fetch(key: str) -> bytes | None:
            if key.endswith("appcast-arm64.xml"):
                read_barrier.wait()
                return feed_bytes
            if key.endswith("manifest.json"):
                read_barrier.wait()
                return manifest_bytes
            return None

        def fake_put(_env, key: str, _body: bytes, _ctype: str) -> None:
            put_barrier.wait()
            with lock:
                puts.append(key)

        env = {
            "R2_ENDPOINT": "https://r2.invalid",
            "NIGHTLY_NEXT_R2_BUCKET": "bucket",
            "NIGHTLY_NEXT_R2_PREFIX": "nightly-next/",
            "RUN_ID": "900",
            "SHADOW_DEPTH": "1",
        }
        with mock.patch.object(shadow, "store_fetch", return_value=fake_fetch), \
             mock.patch.object(shadow, "digest_or_none", return_value=digest), \
             mock.patch.object(shadow.app_input_digest, "git", return_value=head), \
             mock.patch.object(shadow, "first_parent", return_value=[head]), \
             mock.patch.object(shadow, "store_put", side_effect=fake_put), \
             mock.patch.object(shadow, "record_attempt"), \
             contextlib.redirect_stdout(io.StringIO()):
            row = shadow.run(env, dry_run=False)

        self.assertTrue(row["match"])
        self.assertEqual(sorted(puts), [
            "nightly-next/shadow/appcast-arm64.xml",
            "nightly-next/shadow/compare/900.json",
            "nightly-next/shadow/latest.json",
        ])


class StageOuterNotarizationRecoveryTests(unittest.TestCase):
    def test_main_overlaps_dmg_hashes_and_staging_io(self) -> None:
        mod = _load_stage_outer()
        hash_barrier = threading.Barrier(2, timeout=5)
        stage_barrier = threading.Barrier(3, timeout=5)
        orig_sha256 = mod.sha256
        orig_copy = mod.shutil.copyfile

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            dmg = root / "cmux-NEXT-arm64-123.dmg"
            dmg.write_bytes(b"outer-dmg-bytes")
            first = root / "cmux-NEXT-arm64-123.dmg.first.dmg"
            first.write_bytes(b"first-dmg-bytes")
            dmg_hash = hashlib.sha256(b"outer-dmg-bytes").hexdigest()
            first_hash = hashlib.sha256(b"first-dmg-bytes").hexdigest()
            app = root / "cmux.app"
            (app / "Contents").mkdir(parents=True)
            log = root / "outer.state.log"
            log.write_text("notary ok\n")
            state = root / "outer.state"
            state.write_text(
                f"submission_id=sub-123\n"
                f"stapled_app=true\n"
                f"dmg_path={dmg}\n"
                f"dmg_sha256={dmg_hash}\n"
                f"stapled_submitted_at=1700000000\n"
                f"first_submission_id=sub-100\n"
                f"first_dmg_sha256={first_hash}\n"
                f"immutable_path={dmg}\n"
            )
            src_manifest = root / "manifest.json"
            src_manifest.write_text(json.dumps({
                "build": "123", "app_path": "cmux.app", "app_archive_path": "cmux.app.tar.zst",
            }))
            rec_dir = root / "recovery"

            def overlap_sha(path: Path) -> str:
                hash_barrier.wait()
                return orig_sha256(path)

            def overlap_copy(src, dst):
                if str(src).endswith(".dmg"):
                    stage_barrier.wait()
                return orig_copy(src, dst)

            def overlap_archive(cmd, check=False):
                stage_barrier.wait()
                Path(cmd[-1]).write_bytes(b"archived")
                return mock.Mock(returncode=0)

            argv = [
                "stage-outer-notarization-recovery.py",
                str(src_manifest), str(state), str(dmg), str(app), str(rec_dir),
                "--require-stapled-app",
                "--source-run-id", "1", "--head-sha", "a" * 40, "--run-attempt", "1",
                "--channel", "next", "--variant", "arm64", "--release-tag", "nightly-next",
                "--dmg-prefix", "cmux-NEXT", "--short-sha", "aaaaaaa",
            ]
            with mock.patch.object(sys, "argv", argv), \
                 mock.patch.object(mod, "sha256", side_effect=overlap_sha), \
                 mock.patch.object(mod.shutil, "copyfile", side_effect=overlap_copy), \
                 mock.patch.object(mod.subprocess, "run", side_effect=overlap_archive), \
                 contextlib.redirect_stdout(io.StringIO()):
                rc = mod.main()

            self.assertEqual(rc, 0)
            self.assertTrue((rec_dir / dmg.name).is_file())
            self.assertTrue((rec_dir / f"{dmg.name}.first.dmg").is_file())
            self.assertTrue((rec_dir / "cmux.app.tar.zst").is_file())


class NightlyPrBuildKeyTests(unittest.TestCase):
    def test_helper_key_folds_same_rev_and_keys_overlaps_arch_and_helper(self) -> None:
        calls: list[tuple[str, list[str]]] = []

        def fake_ids(_root: str, rev: str, paths: list[str]) -> dict[str, str]:
            calls.append((rev, list(paths)))
            return {p: f"{rev}:{p}" for p in paths}

        with mock.patch.object(nightly_pr_build.job_input_fingerprint, "object_ids", side_effect=fake_ids):
            k1 = nightly_pr_build.helper_key("abc")
        self.assertEqual(len(calls), 1)
        self.assertTrue(k1.startswith("nightly-pr-build-helpers-"))

        diff_barrier = threading.Barrier(2, timeout=5)

        def overlap_ids(_root: str, rev: str, paths: list[str]) -> dict[str, str]:
            diff_barrier.wait()
            return {p: f"{rev}:{p}" for p in paths}

        with mock.patch.object(nightly_pr_build.job_input_fingerprint, "object_ids", side_effect=overlap_ids):
            k2 = nightly_pr_build.helper_key("abc", recipe_rev="def")
        self.assertTrue(k2.startswith("nightly-pr-build-helpers-"))

        keys_barrier = threading.Barrier(len(nightly_pr_build.ARCHS) + 1, timeout=5)

        def overlap_fp(*_args, **_kwargs):
            keys_barrier.wait()
            return "fp-123", {}

        def overlap_helper(*_args, **_kwargs):
            keys_barrier.wait()
            return "nightly-pr-build-helpers-999"

        with mock.patch.object(nightly_pr_build.job_input_fingerprint, "fingerprint", side_effect=overlap_fp), \
             mock.patch.object(nightly_pr_build, "helper_key", side_effect=overlap_helper):
            out = nightly_pr_build.keys("abc")
        self.assertEqual(out["arm64"], "nightly-pr-build-arm64-fp-123")
        self.assertEqual(out["helpers"], "nightly-pr-build-helpers-999")


class SpmArtifactPreflightSinglePassTests(unittest.TestCase):
    def test_problems_resolves_packages_and_reads_manifest_once(self) -> None:
        url = "https://example.invalid/Demo.xcframework.zip"
        checksum = "a" * 64
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            pkg = root / "DemoPkg"
            pkg.mkdir()
            (pkg / "Package.swift").write_text(
                f'.binaryTarget(name: "Demo", url: "{url}", checksum: "{checksum}")\n'
            )
            sp = root / "SourcePackages"
            xcf = sp / "artifacts" / "demopkg" / "Demo" / "Demo.xcframework"
            xcf.mkdir(parents=True)
            (sp / "workspace-state.json").write_text(json.dumps({"object": {
                "dependencies": [],
                "artifacts": [{
                    "path": str(xcf.resolve()),
                    "source": {"url": url, "checksum": checksum},
                }],
            }}))

            orig_in_play = spm_artifact_preflight.packages_in_play
            orig_manifest = spm_artifact_preflight.manifest
            in_play_calls = 0
            manifest_calls = 0

            def count_in_play(*args, **kwargs):
                nonlocal in_play_calls
                in_play_calls += 1
                return orig_in_play(*args, **kwargs)

            def count_manifest(p: Path):
                nonlocal manifest_calls
                manifest_calls += 1
                return orig_manifest(p)

            with mock.patch.object(spm_artifact_preflight, "packages_in_play", side_effect=count_in_play), \
                 mock.patch.object(spm_artifact_preflight, "manifest", side_effect=count_manifest):
                issues = spm_artifact_preflight.problems(sp, [], [pkg])

            self.assertEqual(issues, [])
            self.assertEqual(in_play_calls, 1)
            self.assertEqual(manifest_calls, 2)  # once in local_packages(local_dependencies), once in problems()


if __name__ == "__main__":
    unittest.main()
