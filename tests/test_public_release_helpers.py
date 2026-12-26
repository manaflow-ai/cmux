#!/usr/bin/env python3
"""Unit and CLI behavioral tests for .github/scripts/public_release_helpers.py."""
from __future__ import annotations

import importlib.util
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

import yaml

ROOT = Path(__file__).resolve().parent.parent
SCRIPT = ROOT / ".github" / "scripts" / "public_release_helpers.py"
WORKFLOW = ROOT / ".github" / "workflows" / "release.yml"


def _load_module():
    spec = importlib.util.spec_from_file_location("public_release_helpers", SCRIPT)
    assert spec and spec.loader
    mod = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = mod
    spec.loader.exec_module(mod)
    return mod


MOD = _load_module()
COMMIT = "a" * 40
KEY = "b" * 64


class PureLogicTests(unittest.TestCase):
    def test_check_expected_archs(self) -> None:
        MOD.check_expected_archs("arm64", "arm64")
        MOD.check_expected_archs("x86_64 arm64", "arm64 x86_64")
        with self.assertRaisesRegex(MOD.ReleaseHelperError, "Expected arch x86_64"):
            MOD.check_expected_archs("arm64", "arm64 x86_64")
        with self.assertRaisesRegex(MOD.ReleaseHelperError, "empty"):
            MOD.check_expected_archs("arm64", "   ")

    def test_parse_lc_build_version_sdk(self) -> None:
        sample = """
Load command 10
      cmd LC_MAIN
      sdk 14.0
Load command 11
      cmd LC_BUILD_VERSION
  cmdsize 32
 platform 1
    minos 14.0
      sdk 27.2
"""
        self.assertEqual(MOD.parse_lc_build_version_sdk(sample), "27.2")
        with self.assertRaises(MOD.ReleaseHelperError):
            MOD.parse_lc_build_version_sdk("Load command 1\n  cmd LC_MAIN\n")

    def test_validate_sdk_version(self) -> None:
        self.assertEqual(MOD.validate_sdk_version("26.4", "26.0"), 26)
        self.assertEqual(MOD.validate_sdk_version("27.2", "27.2"), 27)
        with self.assertRaisesRegex(MOD.ReleaseHelperError, "below required minimum"):
            MOD.validate_sdk_version("15.5", "15.5")
        with self.assertRaisesRegex(MOD.ReleaseHelperError, "does not match"):
            MOD.validate_sdk_version("26.4", "27.2")
        with self.assertRaisesRegex(MOD.ReleaseHelperError, "invalid selected"):
            MOD.validate_sdk_version("26.0", "unknown")

    def test_validate_tui_manifest_inputs(self) -> None:
        self.assertEqual(
            MOD.validate_tui_manifest_inputs(COMMIT, ""),
            (COMMIT, "manifest.json"),
        )
        self.assertEqual(
            MOD.validate_tui_manifest_inputs(COMMIT, "manifest-universal.json"),
            (COMMIT, "manifest-universal.json"),
        )
        for bad_commit in ("", "abc", "A" * 40, "g" * 40):
            with self.assertRaisesRegex(MOD.ReleaseHelperError, "produced no commit"):
                MOD.validate_tui_manifest_inputs(bad_commit, "manifest.json")
        for bad_manifest in ("../evil.json", "manifest-arm64.json", "manifest.json/extra"):
            with self.assertRaisesRegex(MOD.ReleaseHelperError, "invalid manifest"):
                MOD.validate_tui_manifest_inputs(COMMIT, bad_manifest)

    def test_resolve_tui_manifest_plan_arm64_skips_fetch(self) -> None:
        fetched: list[str] = []

        def fetch(url: str):
            fetched.append(url)
            return None

        plan = MOD.resolve_tui_manifest_plan(
            commit=COMMIT,
            manifest="manifest.json",
            variant="arm64",
            event_name="push",
            prepare_tag="",
            key=KEY,
            fetch_manifest=fetch,
        )
        self.assertEqual(fetched, [])
        self.assertEqual(plan.tui_arch, "arm64")
        self.assertFalse(plan.arm64_only)
        self.assertEqual(plan.manifest_url, f"https://files.cmux.com/cmux-tui/{COMMIT}/manifest.json")

    def test_resolve_tui_manifest_plan_supplement_fallback(self) -> None:
        arm_only = {"binaries": {"cmux-tui-aarch64-apple-darwin": "1" * 64}}
        univ = {
            "binaries": {
                "cmux-tui-aarch64-apple-darwin": "1" * 64,
                "cmux-tui-x86_64-apple-darwin": "2" * 64,
            }
        }
        urls: list[str] = []

        def fetch(url: str):
            urls.append(url)
            if url.endswith("/manifest.json"):
                return arm_only
            if url.endswith("/manifest-universal.json"):
                return univ
            return None

        plan = MOD.resolve_tui_manifest_plan(
            commit=COMMIT,
            manifest="manifest.json",
            variant="universal",
            event_name="push",
            prepare_tag="",
            key=KEY,
            fetch_manifest=fetch,
        )
        self.assertTrue(plan.used_universal_supplement)
        self.assertEqual(plan.tui_arch, "universal")
        self.assertFalse(plan.arm64_only)
        self.assertTrue(plan.manifest_url.endswith("/manifest-universal.json"))
        self.assertEqual(len(urls), 2)

    def test_resolve_tui_manifest_plan_missing_x86_policy(self) -> None:
        arm_only = {"binaries": {"cmux-tui-aarch64-apple-darwin": "1" * 64}}

        # Push tag fails closed.
        with self.assertRaisesRegex(MOD.ReleaseHelperError, "::error title=No Intel CLI::"):
            MOD.resolve_tui_manifest_plan(
                commit=COMMIT,
                manifest="manifest.json",
                variant="universal",
                event_name="push",
                prepare_tag="",
                key=KEY,
                fetch_manifest=lambda _u: arm_only,
            )

        # workflow_dispatch with PREPARE_TAG fails closed.
        with self.assertRaisesRegex(MOD.ReleaseHelperError, "::error title=No Intel CLI::"):
            MOD.resolve_tui_manifest_plan(
                commit=COMMIT,
                manifest="manifest.json",
                variant="universal",
                event_name="workflow_dispatch",
                prepare_tag="v2.0.0",
                key=KEY,
                fetch_manifest=lambda _u: arm_only,
            )

        # workflow_dispatch dry-run for x86_64 fails closed.
        with self.assertRaisesRegex(MOD.ReleaseHelperError, "for x86_64 variant"):
            MOD.resolve_tui_manifest_plan(
                commit=COMMIT,
                manifest="manifest.json",
                variant="x86_64",
                event_name="workflow_dispatch",
                prepare_tag="",
                key=KEY,
                fetch_manifest=lambda _u: arm_only,
            )

        # workflow_dispatch dry-run for universal falls back to arm64-only with warning.
        plan = MOD.resolve_tui_manifest_plan(
            commit=COMMIT,
            manifest="manifest.json",
            variant="universal",
            event_name="workflow_dispatch",
            prepare_tag="",
            key=KEY,
            fetch_manifest=lambda _u: arm_only,
        )
        self.assertTrue(plan.arm64_only)
        self.assertEqual(plan.tui_arch, "arm64")
        self.assertIn("::warning title=arm64-only CLI::", plan.warning or "")

    def test_verify_cli_symlinks(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            bin_dir = Path(tmp)
            (bin_dir / "cmux").write_text("", encoding="utf-8")
            (bin_dir / "cmux-tui").symlink_to("cmux")
            (bin_dir / "acpmux").symlink_to("cmux")
            MOD.verify_cli_symlinks(bin_dir)

            (bin_dir / "acpmux").unlink()
            (bin_dir / "acpmux").symlink_to("other")
            with self.assertRaisesRegex(MOD.ReleaseHelperError, "bin/acpmux"):
                MOD.verify_cli_symlinks(bin_dir)

            (bin_dir / "acpmux").unlink()
            (bin_dir / "acpmux").write_text("not a symlink", encoding="utf-8")
            with self.assertRaisesRegex(MOD.ReleaseHelperError, "bin/acpmux"):
                MOD.verify_cli_symlinks(bin_dir)

    def test_find_screen_sharing_helper(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            app = Path(tmp) / "cmux.app"
            with self.assertRaisesRegex(MOD.ReleaseHelperError, "no Screen Sharing helper"):
                MOD.find_screen_sharing_helper(app)
            helper = app / "Contents/Library/cmux Screen Sharing Helper.app/Contents/MacOS/cmux-screen-sharing"
            helper.parent.mkdir(parents=True)
            helper.write_text("#!/bin/sh\n", encoding="utf-8")
            # Not executable yet -> must reject.
            helper.chmod(0o644)
            with self.assertRaisesRegex(MOD.ReleaseHelperError, "no Screen Sharing helper"):
                MOD.find_screen_sharing_helper(app)
            helper.chmod(0o755)
            self.assertEqual(MOD.find_screen_sharing_helper(app), helper)

    def test_should_use_static_sidecar_check(self) -> None:
        self.assertTrue(MOD.should_use_static_sidecar_check(mode="universal", force_static_only=False, variant="universal", host_machine="arm64"))
        self.assertTrue(MOD.should_use_static_sidecar_check(mode="variant", force_static_only=True, variant="arm64", host_machine="arm64"))
        self.assertTrue(MOD.should_use_static_sidecar_check(mode="variant", force_static_only=False, variant="x86_64", host_machine="arm64"))
        self.assertFalse(MOD.should_use_static_sidecar_check(mode="variant", force_static_only=False, variant="arm64", host_machine="arm64"))
        self.assertFalse(MOD.should_use_static_sidecar_check(mode="variant", force_static_only=False, variant="universal", host_machine="arm64"))
        self.assertFalse(MOD.should_use_static_sidecar_check(mode="variant", force_static_only=False, variant="x86_64", host_machine="x86_64"))


class EndToEndCLITests(unittest.TestCase):
    def _write_exe(self, path: Path, body: str) -> None:
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(body, encoding="utf-8")
        path.chmod(0o755)

    def test_stage_helpers_cli_dry_run_and_presign_skip(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            fake_bin = root / "bin"
            ghostty_log = root / "ghostty.log"
            install_log = root / "install.log"
            caps_log = root / "caps.log"
            gh_env = root / "gh.env"
            gh_env.write_text("", encoding="utf-8")

            self._write_exe(
                root / "scripts/install-prebuilt-ghostty-cli-helper.sh",
                f"#!/bin/bash\nprintf '%s\\n' \"$@\" > {str(ghostty_log)!r}\n",
            )
            self._write_exe(
                root / "scripts/install-cmux-tui-client.sh",
                f"#!/bin/bash\nprintf '%s\\n' \"$@\" > {str(install_log)!r}\n",
            )
            self._write_exe(
                root / "scripts/cmux-next/check-daemon-capabilities.sh",
                f"#!/bin/bash\nprintf '%s\\n' \"$@\" > {str(caps_log)!r}\n",
            )
            arm_only_json = json.dumps({"binaries": {"cmux-tui-aarch64-apple-darwin": "1" * 64}})
            self._write_exe(
                fake_bin / "curl",
                f"#!/bin/bash\nprintf '%s' {arm_only_json!r}\n",
            )

            env = {
                **os.environ,
                "PATH": f"{fake_bin}:{os.environ['PATH']}",
                "RUNNER_TEMP": str(root),
                "GITHUB_ENV": str(gh_env),
                "GITHUB_EVENT_NAME": "workflow_dispatch",
                "PREPARE_TAG": "",
                "RELEASE_VARIANT": "universal",
                "CMUX_TUI_CLIENT_COMMIT": COMMIT,
                "CMUX_TUI_CLIENT_MANIFEST": "manifest.json",
                "CMUX_TUI_CLIENT_KEY": KEY,
            }
            res = subprocess.run(
                [sys.executable, "-IB", str(SCRIPT), "stage-helpers"],
                cwd=root,
                env=env,
                capture_output=True,
                text=True,
            )
            self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
            self.assertTrue(ghostty_log.exists())
            self.assertIn("--arch\narm64\n", install_log.read_text(encoding="utf-8"))
            self.assertIn("--static-only", caps_log.read_text(encoding="utf-8"))
            gh_env_text = gh_env.read_text(encoding="utf-8")
            self.assertIn("CMUX_TUI_ARM64_ONLY=1\n", gh_env_text)
            self.assertIn("RELEASE_HELPERS=", gh_env_text)

            # PRESIGN_NEEDS_METADATA=true must skip install-prebuilt-ghostty-cli-helper.sh.
            ghostty_log.unlink()
            res2 = subprocess.run(
                [sys.executable, "-IB", str(SCRIPT), "stage-helpers"],
                cwd=root,
                env={**env, "PRESIGN_NEEDS_METADATA": "true", "RELEASE_VARIANT": "arm64"},
                capture_output=True,
                text=True,
            )
            self.assertEqual(res2.returncode, 0, res2.stdout + res2.stderr)
            self.assertFalse(ghostty_log.exists())

    def test_bundle_helpers_cli_and_presign_metadata(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            fake_bin = root / "bin"
            helpers = root / "staged-helpers"
            helpers.mkdir()
            (helpers / "cmux-tui.version").write_text("v1.0.0\n", encoding="utf-8")
            (helpers / "cmux").write_text("fake-cli", encoding="utf-8")
            (helpers / "cmux-tui").symlink_to("cmux")
            (helpers / "acpmux").symlink_to("cmux")

            app = root / "build-universal/Build/Products/Release/cmux.app"
            strip_log = root / "strip.log"
            self._write_exe(
                root / "scripts/strip-release-bundle.sh",
                f"#!/bin/bash\nprintf '%s\\n' \"$@\" > {str(strip_log)!r}\n",
            )
            self._write_exe(
                fake_bin / "lipo",
                "#!/bin/bash\necho 'arm64 x86_64'\n",
            )

            env = {
                **os.environ,
                "CMUX_LIPO_BIN": str(fake_bin / "lipo"),
                "RELEASE_HELPERS": str(helpers),
                "NIGHTLY_COMPILE_ARCHS": "arm64 x86_64",
            }
            # Without PRESIGN_NEEDS_METADATA: rsyncs only, does not strip.
            res = subprocess.run(
                [sys.executable, "-IB", str(SCRIPT), "bundle-helpers", "--app", str(app)],
                cwd=root,
                env=env,
                capture_output=True,
                text=True,
            )
            self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
            self.assertFalse(strip_log.exists())
            self.assertTrue((app / "Contents/Resources/bin/cmux").is_file())

            # With PRESIGN_NEEDS_METADATA=true: checks archs + symlinks + strips.
            res2 = subprocess.run(
                [sys.executable, "-IB", str(SCRIPT), "bundle-helpers", "--app", str(app)],
                cwd=root,
                env={**env, "PRESIGN_NEEDS_METADATA": "true"},
                capture_output=True,
                text=True,
            )
            self.assertEqual(res2.returncode, 0, res2.stdout + res2.stderr)
            self.assertTrue(strip_log.exists())

            # Missing cmux-tui.version fails closed.
            (helpers / "cmux-tui.version").unlink()
            res3 = subprocess.run(
                [sys.executable, "-IB", str(SCRIPT), "bundle-helpers", "--app", str(app)],
                cwd=root,
                env=env,
                capture_output=True,
                text=True,
            )
            self.assertNotEqual(res3.returncode, 0)

    def test_verify_archs_cli_universal_and_variant(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            fake_bin = root / "bin"
            app = root / "build-universal/Build/Products/Release/cmux.app"
            (app / "Contents/MacOS").mkdir(parents=True)
            (app / "Contents/Resources/bin").mkdir(parents=True)
            (app / "Contents/MacOS/cmux").write_text("", encoding="utf-8")
            for name in ("ghostty", "optchat-chief", "cmux-mobile-host", "cmux-diff-sidecar"):
                (app / "Contents/Resources/bin" / name).write_text("", encoding="utf-8")
            screen = app / "Contents/Library/cmux Screen Sharing Helper.app/Contents/MacOS/cmux-screen-sharing"
            self._write_exe(screen, "#!/bin/sh\n")

            sidecar_log = root / "sidecar.log"
            self._write_exe(
                root / "scripts/verify-diff-sidecar-artifact.sh",
                f"#!/bin/bash\nprintf '%s\\n' \"$@\" > {str(sidecar_log)!r}\n",
            )
            self._write_exe(
                fake_bin / "lipo",
                "#!/bin/bash\n"
                "case \"$2\" in\n"
                "  */bin/cmux) echo \"${FAKE_CLI_ARCHS:-arm64 x86_64}\" ;;\n"
                "  *) echo \"${FAKE_ARCHS:-arm64 x86_64}\" ;;\n"
                "esac\n",
            )
            self._write_exe(
                fake_bin / "otool",
                "#!/bin/bash\nprintf 'Load command 1\\n  cmd LC_BUILD_VERSION\\n  sdk %s\\n' \"${FAKE_APP_SDK:-27.2}\"\n",
            )
            self._write_exe(
                fake_bin / "xcrun",
                "#!/bin/bash\necho \"${FAKE_SELECTED_SDK:-27.2}\"\n",
            )

            base_env = {
                **os.environ,
                "PATH": f"{fake_bin}:{os.environ['PATH']}",
                "CMUX_LIPO_BIN": str(fake_bin / "lipo"),
                "NIGHTLY_COMPILE_ARCHS": "arm64 x86_64",
                "RELEASE_VARIANT": "universal",
            }
            # Universal mode succeeds WITHOUT bin/cmux and forces --static-only.
            res = subprocess.run(
                [sys.executable, "-IB", str(SCRIPT), "verify-archs", "--mode", "universal", "--static-only", "--app", str(app)],
                cwd=root,
                env=base_env,
                capture_output=True,
                text=True,
            )
            self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
            self.assertIn("--static-only", sidecar_log.read_text(encoding="utf-8").splitlines())

            # Variant mode requires bin/cmux and symlinks.
            (app / "Contents/Resources/bin/cmux").write_text("", encoding="utf-8")
            (app / "Contents/Resources/bin/cmux-tui").symlink_to("cmux")
            (app / "Contents/Resources/bin/acpmux").symlink_to("cmux")
            res2 = subprocess.run(
                [sys.executable, "-IB", str(SCRIPT), "verify-archs", "--mode", "variant", "--app", str(app)],
                cwd=root,
                env={**base_env, "CMUX_TUI_ARM64_ONLY": "1", "FAKE_CLI_ARCHS": "arm64"},
                capture_output=True,
                text=True,
            )
            self.assertEqual(res2.returncode, 0, res2.stdout + res2.stderr)
            self.assertNotIn("--static-only", sidecar_log.read_text(encoding="utf-8").splitlines())

            # SDK mismatch fails closed.
            res3 = subprocess.run(
                [sys.executable, "-IB", str(SCRIPT), "verify-archs", "--mode", "variant", "--app", str(app)],
                cwd=root,
                env={**base_env, "FAKE_APP_SDK": "26.4", "FAKE_SELECTED_SDK": "27.2"},
                capture_output=True,
                text=True,
            )
            self.assertNotEqual(res3.returncode, 0)


class WorkflowWiringTests(unittest.TestCase):
    def test_release_workflow_delegates_helper_and_arch_steps(self) -> None:
        wf = yaml.safe_load(WORKFLOW.read_text(encoding="utf-8"))
        univ_steps = {s.get("name"): s for s in wf["jobs"]["build-universal"]["steps"] if isinstance(s, dict)}
        self.assertEqual(
            univ_steps["Verify binary architectures"]["run"].strip(),
            "python3 -IB .github/scripts/public_release_helpers.py verify-archs --mode universal --static-only",
        )
        for job_name in ("build-sign-notarize", "build-sign-notarize-blacksmith"):
            steps = {s.get("name"): s for s in wf["jobs"][job_name]["steps"] if isinstance(s, dict)}
            self.assertEqual(
                steps["Install universal Ghostty CLI helper"]["run"].strip(),
                "python3 -IB .github/scripts/public_release_helpers.py stage-helpers",
            )
            self.assertEqual(
                steps["Bundle verified release helpers"]["run"].strip(),
                "python3 -IB .github/scripts/public_release_helpers.py bundle-helpers",
            )
            self.assertEqual(
                steps["Verify binary architectures"]["run"].strip(),
                "python3 -IB .github/scripts/public_release_helpers.py verify-archs --mode variant",
            )


if __name__ == "__main__":
    unittest.main()
