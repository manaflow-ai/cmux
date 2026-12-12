#!/usr/bin/env python3
"""Tests for the Windows desktop browser GA security parity gate (CMUX-2540).

Verifies that:
1. Daemon-only Windows MSIs (strictly matching the 5 daemon executables)
   pass normal verification while failing `--require-browser-ga`.
2. Any Windows MSI carrying non-daemon payloads (including malformed `files`,
   `WebView2Loader.dll`, `cmux-app-host.exe`, `libcef.dll`, etc.) or any
   Windows CEF manifest entry (including arch-qualified keys like
   `windows_x86_64`, `win64`, or asset URLs) is refused unless App-Bound
   Encryption (dedicated Authenticode-signed elevation service + valid non-nil,
   non-Chrome CLSID), Windows TPM DBSC verification, release signing, and
   Chromium GN security flags are all positively proven.
3. Missing `cef-manifest.json` or `protect.rs` fails closed.
4. `protect.rs` source verification catches POSIX plaintext fallbacks on
   Windows, machine-wide DPAPI, missing `CRYPTPROTECT_UI_FORBIDDEN`, and
   missing buffer zeroization.
"""
import importlib.util
import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[3]
GATE_SCRIPT = REPO_ROOT / "scripts" / "ci" / "check-windows-security-parity.py"
CMUX_TEST_CLSID = "{9E4B7F10-2C8A-4D53-9A1E-4F6B8C2D1E3A}"


def load_gate():
    spec = importlib.util.spec_from_file_location("check_windows_security_parity", GATE_SCRIPT)
    assert spec is not None and spec.loader is not None
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def valid_browser_msi_manifest():
    return {
        "version": "1.2.0",
        "msi_version": "1.2.0",
        "target": "x86_64-pc-windows-msvc",
        "file": "cmux-x86_64-pc-windows-msvc.msi",
        "signed": True,
        "signer": "release",
        "files": {
            "cmux.exe": 1024,
            "cmux-browser.exe": 4096,
            "libcef.dll": 8192,
            "cmux_elevation_service.exe": 2048,
        },
        "windows_browser_security": {
            "app_bound_encryption": {
                "enabled": True,
                "elevation_service_binary": "cmux_elevation_service.exe",
                "elevation_service_clsid": CMUX_TEST_CLSID,
                "authenticode_signed": True,
            },
            "tpm_dbsc": {
                "enabled": True,
                "enable_bound_session_credentials": True,
                "verified_on_windows_tpm": True,
                "evidence_ref": "https://github.com/manaflow-ai/cmux/pull/99999",
            },
        },
    }


def valid_windows_cef_entry():
    return {
        "version": "cef-159.0.0-cmux.2",
        "arch": "x86_64",
        "gn_args": {
            "dcheck_always_on": False,
            "v8_enable_sandbox": True,
            "enable_bound_session_credentials": True,
            "safe_browsing_mode": 1,
        },
        "app_bound_encryption": {
            "enabled": True,
            "elevation_service_binary": "cmux_elevation_service.exe",
            "elevation_service_clsid": CMUX_TEST_CLSID,
            "authenticode_signed": True,
        },
        "tpm_dbsc": {
            "enabled": True,
            "enable_bound_session_credentials": True,
            "verified_on_windows_tpm": True,
            "evidence_ref": "https://github.com/manaflow-ai/cmux/pull/99999",
        },
    }


