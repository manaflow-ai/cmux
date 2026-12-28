#!/usr/bin/env python3
"""Unit tests for scripts/cmux-next/nightly_golden_reuse.py (zero-false-hit guarantees)."""
from __future__ import annotations

import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

import yaml

ROOT = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(ROOT / "scripts" / "cmux-next"))
sys.path.insert(0, str(ROOT / "tests"))
import test_ci_edit_events_start_no_runner as gh_expr  # noqa: E402
import nightly_golden_reuse as ngr  # noqa: E402

GOLDEN_SHA = "a" * 40
BUILD_SHA = "b" * 40
NEXT_SHA = "c" * 40


def sample_manifest(sha: str = GOLDEN_SHA, xcode: str = "Xcode 27.2\nBuild version 27B52", sdk: str = "27.2") -> dict:
    return {
        "schema": 1,
        "sha": sha,
        "recipe": "nightly-golden-compile",
        "toolchain": {"xcode": xcode, "sdk": sdk},
        "files": {
            "Contents/MacOS/cmux": {"sha256": "0" * 64, "size": 1024, "macho": True},
            "Contents/Info.plist": {"sha256": "1" * 64, "size": 128},
        },
    }


class WorkflowTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        workflow = yaml.safe_load((ROOT / ".github/workflows/nightly-golden-compile.yml").read_text())
        steps = workflow["jobs"]["compile"]["steps"]
        cls.steps = {step.get("id", step.get("name")): step for step in steps}

    def test_reuse_only_on_target_push_unless_disabled(self) -> None:
        target = "refs/heads/feat-cmux-next"
        condition = gh_expr.condition(self.steps["reuse"]["if"])
        for event, ref, value, expected in [
            ("push", target, None, True),
            ("push", target, "", True),
            ("push", target, "1", True),
            ("push", target, "0", False),
            ("workflow_dispatch", target, "1", False),
            ("push", "refs/heads/main", "1", False),
        ]:
            with self.subTest(event=event, ref=ref, value=value):
                context = {
                    "github": {"event_name": event, "ref": ref},
                    "vars": {} if value is None else {"CI_GOLDEN_REUSE": value},
                }
                self.assertEqual(gh_expr.evaluate(condition, context), expected)

    def test_skipped_or_missed_reuse_runs_the_release_compile_and_propagates_failure(self) -> None:
        compile_step = self.steps["compile"]
        self.assertNotIn("if", compile_step)
        for output in ("", "false", "true"):
            with self.subTest(output=output), tempfile.TemporaryDirectory() as tmp:
                context = {"steps": {"reuse": {"outputs": {"reuse": output}}}}
                for name in ("Select Xcode", "Select the SDK of the selected Xcode"):
                    condition = gh_expr.condition(self.steps[name]["if"])
                    self.assertEqual(gh_expr.evaluate(condition, context), output != "true")
                # Run the real branch with a failing stand-in for the Mac compile owner.
                flag = gh_expr.condition(compile_step["env"]["REUSED_GOLDEN"])
                stub = 'python3() { [[ "$2" == scripts/ci/nightly_golden_slot.py ]] || exit 2; exit 42; }\n'
                result = subprocess.run(
                    ["bash", "-e", "-c", stub + compile_step["run"]],
                    cwd=ROOT,
                    env={
                        "REUSED_GOLDEN": gh_expr.evaluate(flag, context),
                        "RUNNER_TEMP": tmp,
                        "GITHUB_OUTPUT": str(Path(tmp) / "out"),
                    },
                    capture_output=True, text=True, timeout=10,
                )
                self.assertEqual(result.returncode, 0 if output == "true" else 42, result.stderr)


