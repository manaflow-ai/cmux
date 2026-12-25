#!/usr/bin/env python3
"""Fast (<10s) synthetic release bundle permissions preflight for PRs.

Exercises embed-cef.sh, embed-provisioning-profile.sh, prepare-release-app-modes.py,
and release.yml/nightly.yml wiring to catch 0600 helper plists, 0600 provisioning
profiles, or unreadable bundle entries before a 35-minute release/notarization run.
"""
# guard-inputs: scripts/cmux-next/embed-cef.sh scripts/cmux-next/cef-locale-allowlist.sh scripts/prepare-release-app-modes.py scripts/ci/nightly-steps/embed-provisioning-profile.sh .github/workflows/release.yml .github/workflows/nightly.yml tests/test_release_bundle_permissions_preflight.py
from __future__ import annotations

import base64
import os
from pathlib import Path
import stat
import subprocess
import sys
import tempfile
import unittest

import yaml

ROOT = Path(__file__).resolve().parents[1]
EMBED_CEF = ROOT / "scripts/cmux-next/embed-cef.sh"
PREPARE_MODES = ROOT / "scripts/prepare-release-app-modes.py"
EMBED_PROFILE = ROOT / "scripts/ci/nightly-steps/embed-provisioning-profile.sh"
RELEASE_WORKFLOW = ROOT / ".github/workflows/release.yml"
NIGHTLY_WORKFLOW = ROOT / ".github/workflows/nightly.yml"

CEF_HELPER_SUFFIXES = ("", " (GPU)", " (Renderer)", " (Plugin)", " (Alerts)")


def mode_bits(path: Path) -> int:
    return stat.S_IMODE(path.lstat().st_mode)


