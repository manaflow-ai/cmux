#!/usr/bin/env python3
"""The published cmux NEXT DEV app ships the parts NIGHTLY ships (scripts/cmux-next/dev-product-components.sh).

Leo, 2026-12-10: "speaking of dev builds and stuff, i want to make sure it's at near enough full parity with
the existing nightly/release candidate stuff and there's no odd funky bugs with it. generally that's the case."

The DEV daily was the app scheme's compile check, which embeds no Chromium engine and none of the helpers the
NIGHTLY builds beside its compile. These tests pin that both DEV compile paths (the workflow step and the
build-fleet step) ask for the product, that the plain compile check still skips the engine, and what the
product's verify accepts.
"""
from __future__ import annotations

import os
import re
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/cmux-next/dev-product-components.sh"
WORKFLOW = ROOT / ".github/workflows/cmux-next.yml"
FLEET_STEP = ROOT / "scripts/ci/cmux-next-steps/dev-release-fleet-step.sh"
SCHEME_COMPILE = ROOT / "scripts/cmux-next/check-cmux-scheme-compile.sh"
COMPILE_DEV_RELEASE = ROOT / "scripts/cmux-next/compile-dev-release.sh"


def run(*args: str) -> subprocess.CompletedProcess:
    return subprocess.run(["bash", str(SCRIPT), *args], capture_output=True, text=True, timeout=60)


def required_parts() -> list[str]:
    result = run("required-parts")
    if result.returncode != 0:
        raise AssertionError(result.stderr)
    return [line for line in result.stdout.splitlines() if line]


def make_app(root: Path, skip: tuple[str, ...] = ()) -> Path:
    app = root / "cmux NEXT DEV.app"
    for part in required_parts():
        if any(part.startswith(prefix) for prefix in skip):
            continue
        path = app / part.replace("*", "cmux DEV")
        path.parent.mkdir(parents=True, exist_ok=True)
        if path.suffix in (".app", ".framework") or path.name == "shell-integration":
            path.mkdir(parents=True, exist_ok=True)
        else:
            path.write_text("x")
    return app