class PathAllowlistTests(unittest.TestCase):
    def test_safe_non_compile_paths_are_allowed(self) -> None:
        safe = [
            "images/cmux-vm/inputs.lock.json",
            "images/cmux-vm/scripts/bake.sh",
            "workers/cmux-vm/wrangler.jsonc",
            "webviews/src/pages/home/App.tsx",
            "webviews/package.json",
            "tests/test_nightly_golden.py",
            "scripts/measure/screen-share-vs-pair.sh",
            "scripts/gallery-matrix/run.py",
            "scripts/mobile-bench/bench.py",
            "scripts/ios-live/check.sh",
            "scripts/bench/foo.py",
            "scripts/cmux-next/flicker-check.py",
            "scripts/cmux-next/recording-shifts-report.py",
            "scripts/cmux-next/tests/test_flicker_check.py",
            ".github/workflows/cmux-next-ios-gestures.yml",
        ]
        for path in safe:
            with self.subTest(path=path):
                self.assertTrue(ngr.is_non_macos_compile_path(path))

    def test_compile_inputs_and_sensitive_paths_are_denied(self) -> None:
        denied = [
            # SwiftPM DeviceGlyphGeneratorPlugin input under webviews/
            "webviews/src/ui/deviceGlyphKinds.json",
            # project.pbxproj inputs under web/ and backend/
            "web/data/model-catalog/snapshot.json",
            "web/app/page.tsx",
            "backend/catalog/models.json",
            # project.pbxproj bundle-mobile-host.sh input
            "cmux-next-ios/App.swift",
            # Native/Xcode/Rust/Swift/Scripts
            "Packages/macOS/CmuxNext/Sources/App.swift",
            "Packages/Shared/CmuxDeviceHub/Package.swift",
            "Sources/main.swift",
            "Native/DiffSidecar/src/main.rs",
            "Resources/Info.plist",
            "cmux-tui/crates/cmux-core/src/lib.rs",
            "cmux.xcodeproj/project.pbxproj",
            "schemas/settings/schema.json",
            "scripts/ci/nightly-golden-compile.sh",
            "scripts/select-ci-xcode.sh",
            "scripts/cmux-next/check_app_ffi_ops.py",
            "scripts/cmux-next/nightly_golden_reuse.py",
            "scripts/cmux-next/lib/nightly-swift-defines.sh",
            # Core compile/release workflows
            ".github/workflows/nightly-golden-compile.yml",
            ".github/workflows/nightly.yml",
            ".github/workflows/cmux-next.yml",
            ".github/workflows/ci-macos.yml",
            # Path traversal / nested workflow path / empty
            "",
            "/webviews/src/a.ts",
            "webviews/../Packages/macOS/A.swift",
            ".github/workflows/nested/foo.yml",
            ".github/actions/mirror-checkout/action.yml",
        ]
        for path in denied:
            with self.subTest(path=path):
                self.assertFalse(ngr.is_non_macos_compile_path(path))


class VersionParsingTests(unittest.TestCase):
    def test_parse_xcode_and_sdk(self) -> None:
        self.assertEqual(ngr.parse_expected_xcode_version("/Applications/Xcode_27.2.app"), "27.2")
        self.assertEqual(ngr.parse_expected_xcode_version("/Applications/Xcode_26.3.1.app"), "26.3.1")
        self.assertEqual(ngr.parse_expected_xcode_version(""), "")
        self.assertEqual(ngr.parse_manifest_xcode_version("Xcode 27.2\nBuild version 27B52"), "27.2")
        self.assertEqual(ngr.parse_manifest_xcode_version("Xcode 26.3.1\nBuild version 26C1"), "26.3.1")
        self.assertEqual(ngr.parse_manifest_xcode_version(""), "")
        self.assertEqual(ngr.parse_sdk_major("27.2"), "27")
        self.assertEqual(ngr.parse_sdk_major("26"), "26")
        self.assertEqual(ngr.parse_sdk_major("unknown"), "")