class WindowsSecurityParityGateTests(unittest.TestCase):
    def test_daemon_only_msi_passes_default_and_fails_require_browser_ga(self):
        gate = load_gate()
        daemon_manifest = {
            "version": "0.1.0",
            "msi_version": "0.1.0",
            "signed": False,
            "signer": "test",
            "files": {
                "cmux.exe": 100,
                "cmux-tui-hook.exe": 100,
                "cmux-tui-host.exe": 100,
                "cmux-relay.exe": 100,
                "chatmux-relay.exe": 100,
            },
        }
        self.assertEqual(gate.check_msi_manifest(daemon_manifest, require_browser_ga=False), [])
        errors = gate.check_msi_manifest(daemon_manifest, require_browser_ga=True)
        self.assertTrue(any("App-Bound Encryption" in e for e in errors), errors)
        self.assertTrue(any("TPM DBSC" in e for e in errors), errors)

    def test_malformed_or_non_daemon_files_fail_closed(self):
        gate = load_gate()
        for bad_files in (None, {}, ["cmux.exe"], {"cmux.exe": 0}):
            errors = gate.check_msi_manifest({"version": "1.0.0", "files": bad_files})
            self.assertTrue(len(errors) >= 1, (bad_files, errors))

        for extra_bin in ("WebView2Loader.dll", "cmux-app-host.exe", "cmux_browser.exe", "cef.pak"):
            m = {
                "version": "1.0.0",
                "signed": True,
                "signer": "release",
                "files": {"cmux.exe": 100, extra_bin: 500},
            }
            errors = gate.check_msi_manifest(m)
            self.assertTrue(any("App-Bound Encryption" in e for e in errors), (extra_bin, errors))

    def test_browser_msi_with_complete_abe_and_tpm_dbsc_passes(self):
        gate = load_gate()
        self.assertEqual(gate.check_msi_manifest(valid_browser_msi_manifest(), require_browser_ga=True), [])

    def test_browser_msi_refuses_bad_abe_clsid_binary_or_signer(self):
        gate = load_gate()

        missing_bin = valid_browser_msi_manifest()
        del missing_bin["files"]["cmux_elevation_service.exe"]
        self.assertTrue(any("cmux_elevation_service.exe" in e for e in gate.check_msi_manifest(missing_bin)))

        zero_bin = valid_browser_msi_manifest()
        zero_bin["files"]["cmux_elevation_service.exe"] = 0
        self.assertTrue(any("positive" in e for e in gate.check_msi_manifest(zero_bin)))

        reused_daemon = valid_browser_msi_manifest()
        reused_daemon["windows_browser_security"]["app_bound_encryption"]["elevation_service_binary"] = "cmux.exe"
        self.assertTrue(any("dedicated service binary" in e for e in gate.check_msi_manifest(reused_daemon)))

        unsigned = valid_browser_msi_manifest()
        unsigned["windows_browser_security"]["app_bound_encryption"]["authenticode_signed"] = False
        self.assertTrue(any("Authenticode" in e for e in gate.check_msi_manifest(unsigned)))

        test_signer = valid_browser_msi_manifest()
        test_signer["signer"] = "test"
        self.assertTrue(any('signer = "release"' in e for e in gate.check_msi_manifest(test_signer)))

        for bad_clsid in (
            "not-a-guid",
            "{9E4B7F10-2C8A-4D53-9A1E-4F6B8C2D1E3A",
            "9E4B7F10-2C8A-4D53-9A1E-4F6B8C2D1E3A}",
            "{00000000-0000-0000-0000-000000000000}",
            "{708860E0-F641-4611-8895-7D867DD3675B}",
        ):
            m = valid_browser_msi_manifest()
            m["windows_browser_security"]["app_bound_encryption"]["elevation_service_clsid"] = bad_clsid
            errors = gate.check_msi_manifest(m)
            self.assertTrue(any("CLSID" in e or "nil GUID" in e for e in errors), (bad_clsid, errors))

    def test_browser_msi_refuses_unverified_or_placeholder_tpm_dbsc(self):
        gate = load_gate()
        manifest = valid_browser_msi_manifest()
        manifest["windows_browser_security"]["tpm_dbsc"]["verified_on_windows_tpm"] = False
        self.assertTrue(any("TPM DBSC" in e for e in gate.check_msi_manifest(manifest)))

        for bad_ref in ("", "   ", "TBD", "none", "placeholder"):
            m = valid_browser_msi_manifest()
            m["windows_browser_security"]["tpm_dbsc"]["evidence_ref"] = bad_ref
            self.assertTrue(any("evidence_ref" in e for e in gate.check_msi_manifest(m)), bad_ref)

    def test_windows_cef_manifest_detects_arch_qualified_and_asset_entries(self):
        gate = load_gate()
        for key in ("windows", "windows_x86_64", "win64", "Windows"):
            good = {"version": "cef-159.0.0-cmux.2", key: valid_windows_cef_entry()}
            self.assertEqual(gate.check_cef_manifest(good), [], key)

            bad = {"version": "cef-159.0.0-cmux.2", key: {"asset": "cef-159-windows-x86_64.tar.xz"}}
            errors = gate.check_cef_manifest(bad)
            self.assertTrue(any("gn_args" in e for e in errors), (key, errors))
            self.assertTrue(any("App-Bound Encryption" in e for e in errors), (key, errors))

        nested_asset = {
            "version": "cef-159.0.0-cmux.2",
            "x86_64": {"asset": "cef-159-pc-windows-msvc.zip"},
        }
        self.assertTrue(any("App-Bound Encryption" in e for e in gate.check_cef_manifest(nested_asset)))

        no_v8 = {"windows_x86_64": valid_windows_cef_entry()}
        no_v8["windows_x86_64"]["gn_args"]["v8_enable_sandbox"] = False
        self.assertTrue(any("v8_enable_sandbox" in e for e in gate.check_cef_manifest(no_v8)))

        no_dbsc = {"windows_x86_64": valid_windows_cef_entry()}
        no_dbsc["windows_x86_64"]["gn_args"]["enable_bound_session_credentials"] = False
        self.assertTrue(any("enable_bound_session_credentials" in e for e in gate.check_cef_manifest(no_dbsc)))

        no_sb = {"windows_x86_64": valid_windows_cef_entry()}
        no_sb["windows_x86_64"]["gn_args"]["safe_browsing_mode"] = 0
        self.assertTrue(any("safe_browsing_mode" in e for e in gate.check_cef_manifest(no_sb)))

    def test_missing_cef_manifest_fails_closed(self):
        gate = load_gate()
        errors = gate.run_checks(REPO_ROOT, cef_manifest_path="/nonexistent/cef-manifest.json")
        self.assertTrue(any("missing CEF manifest" in e for e in errors), errors)

    def test_protect_rs_audit_catches_real_regressions_and_passes_live_repo(self):
        gate = load_gate()
        live_src = (REPO_ROOT / "cmux-tui" / "crates" / "cmux-server" / "src" / "pairing" / "protect.rs").read_text(
            encoding="utf-8"
        )
        self.assertEqual(gate.check_protect_source(live_src), [])

        # Regression 1: adding POSIX plaintext fallback on Windows in supported()
        bad_supported = live_src.replace("protection == DPAPI", 'protection == DPAPI || protection == "posix-private-file-v1"', 1)
        self.assertTrue(len(gate.check_protect_source(bad_supported)) >= 1)

        # Regression 2: removing #[cfg(not(windows))] guard on POSIX in open()
        bad_open = live_src.replace("#[cfg(not(windows))]\n    if protection == POSIX", "if protection == POSIX")
        self.assertTrue(len(gate.check_protect_source(bad_open)) >= 1)

        # Regression 3: passing flag 0 instead of CRYPTPROTECT_UI_FORBIDDEN
        bad_flags = live_src.replace("CRYPTPROTECT_UI_FORBIDDEN,\n                    &mut output", "0,\n                    &mut output", 1)
        self.assertTrue(len(gate.check_protect_source(bad_flags)) >= 1)

        # Regression 4: using CRYPTPROTECT_LOCAL_MACHINE
        bad_machine = live_src.replace("const CRYPTPROTECT_UI_FORBIDDEN: u32 = 0x1;", "const CRYPTPROTECT_UI_FORBIDDEN: u32 = 0x1;\nconst CRYPTPROTECT_LOCAL_MACHINE: u32 = 0x4;")
        self.assertTrue(any("CRYPTPROTECT_LOCAL_MACHINE" in e for e in gate.check_protect_source(bad_machine)))

        # Regression 5: removing zeroization of decrypted DPAPI output
        bad_zeroize = live_src.replace("zeroize::Zeroize::zeroize(slice);", "// dropped")
        self.assertTrue(any("zeroize" in e for e in gate.check_protect_source(bad_zeroize)))

    def test_cli_runs_against_live_repo(self):
        proc = subprocess.run(
            [sys.executable, str(GATE_SCRIPT), "--repo-root", str(REPO_ROOT)],
            capture_output=True,
            text=True, stdin=subprocess.DEVNULL
        )
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)

    def test_cli_fails_on_browser_msi_without_abe(self):
        with tempfile.TemporaryDirectory() as tmp:
            bad_msi = Path(tmp) / "cmux.msi.json"
            bad_msi.write_text(
                json.dumps(
                    {
                        "version": "1.0.0",
                        "signed": True,
                        "signer": "release",
                        "files": {"cmux.exe": 100, "libcef.dll": 5000},
                    }
                ),
                encoding="utf-8",
            )
            proc = subprocess.run(
                [
                    sys.executable,
                    str(GATE_SCRIPT),
                    "--repo-root",
                    str(REPO_ROOT),
                    "--msi-manifest",
                    str(bad_msi),
                ],
                capture_output=True,
                text=True, stdin=subprocess.DEVNULL
            )
            self.assertNotEqual(proc.returncode, 0, proc.stdout + proc.stderr)
            self.assertIn("App-Bound Encryption", proc.stderr + proc.stdout)


if __name__ == "__main__":
    unittest.main()
