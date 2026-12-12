#!/usr/bin/env python3
"""cmux NEXT DEV signs with main's scripts/sign-cmux-bundle.sh: its Chromium engine, remote browser host and
Screen Sharing helper must be signed the way NIGHTLY's signer (feat-cmux-next) signs them.

Leo, 2026-12-10: "speaking of dev builds and stuff, i want to make sure it's at near enough full parity with
the existing nightly/release candidate stuff and there's no odd funky bugs with it. generally that's the case."

The DEV publisher (cmux-next-dev-daily.yml) runs from main and signs the feat-cmux-next app with main's signer.
Once the DEV app embeds the Chromium engine (as NIGHTLY does), main's generic `--deep` framework loop would sign
its helper apps with no entitlements: under the hardened runtime the plain, GPU and Renderer helpers then cannot
reserve V8's code range and every page process dies with SIGTRAP. sign-cef.sh, remote-browser-host-layout.sh,
check-cef-helper-jit.sh and codesign-retry.sh are feat-cmux-next's own copies.
"""
from __future__ import annotations

import os
import stat
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SIGNER = ROOT / "scripts/sign-cmux-bundle.sh"
SIGN_CEF = ROOT / "scripts/cmux-next/sign-cef.sh"
RBH_LAYOUT = ROOT / "scripts/cmux-next/remote-browser-host-layout.sh"
JIT_CHECK = ROOT / "scripts/cmux-next/check-cef-helper-jit.sh"
CODESIGN_RETRY = ROOT / "scripts/codesign-retry.sh"

STUB = """#!/usr/bin/env bash
# Records each signing: the signed path and the entitlement keys it was given.
ents=""
for ((i = 1; i <= $#; i++)); do
  if [[ "${!i}" == --entitlements ]]; then j=$((i + 1)); ents="$(grep -o 'com\\.apple\\.[a-z.-]*' "${!j}" | sort | paste -sd, -)"; fi
done
printf '%s\\t%s\\n' "${@: -1}" "$ents" >> "$CODESIGN_LOG"
"""

HELPERS = ("cmux Helper", "cmux Helper (GPU)", "cmux Helper (Renderer)", "cmux Helper (Plugin)", "cmux Helper (Alerts)")
JIT = "com.apple.security.cs.allow-jit"
CDM = "com.apple.security.cs.allow-jit,com.apple.security.cs.disable-library-validation"