class DevProductComponentsTest(unittest.TestCase):
    def test_workflow_dev_compile_step_asks_for_the_product(self):
        text = WORKFLOW.read_text()
        start = text.index("      - name: Compile the cmux NEXT DEV Release app")
        end = text.index("        run:", start)
        env = text[start:end]
        self.assertIn('CMUX_NEXT_DEV_PRODUCT: "1"', env)
        # The engine fetch has a source on a runner off the fleet's tailnet too.
        for name in ("CMUX_CEF_R2_ACCOUNT_ID", "CMUX_CEF_R2_ACCESS_KEY_ID", "CMUX_CEF_R2_SECRET_ACCESS_KEY"):
            self.assertIn(f"{name}: ${{{{ secrets.{name} }}}}", env)

    def test_every_dev_compile_path_builds_the_product(self):
        # compile-dev-release.sh builds the product unless told not to, so the build-fleet step (a CI copy
        # from cmux-infra) and the per-landing compile need no setting; none may opt out.
        self.assertIn('dev_product="${CMUX_NEXT_DEV_PRODUCT:-1}"', COMPILE_DEV_RELEASE.read_text())
        self.assertNotIn("CMUX_NEXT_DEV_PRODUCT=0", FLEET_STEP.read_text())
        self.assertNotRegex(WORKFLOW.read_text(), r'CMUX_NEXT_DEV_PRODUCT: "?0')

    def test_plain_compile_check_still_skips_the_engine(self):
        text = SCHEME_COMPILE.read_text()
        self.assertIn('CMUX_NEXT_SKIP_CEF="$skip_cef"', text)
        self.assertRegex(text, r'(?m)^skip_cef=1$')
        self.assertRegex(text, r'(?m)^\[\[ "\$\{CMUX_NEXT_DEV_PRODUCT:-0\}" == 1 \]\] && skip_cef=0$')

    def test_compile_dev_release_keeps_r2_keys_out_of_the_build(self):
        text = COMPILE_DEV_RELEASE.read_text()
        unset = text.index('unset "$name"')
        compile_at = text.index("check-cmux-scheme-compile.sh\" \"$derived_data\"")
        self.assertLess(unset, compile_at)
        self.assertIn("dev-product-components.sh\" bundle", text)
        self.assertIn("dev-product-components.sh\" verify", text)

    def test_only_engine_downloads_inherit_r2_keys(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            scripts = root / "scripts/cmux-next"
            scripts.mkdir(parents=True)
            (root / "ghostty-next/src/shell-integration").mkdir(parents=True)
            (root / "cmux-tui").mkdir()
            (root / "cmux-tui/rust-toolchain.toml").touch()
            (root / "scripts/lib").mkdir()
            # Stop before installing a toolchain. Check both the shell and a child.
            (root / "scripts/lib/rust-targets.sh").write_text(
                '[[ -z "${CMUX_CEF_R2_SECRET_ACCESS_KEY:-}" ]] || exit 42\n'
                'echo helpers >> steps\nexit 0\n'
            )
            cache = scripts / "cef-cache-root.sh"
            cache.write_text('#!/bin/bash\n[[ -z "$CMUX_CEF_R2_SECRET_ACCESS_KEY" ]] && echo cache >> steps\n')
            cache.chmod(0o755)
            for name in ("ensure-cef.sh", "ensure-remote-browser-host.sh"):
                stub = scripts / name
                stub.write_text('#!/bin/bash\n[[ "$CMUX_CEF_R2_SECRET_ACCESS_KEY" == dummy && -z "$GH_TOKEN" ]] '
                                '&& echo "${0##*/}" >> steps\n')
                stub.chmod(0o755)
            script = scripts / SCRIPT.name
            script.write_bytes(SCRIPT.read_bytes())
            env = dict(os.environ, CMUX_CEF_R2_SECRET_ACCESS_KEY="dummy", GH_TOKEN="dummy",
                       CMUX_DEV_PRODUCT_RETRY_UNIT="0")
            result = subprocess.run(["bash", str(script), "start", str(root / "state")],
                                    env=env, capture_output=True, text=True, timeout=10)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual((root / "steps").read_text().splitlines(),
                             ["cache", "ensure-cef.sh", "ensure-remote-browser-host.sh", "helpers"])

    def test_required_parts_name_what_nightly_ships(self):
        parts = required_parts()
        for part in ("Contents/Frameworks/Chromium Embedded Framework.framework",
                     "Contents/Helpers/cmux-remote-browser-host.app",
                     "Contents/Resources/bin/optchat-chief",
                     "Contents/Resources/bin/cmux-mobile-host",
                     "Contents/Resources/ghostty/shell-integration"):
            self.assertIn(part, parts)

    def test_verify_passes_a_complete_app(self):
        with tempfile.TemporaryDirectory() as tmp:
            app = make_app(Path(tmp))
            result = run("verify", str(app))
            self.assertEqual(result.returncode, 0, result.stderr)

    def test_verify_fails_without_the_engine(self):
        with tempfile.TemporaryDirectory() as tmp:
            app = make_app(Path(tmp), skip=("Contents/Frameworks/Chromium Embedded Framework.framework",))
            result = run("verify", str(app))
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("Chromium Embedded Framework.framework", result.stderr)

    def test_verify_requires_the_screen_sharing_binary_inside_the_helper(self):
        with tempfile.TemporaryDirectory() as tmp:
            app = make_app(Path(tmp))
            binary = app / "Contents/Library/cmux DEV Helper.app/Contents/MacOS/cmux-screen-sharing"
            binary.rename(app / "misplaced")
            state = Path(tmp) / "state"
            state.mkdir()
            result = run("verify", str(app), str(state))
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("cmux-screen-sharing", result.stderr)
            (state / "screen-sharing-helper.failed").touch()
            result = run("verify", str(app), str(state))
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertIn("decoupled", result.stderr)

    def test_a_failed_iphone_host_build_is_decoupled_only_when_recorded(self):
        with tempfile.TemporaryDirectory() as tmp:
            app = make_app(Path(tmp), skip=("Contents/Resources/bin/cmux-mobile-host",))
            state = Path(tmp) / "state"
            state.mkdir()
            self.assertNotEqual(run("verify", str(app), str(state)).returncode, 0)
            (state / "mobile-host.failed").write_text("")
            result = run("verify", str(app), str(state))
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertIn("decoupled", result.stderr)


if __name__ == "__main__":
    unittest.main()