class EvaluateReuseTests(unittest.TestCase):
    def _run_eval(
        self,
        *,
        files: list[dict] | None = None,
        cmp_status: str = "ahead",
        total_commits: int = 1,
        golden_sha: str = GOLDEN_SHA,
        build_sha: str = BUILD_SHA,
        statuses: list[dict] | None = None,
        runs: list[dict] | None = None,
        manifest: dict | None = None,
        xcode_app: str = "/Applications/Xcode_27.2.app",
        required_sdk_major: str = "27",
        manifest_out: Path | None = None,
    ) -> dict:
        if files is None:
            files = [{"filename": "images/cmux-vm/inputs.lock.json"}]
        if statuses is None:
            statuses = [{"context": "nightly-golden/compile", "state": "success"}]
        if runs is None:
            runs = [{"id": 999, "conclusion": "success"}]
        if manifest is None:
            manifest = sample_manifest(sha=golden_sha)

        def fake_gh_json(endpoint: str, timeout: int = 30):
            if endpoint.endswith("/git/ref/golden/compile"):
                return {"object": {"sha": golden_sha}}
            if f"/compare/{golden_sha}...{build_sha}" in endpoint:
                return {"status": cmp_status, "total_commits": total_commits, "files": files}
            if endpoint.endswith(f"/commits/{golden_sha}/status"):
                return {"statuses": statuses}
            if "/actions/workflows/nightly-golden-compile.yml/runs" in endpoint:
                return {"workflow_runs": runs}
            raise AssertionError(f"unexpected endpoint: {endpoint}")

        def fake_download(repo: str, run_id: int, dest_dir: Path, timeout: int = 60) -> Path:
            p = dest_dir / "golden-release-manifest.json"
            p.write_text(json.dumps(manifest), encoding="utf-8")
            return p

        with mock.patch.object(ngr, "gh_json", side_effect=fake_gh_json), \
                mock.patch.object(ngr, "download_manifest", side_effect=fake_download):
            return ngr.evaluate_reuse(
                repo="manaflow-ai/cmux",
                build_sha=build_sha,
                xcode_app=xcode_app,
                required_sdk_major=required_sdk_major,
                manifest_out=manifest_out,
            )

    def test_reuse_hit_restamps_manifest_and_preserves_files_and_origin(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            out_b = Path(tmp) / "manifest-b.json"
            res_b = self._run_eval(manifest_out=out_b)
            self.assertTrue(res_b["reuse"], res_b)
            self.assertEqual(res_b["sha"], BUILD_SHA)
            self.assertEqual(res_b["reused_from"], GOLDEN_SHA)
            doc_b = json.loads(out_b.read_text(encoding="utf-8"))
            self.assertEqual(doc_b["sha"], BUILD_SHA)
            self.assertEqual(doc_b["reused_from_sha"], GOLDEN_SHA)
            self.assertEqual(doc_b["origin_compile_sha"], GOLDEN_SHA)
            self.assertEqual(doc_b["recipe"], "nightly-golden-compile-reused")
            self.assertEqual(doc_b["files"], sample_manifest()["files"])

            # Chained reuse B -> C preserves origin_compile_sha == GOLDEN_SHA.
            out_c = Path(tmp) / "manifest-c.json"
            res_c = self._run_eval(
                golden_sha=BUILD_SHA,
                build_sha=NEXT_SHA,
                manifest=doc_b,
                manifest_out=out_c,
            )
            self.assertTrue(res_c["reuse"], res_c)
            doc_c = json.loads(out_c.read_text(encoding="utf-8"))
            self.assertEqual(doc_c["sha"], NEXT_SHA)
            self.assertEqual(doc_c["reused_from_sha"], BUILD_SHA)
            self.assertEqual(doc_c["origin_compile_sha"], GOLDEN_SHA)

    def test_rename_from_native_file_to_allowed_file_forces_compile(self) -> None:
        res = self._run_eval(files=[{
            "filename": "webviews/src/moved.ts",
            "previous_filename": "Packages/macOS/CmuxNext/Sources/Old.swift",
        }])
        self.assertFalse(res["reuse"])
        self.assertIn("compile_input_changed", res["reason"])

    def test_device_glyph_kinds_json_forces_compile(self) -> None:
        res = self._run_eval(files=[{"filename": "webviews/src/ui/deviceGlyphKinds.json"}])
        self.assertFalse(res["reuse"])
        self.assertIn("compile_input_changed", res["reason"])

    def test_xcode_or_sdk_mismatch_forces_compile(self) -> None:
        res_xcode = self._run_eval(xcode_app="/Applications/Xcode_27.3.app")
        self.assertFalse(res_xcode["reuse"])
        self.assertIn("xcode_mismatch", res_xcode["reason"])

        res_sdk = self._run_eval(required_sdk_major="28")
        self.assertFalse(res_sdk["reuse"])
        self.assertIn("sdk_major_mismatch", res_sdk["reason"])

    def test_truncated_compare_or_non_ahead_forces_compile(self) -> None:
        self.assertFalse(self._run_eval(cmp_status="diverged")["reuse"])
        self.assertFalse(self._run_eval(total_commits=251)["reuse"])
        self.assertFalse(self._run_eval(files=[])["reuse"])
        self.assertFalse(self._run_eval(files=[{"filename": f"webviews/f{i}.ts"} for i in range(300)])["reuse"])

    def test_missing_green_status_or_manifest_forces_compile(self) -> None:
        self.assertFalse(self._run_eval(statuses=[{"context": "nightly-golden/compile", "state": "pending"}])["reuse"])
        self.assertFalse(self._run_eval(runs=[])["reuse"])
        bad_manifest = sample_manifest(sha="d" * 40)
        self.assertFalse(self._run_eval(manifest=bad_manifest)["reuse"])

    def test_same_sha_as_golden_ref_forces_compile(self) -> None:
        self.assertFalse(self._run_eval(golden_sha=BUILD_SHA, build_sha=BUILD_SHA)["reuse"])

    def test_api_errors_fail_closed_and_main_exits_zero(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            gh_out = Path(tmp) / "out"
            with mock.patch.object(ngr, "gh_json", side_effect=RuntimeError("HTTP 503")):
                rc = ngr.main([
                    "--repo", "manaflow-ai/cmux",
                    "--sha", BUILD_SHA,
                    "--xcode-app", "/Applications/Xcode_27.2.app",
                    "--required-sdk-major", "27",
                    "--github-output", str(gh_out),
                ])
            self.assertEqual(rc, 0)
            text = gh_out.read_text(encoding="utf-8")
            self.assertIn("reuse=false\n", text)
            self.assertIn(f"sha={BUILD_SHA}\n", text)


if __name__ == "__main__":
    unittest.main()