class NextPartsSigning(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = Path(tempfile.mkdtemp())
        self.addCleanup(subprocess.run, ["rm", "-rf", str(self.tmp)], check=False)
        stub = self.tmp / "codesign"
        stub.write_text(STUB)
        stub.chmod(stub.stat().st_mode | stat.S_IEXEC)
        self.log = self.tmp / "codesign.log"
        self.log.write_text("")
        self.env = {**os.environ, "CMUX_CODESIGN_TOOL": str(stub), "CODESIGN_LOG": str(self.log),
                    "CMUX_TIMESTAMP": "none"}

    def signed(self) -> dict[str, str]:
        out = {}
        for line in self.log.read_text().splitlines():
            path, _, ents = line.partition("\t")
            out[path] = ents
        return out

    def test_vendored_scripts_are_present_and_runnable(self) -> None:
        for script in (SIGN_CEF, JIT_CHECK, CODESIGN_RETRY):
            self.assertTrue(os.access(script, os.X_OK), f"{script} must be executable")
        self.assertTrue(RBH_LAYOUT.is_file())

    def test_sign_cef_gives_each_helper_its_entitlements(self) -> None:
        app = self.tmp / "cmux NEXT DEV.app"
        frameworks = app / "Contents/Frameworks"
        (frameworks / "Chromium Embedded Framework.framework/Versions/A/Libraries").mkdir(parents=True)
        (frameworks / "Chromium Embedded Framework.framework/Versions/A/Libraries/libEGL.dylib").write_text("x")
        (frameworks / "libcmux_cef_shim.dylib").write_text("x")
        for helper in HELPERS:
            (frameworks / f"{helper}.app/Contents/MacOS").mkdir(parents=True)
        subprocess.run(["bash", str(SIGN_CEF), str(app), "Developer ID Application: Test"],
                       env=self.env, check=True, capture_output=True, text=True)
        signed = self.signed()
        self.assertEqual(signed[str(frameworks / "cmux Helper.app")], CDM)
        self.assertEqual(signed[str(frameworks / "cmux Helper (GPU).app")], JIT)
        self.assertEqual(signed[str(frameworks / "cmux Helper (Renderer).app")], JIT)
        self.assertEqual(signed[str(frameworks / "cmux Helper (Plugin).app")], "")
        self.assertIn(str(frameworks / "Chromium Embedded Framework.framework"), signed)
        self.assertIn(str(frameworks / "libcmux_cef_shim.dylib"), signed)

    def test_rbh_sign_gives_the_remote_browser_host_helpers_their_entitlements(self) -> None:
        host = self.tmp / "app/Contents/Helpers/cmux-remote-browser-host.app"
        for suffix in ("", " (GPU)", " (Renderer)", " (Plugin)", " (Alerts)"):
            (host / f"Contents/Frameworks/cmux-remote-browser-host Helper{suffix}.app").mkdir(parents=True)
        subprocess.run(["bash", "-c", f'source "{RBH_LAYOUT}" && rbh_sign "$1" "Developer ID Application: Test"',
                        "rbh", str(host)], env=self.env, check=True, capture_output=True, text=True)
        signed = self.signed()
        fw = host / "Contents/Frameworks"
        self.assertEqual(signed[str(fw / "cmux-remote-browser-host Helper.app")], CDM)
        self.assertEqual(signed[str(fw / "cmux-remote-browser-host Helper (Renderer).app")], JIT)
        self.assertIn(str(host), signed)

    def test_signer_signs_the_engine_before_the_generic_framework_loop_and_skips_it_there(self) -> None:
        text = SIGNER.read_text(encoding="utf-8")
        engine = text.index('"$SCRIPT_DIR/cmux-next/sign-cef.sh" "$APP_PATH" "$IDENTITY"')
        rb_host = text.index('rbh_sign "$rb_host" "$IDENTITY"')
        loop = text.index('echo "==> signing framework $(basename "$framework")"')
        self.assertLess(engine, rb_host)
        self.assertLess(rb_host, loop)
        skip = '"$CEF_FRAMEWORK_NAME"|libcmux_cef_shim.dylib|*" Helper.app"|*" Helper ("*").app") continue ;;'
        self.assertIn(skip, text[rb_host:loop])
        self.assertIn('CEF_FRAMEWORK_NAME="Chromium Embedded Framework.framework"', text)

    def test_signer_signs_and_checks_the_screen_sharing_helper(self) -> None:
        text = SIGNER.read_text(encoding="utf-8")
        sign = text.index('echo "==> signing the Screen Sharing helper')
        main = text.index('--entitlements "$EFFECTIVE_APP_ENTITLEMENTS" "$APP_PATH"')
        self.assertLess(sign, main, "nested code is signed before the main bundle")
        verify = text.index('codesign --verify --deep --strict --verbose=2 "$APP_PATH"')
        self.assertIn('/usr/bin/codesign --verify --strict --verbose=2 "$screen_helper"', text[verify:])

    def test_signer_runs_the_jit_check_after_the_bundle_verify(self) -> None:
        text = SIGNER.read_text(encoding="utf-8")
        verify = text.index('codesign --verify --deep --strict --verbose=2 "$APP_PATH"')
        check = text.index('"$SCRIPT_DIR/cmux-next/check-cef-helper-jit.sh" "$APP_PATH"')
        self.assertLess(verify, check)


if __name__ == "__main__":
    unittest.main()