class ReleaseBundlePermissionsPreflightTests(unittest.TestCase):
    def test_prepare_release_app_modes_normalizes_full_synthetic_bundle(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "scripts").symlink_to((ROOT / "scripts").resolve(), target_is_directory=True)
            app = root / "build-universal/Build/Products/Release/cmux.app"

            dirs_to_tighten: list[Path] = []
            data_files: list[Path] = []
            exec_files: list[Path] = []

            for rel_dir in (
                "Contents/MacOS",
                "Contents/Resources/bin",
                "Contents/Frameworks",
                "Contents/Library/cmux Helper.app/Contents/MacOS",
            ):
                d = app / rel_dir
                d.mkdir(parents=True, exist_ok=True)
                dirs_to_tighten.append(d)

            for suffix in CEF_HELPER_SUFFIXES:
                helper_dir = app / f"Contents/Frameworks/cmux Helper{suffix}.app/Contents"
                (helper_dir / "MacOS").mkdir(parents=True, exist_ok=True)
                dirs_to_tighten.extend([helper_dir.parent, helper_dir, helper_dir / "MacOS"])
                plist = helper_dir / "Info.plist"
                plist.write_bytes(b"<plist>helper</plist>")
                data_files.append(plist)
                exe = helper_dir / f"MacOS/cmux Helper{suffix}"
                exe.write_bytes(b"#!/bin/sh\n")
                exec_files.append(exe)

            for rel in (
                "Contents/Info.plist",
                "Contents/embedded.provisionprofile",
                "Contents/Resources/bin/version with spaces",
                "Contents/Library/cmux Helper.app/Contents/Info.plist",
            ):
                f = app / rel
                f.write_bytes(b"fixture-data")
                data_files.append(f)

            for rel in (
                "Contents/MacOS/cmux",
                "Contents/Resources/bin/cmux",
                "Contents/Resources/bin/ghostty",
                "Contents/Resources/bin/optchat-chief",
                "Contents/Resources/bin/cmux-mobile-host",
                "Contents/Resources/bin/cmux-diff-sidecar",
                "Contents/Library/cmux Helper.app/Contents/MacOS/cmux-screen-sharing",
            ):
                f = app / rel
                f.write_bytes(b"fixture-bin")
                exec_files.append(f)

            outside = root / "outside-secret"
            outside.write_bytes(b"private")
            outside.chmod(0o600)
            (app / "Contents/Resources/bin/cmux-tui").symlink_to("cmux")
            (app / "Contents/Resources/bin/acpmux").symlink_to("cmux")
            (app / "Contents/Resources/bin/external-alias").symlink_to(outside)

            for f in data_files:
                f.chmod(0o600)
            for f in exec_files:
                f.chmod(0o700)
            for d in reversed(dirs_to_tighten):
                d.chmod(0o700)

            def run_prepare() -> subprocess.CompletedProcess[str]:
                return subprocess.run(
                    [sys.executable, "-I", "scripts/prepare-release-app-modes.py"],
                    cwd=root,
                    capture_output=True,
                    text=True,
                    timeout=10,
                )

            # RED: must refuse already-signed bundle without changing modes.
            codesig = app / "Contents/_CodeSignature"
            codesig.mkdir()
            self.assertNotEqual(run_prepare().returncode, 0)
            self.assertEqual(mode_bits(app / "Contents/embedded.provisionprofile"), 0o600)
            codesig.rmdir()

            # GREEN: normalizes all files to 0644/0755 and dirs to 0755.
            res = run_prepare()
            self.assertEqual(res.returncode, 0, res.stderr)
            for f in data_files:
                self.assertEqual(mode_bits(f), 0o644, f"expected 0644 on {f}")
            for f in exec_files:
                self.assertEqual(mode_bits(f), 0o755, f"expected 0755 on {f}")
            for d in dirs_to_tighten:
                self.assertEqual(mode_bits(d), 0o755, f"expected 0755 on {d}")
            self.assertEqual(mode_bits(outside), 0o600)
            self.assertTrue((app / "Contents/Resources/bin/external-alias").is_symlink())

            # Run the exact pre-notarization readability check from release.yml.
            unreadable = subprocess.run(
                [
                    "find",
                    str(app),
                    "!", "-type", "l",
                    "(", "!", "-perm", "-o=r", "-o", "(", "-type", "d", "!", "-perm", "-o=x", ")", ")",
                    "-print",
                ],
                capture_output=True,
                text=True,
                timeout=10,
            )
            self.assertEqual(unreadable.returncode, 0, unreadable.stderr)
            self.assertEqual(unreadable.stdout.strip(), "", unreadable.stdout)

            # RED: refuses hard-linked file and setuid bit.
            os.link(outside, app / "Contents/Resources/bin/hardlinked")
            hl = run_prepare()
            self.assertNotEqual(hl.returncode, 0)
            self.assertIn("hard-linked", hl.stderr)
            self.assertEqual(mode_bits(outside), 0o600)
            (app / "Contents/Resources/bin/hardlinked").unlink()

            suid = app / "Contents/Resources/bin/suid-helper"
            suid.write_bytes(b"x")
            suid.chmod(0o4755)
            sr = run_prepare()
            self.assertNotEqual(sr.returncode, 0)
            self.assertIn("unexpected mode", sr.stderr)

    def test_embed_cef_generates_world_readable_helper_plists_under_restrictive_umask(self):
        script_text = EMBED_CEF.read_text(encoding="utf-8")
        self.assertGreaterEqual(script_text.count('chmod 0644 "$tmp_plist"'), 2)
        self.assertIn('chmod 0644 "$plist"', script_text)
        self.assertIn('chmod 0644 "$host_app/Contents/Info.plist"', script_text)

        # Synthetically execute the real embed-cef.sh under umask 0077 (both Release and Debug)
        # with stubbed ensure-cef / build-cef-shim / sign-cef tools to prove every generated
        # helper Info.plist (including warm 0600 pre-existing plists) ends up 0644.
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            scripts_dir = root / "scripts"
            scripts_dir.mkdir()
            (scripts_dir / "embed-cef.sh").write_text(script_text, encoding="utf-8")
            (scripts_dir / "embed-cef.sh").chmod(0o755)
            (scripts_dir / "cef-locale-allowlist.sh").write_text(
                (ROOT / "scripts/cmux-next/cef-locale-allowlist.sh").read_text(encoding="utf-8"),
                encoding="utf-8",
            )
            (scripts_dir / "cef-pak-drop.py").write_text("#!/usr/bin/env python3\n", encoding="utf-8")
            (scripts_dir / "bundle-ublock.sh").write_text("#!/usr/bin/env bash\nexit 0\n", encoding="utf-8")
            (scripts_dir / "bundle-ublock.sh").chmod(0o755)

            cef_dir = root / "cef-dist"
            fw_dir = cef_dir / "Chromium Embedded Framework.framework"
            (fw_dir / "Libraries").mkdir(parents=True)
            (fw_dir / "Resources").mkdir(parents=True)
            (fw_dir / "Chromium Embedded Framework").write_bytes(b"cef-bin")
            (fw_dir / "Resources/Info.plist").write_text("<plist/>", encoding="utf-8")

            shim_out = root / "shim-out"
            shim_out.mkdir()
            for name in ("libcmux_cef_shim.dylib", "cmux-cef-helper", "cmux-chromium-host"):
                p = shim_out / name
                p.write_bytes(b"bin")
                p.chmod(0o755)
            (shim_out / ".build-key").write_text("synthetic-shim-key", encoding="utf-8")

            (scripts_dir / "cef-manifest.json").write_text('{"chromium":"131.0.0.0"}\n', encoding="utf-8")
            (scripts_dir / "cef-cache-root.sh").write_text(
                f"#!/usr/bin/env bash\necho '{root / 'cef-cache'}'\n",
                encoding="utf-8",
            )
            (scripts_dir / "cef-cache-root.sh").chmod(0o755)
            (scripts_dir / "ensure-cef.sh").write_text(f"#!/usr/bin/env bash\necho '{cef_dir}'\n", encoding="utf-8")
            (scripts_dir / "ensure-cef.sh").chmod(0o755)
            (scripts_dir / "build-cef-shim.sh").write_text(
                f"#!/usr/bin/env bash\necho '{shim_out}'\n",
                encoding="utf-8",
            )
            (scripts_dir / "build-cef-shim.sh").chmod(0o755)
            for noop in ("sign-cef.sh", "install-cef-credits.sh", "install-cef-license.sh"):
                s = scripts_dir / noop
                s.write_text("#!/usr/bin/env bash\nexit 0\n", encoding="utf-8")
                s.chmod(0o755)

            stub_bin = root / "bin"
            stub_bin.mkdir()
            for tool in ("codesign", "lipo"):
                t = stub_bin / tool
                t.write_text("#!/usr/bin/env bash\nexit 0\n", encoding="utf-8")
                t.chmod(0o755)
            ditto_stub = stub_bin / "ditto"
            ditto_stub.write_text('#!/usr/bin/env bash\nmkdir -p "$(dirname "$2")"\ncp -R "$1" "$2"\n', encoding="utf-8")
            ditto_stub.chmod(0o755)
            if not Path("/usr/bin/shasum").exists() and not any(
                (Path(d) / "shasum").exists() for d in os.environ.get("PATH", "").split(":") if d
            ):
                shasum = stub_bin / "shasum"
                shasum.write_text(
                    "#!/usr/bin/env python3\n"
                    "import hashlib, sys\n"
                    "for p in [a for a in sys.argv[1:] if not a.startswith('-') and a != '256']:\n"
                    "    print(hashlib.sha256(open(p, 'rb').read()).hexdigest(), p)\n",
                    encoding="utf-8",
                )
                shasum.chmod(0o755)

            build_dir = root / "build"
            app = build_dir / "cmux.app"
            (app / "Contents/MacOS").mkdir(parents=True)
            (app / "Contents/Frameworks").mkdir(parents=True)

            # Pre-seed one warm 0600 helper Info.plist to ensure embed-cef.sh repairs warm caches too.
            warm_plist = app / "Contents/Frameworks/cmux Helper (GPU).app/Contents/Info.plist"
            warm_plist.parent.mkdir(parents=True)
            warm_plist.write_text("<plist>stale</plist>", encoding="utf-8")
            warm_plist.chmod(0o600)

            for config in ("Release", "Debug"):
                derived_dir = root / f"derived-{config}"
                derived_dir.mkdir(exist_ok=True)
                env = dict(
                    os.environ,
                    PATH=f"{stub_bin}:{os.environ.get('PATH', '')}",
                    TARGET_BUILD_DIR=str(build_dir),
                    TARGET_TEMP_DIR=str(root / f"temp-{config}"),
                    DERIVED_FILE_DIR=str(derived_dir),
                    WRAPPER_NAME="cmux.app",
                    PRODUCT_NAME="cmux",
                    PRODUCT_BUNDLE_IDENTIFIER="com.cmuxterm.app",
                    MACOSX_DEPLOYMENT_TARGET="14.0",
                    MARKETING_VERSION="2.0.1",
                    CURRENT_PROJECT_VERSION="200",
                    CONFIGURATION=config,
                    ARCHS="arm64",
                    CMUX_CEF_EMBED_CACHE="0",
                    CMUX_NEXT_SKIP_UBLOCK="1",
                    CMUX_NEXT_REQUIRE_CEF="1",
                )
                (root / f"temp-{config}").mkdir(exist_ok=True)
                res = subprocess.run(
                    ["bash", "-c", f"umask 0077; bash '{scripts_dir / 'embed-cef.sh'}'"],
                    cwd=root,
                    env=env,
                    capture_output=True,
                    text=True,
                    timeout=15,
                )
                self.assertEqual(res.returncode, 0, f"{config}: {res.stdout}\n{res.stderr}")
                for suffix in CEF_HELPER_SUFFIXES:
                    hp = app / f"Contents/Frameworks/cmux Helper{suffix}.app/Contents/Info.plist"
                    self.assertTrue(hp.is_file(), f"missing {hp}")
                    self.assertEqual(mode_bits(hp), 0o644, f"{config}: expected 0644 on {hp}")
                host_plist = app / "Contents/Frameworks/cmux Chromium Host.app/Contents/Info.plist"
                if config == "Debug":
                    self.assertTrue(host_plist.is_file())
                    self.assertEqual(mode_bits(host_plist), 0o644)
                else:
                    self.assertFalse(host_plist.exists())

    def test_embed_provisioning_profile_installs_0644_under_restrictive_umask(self):
        script_text = EMBED_PROFILE.read_text(encoding="utf-8")
        self.assertIn('install -m 0644 "$TMP_PROFILE" "$PROFILE_PATH"', script_text)
        self.assertNotIn('cp "$TMP_PROFILE" "$PROFILE_PATH"', script_text)

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            stub_bin = root / "bin"
            stub_bin.mkdir()

            plist_buddy = stub_bin / "PlistBuddy"
            plist_buddy.write_text(
                "#!/usr/bin/env python3\n"
                "import sys\n"
                "cmd = sys.argv[2]\n"
                "if 'application-identifier' in cmd: print('7WLXT3NR37.com.cmuxterm.app.nightly')\n"
                "elif 'public-key-credential' in cmd: print('true')\n"
                "elif 'ExpirationDate' in cmd: print('Wed Dec 31 23:59:59 UTC 2099')\n"
                "elif 'ProvisionsAllDevices' in cmd: print('true')\n",
                encoding="utf-8",
            )
            plist_buddy.chmod(0o755)

            sec = stub_bin / "security"
            sec.write_text("#!/usr/bin/env bash\necho '<plist/>'\n", encoding="utf-8")
            sec.chmod(0o755)

            # Redirect /usr/libexec/PlistBuddy to stub so the exact script executes on Linux too.
            patched = root / "embed-provisioning-profile.sh"
            patched.write_text(
                script_text.replace("/usr/libexec/PlistBuddy", str(plist_buddy)),
                encoding="utf-8",
            )
            patched.chmod(0o755)

            app = root / "cmux NIGHTLY.app"
            (app / "Contents").mkdir(parents=True)
            entitlements = root / "entitlements.plist"
            entitlements.write_text("<plist/>", encoding="utf-8")

            raw_profile = b"synthetic-cms-provisioning-profile-payload"
            env = dict(
                os.environ,
                PATH=f"{stub_bin}:{os.environ.get('PATH', '')}",
                APP_PROVISIONING_PROFILE_BASE64=base64.b64encode(raw_profile).decode("ascii"),
                PROFILE_SECRET_NAME="APPLE_NIGHTLY_PROVISIONING_PROFILE_BASE64",
                CHANNEL="NIGHTLY",
                CHANNEL_APP_PATH=str(app),
                CHANNEL_BUNDLE_ID="com.cmuxterm.app.nightly",
                CHANNEL_ENTITLEMENTS=str(entitlements),
            )
            res = subprocess.run(
                ["bash", "-e", "-c", f"umask 0077; bash -e '{patched}'"],
                cwd=root,
                env=env,
                capture_output=True,
                text=True,
                timeout=10,
            )
            self.assertEqual(res.returncode, 0, f"{res.stdout}\n{res.stderr}")
            dest = app / "Contents/embedded.provisionprofile"
            self.assertTrue(dest.is_file())
            self.assertEqual(dest.read_bytes(), raw_profile)
            self.assertEqual(mode_bits(dest), 0o644)

    def test_release_and_nightly_workflows_enforce_readable_permissions(self):
        rel = yaml.safe_load(RELEASE_WORKFLOW.read_text(encoding="utf-8"))
        steps = rel["jobs"]["build-sign-notarize"]["steps"]
        names = [s.get("name") for s in steps]
        prepare_idx = names.index("Prepare public app permissions")
        self.assertLess(names.index("Strip release binaries"), prepare_idx)
        self.assertLess(prepare_idx, names.index("Import signing cert"))
        self.assertLess(names.index("Import signing cert"), names.index("Codesign app"))
        self.assertIn("scripts/prepare-release-app-modes.py", steps[prepare_idx]["run"])

        profile_run = steps[names.index("Embed release provisioning profile")]["run"]
        self.assertIn('install -m 0644 "$TMP_PROFILE" "$PROFILE_PATH"', profile_run)

        notary_run = steps[names.index("Notarize app")]["run"]
        self.assertLess(
            notary_run.index("check the app is readable by every user"),
            notary_run.index("notarytool submit"),
        )

        nightly_text = NIGHTLY_WORKFLOW.read_text(encoding="utf-8")
        self.assertIn("scripts/ci/nightly-steps/embed-provisioning-profile.sh", nightly_text)


if __name__ == "__main__":
    unittest.main()
