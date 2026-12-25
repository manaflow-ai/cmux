#!/usr/bin/env python3
"""Structural guard: bundled SwiftPM helpers must strip host toolchain LC_RPATHs, and
Release .app builds must run scripts/verify-bundle-load-commands.sh before archiving.

Closes the PR-gate gap behind #87227 (cmux-remote-layer-sample bundled with a host
MetalToolchain LC_RPATH, breaking Nightly signing for 12.6 h because neither PR builds nor
a static script guard checked bundled Mach-O load commands).
"""
from __future__ import annotations

import os
import re
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
COMPILE_DEV_RELEASE = ROOT / "scripts/cmux-next/compile-dev-release.sh"
SCHEME_COMPILE = ROOT / "scripts/cmux-next/check-cmux-scheme-compile.sh"
VERIFY_LOAD_COMMANDS = ROOT / "scripts/verify-bundle-load-commands.sh"
STRIP_RPATHS = ROOT / "scripts/cmux-next/strip-toolchain-rpaths.sh"

SWIFT_BUILD_RE = re.compile(r"\bswift\s+build\b")
APP_BUNDLE_MARKERS = (
    ".app/Contents",
    "WRAPPER_NAME",
    "CONTENTS_FOLDER_PATH",
    "UNLOCALIZED_RESOURCES_FOLDER_PATH",
    "EXECUTABLES_FOLDER_PATH",
    "TARGET_BUILD_DIR",
    "BUILT_PRODUCTS_DIR",
)
STRIP_MARKERS = (
    "strip-toolchain-rpaths.sh",
    "strip_rpaths_tool",
    "CMUX_STRIP_TOOLCHAIN_RPATHS_TOOL",
    "-delete_rpath",
)
CODESIGN_CMD_RE = re.compile(r"(?:^|[;&|\s])(?:\"\$\{?codesign_bin\}?\"|\$\{?codesign_bin\}?|/usr/bin/codesign|codesign)\s")

# Explicitly allowlisted dev-only / non-shipped scripts (must stay minimal and justified).
DEV_ONLY_ALLOWLIST: dict[str, str] = {}

# Transitional tracking for in-flight PR #87617. Once #87617 lands on feat-cmux-next,
# bundle-remote-layer-sample.sh satisfies the strip-before-codesign check directly.
IN_FLIGHT_STRIP_FIX: dict[str, str] = {
    "scripts/cmux-next/bundle-remote-layer-sample.sh": "Fixed in #87617; remove entry once #87617 merges",
}


def _non_comment_lines(text: str) -> list[tuple[int, str]]:
    out: list[tuple[int, str]] = []
    for idx, line in enumerate(text.splitlines(), 1):
        stripped = line.strip()
        if not stripped or stripped.startswith("#"):
            continue
        out.append((idx, line))
    return out


def analyze_bundle_script(rel_path: str, text: str) -> list[str]:
    """Return violations for a scripts/cmux-next/(bundle|build)-*.sh script."""
    lines = _non_comment_lines(text)
    code = "\n".join(line for _, line in lines)
    if not SWIFT_BUILD_RE.search(code):
        return []
    if not any(marker in code for marker in APP_BUNDLE_MARKERS):
        return []
    if rel_path in DEV_ONLY_ALLOWLIST:
        return []

    strip_lines = [idx for idx, line in lines if any(m in line for m in STRIP_MARKERS)]
    # Exclude pure variable assignments when checking execution order vs codesign.
    strip_exec_lines = [
        idx
        for idx, line in lines
        if any(m in line for m in STRIP_MARKERS) and not re.match(r"^\s*[A-Za-z_][A-Za-z0-9_]*=", line)
    ]
    codesign_exec_lines = [
        idx
        for idx, line in lines
        if CODESIGN_CMD_RE.search(line) and not re.match(r"^\s*[A-Za-z_][A-Za-z0-9_]*=", line)
    ]

    if not strip_lines:
        if rel_path in IN_FLIGHT_STRIP_FIX:
            return []
        return [
            f"{rel_path}: invokes `swift build` and copies into a macOS .app bundle without stripping "
            "host toolchain LC_RPATHs (invoke scripts/cmux-next/strip-toolchain-rpaths.sh or "
            "install_name_tool -delete_rpath before codesign)"
        ]

    if strip_exec_lines and codesign_exec_lines and min(strip_exec_lines) > min(codesign_exec_lines):
        return [
            f"{rel_path}: strips toolchain LC_RPATHs (line {min(strip_exec_lines)}) AFTER "
            f"codesign (line {min(codesign_exec_lines)}); strip must happen before codesign so "
            "the signature stays valid"
        ]
    return []


class BundledHelperRpathGuardTests(unittest.TestCase):
    def test_all_swiftpm_app_bundle_scripts_strip_toolchain_rpaths_before_codesign(self) -> None:
        self.assertTrue(STRIP_RPATHS.is_file(), f"missing {STRIP_RPATHS}")
        violations: list[str] = []
        checked = 0
        for pattern in ("scripts/cmux-next/bundle-*.sh", "scripts/cmux-next/build-*.sh"):
            for path in sorted(ROOT.glob(pattern)):
                rel = path.relative_to(ROOT).as_posix()
                checked += 1
                violations.extend(analyze_bundle_script(rel, path.read_text(encoding="utf-8", errors="replace")))
        self.assertGreater(checked, 0)
        self.assertEqual(violations, [], "\n".join(violations))

    def test_analyzer_catches_missing_strip_and_post_codesign_strip(self) -> None:
        good = """#!/usr/bin/env bash
app="${TARGET_BUILD_DIR}/${WRAPPER_NAME}"
xcrun swift build -c release --product demo
cp "$built" "$app/Contents/MacOS/demo"
"$SCRIPT_DIR/strip-toolchain-rpaths.sh" "$app/Contents/MacOS/demo"
"$codesign_bin" --force --sign - "$app/Contents/MacOS/demo"
"""
        self.assertEqual(analyze_bundle_script("scripts/cmux-next/bundle-demo.sh", good), [])

        missing = """#!/usr/bin/env bash
app="${TARGET_BUILD_DIR}/${WRAPPER_NAME}"
xcrun swift build -c release --product demo
cp "$built" "$app/Contents/MacOS/demo"
"$codesign_bin" --force --sign - "$app/Contents/MacOS/demo"
"""
        errs = analyze_bundle_script("scripts/cmux-next/bundle-demo.sh", missing)
        self.assertEqual(len(errs), 1)
        self.assertIn("strip-toolchain-rpaths.sh", errs[0])

        wrong_order = """#!/usr/bin/env bash
app="${TARGET_BUILD_DIR}/${WRAPPER_NAME}"
xcrun swift build -c release --product demo
cp "$built" "$app/Contents/MacOS/demo"
codesign --force --sign - "$app/Contents/MacOS/demo"
"$SCRIPT_DIR/strip-toolchain-rpaths.sh" "$app/Contents/MacOS/demo"
"""
        order_errs = analyze_bundle_script("scripts/cmux-next/bundle-demo.sh", wrong_order)
        self.assertEqual(len(order_errs), 1)
        self.assertIn("AFTER codesign", order_errs[0])

        non_app = """#!/usr/bin/env bash
swift build -c release --product linux-cli
cp .build/release/linux-cli /tmp/linux-cli
"""
        self.assertEqual(analyze_bundle_script("scripts/cmux-next/build-linux-cli.sh", non_app), [])

    def test_compile_dev_release_runs_verify_bundle_load_commands_before_archive(self) -> None:
        self.assertTrue(VERIFY_LOAD_COMMANDS.is_file(), f"missing {VERIFY_LOAD_COMMANDS}")
        text = COMPILE_DEV_RELEASE.read_text(encoding="utf-8")
        verify_pos = text.index('"$build_root/scripts/verify-bundle-load-commands.sh" "$app"')
        ditto_pos = text.index('ditto -c -k --keepParent "$app" "$archive"')
        bundle_pos = text.index('"$here/dev-product-components.sh" bundle "$product_state" "$app"')
        self.assertGreater(verify_pos, bundle_pos, "load-command check must run after bundling dev product helpers")
        self.assertLess(verify_pos, ditto_pos, "load-command check must run before ditto archives the .app")

    def test_debug_scheme_compile_is_not_gated_by_verify_bundle_load_commands(self) -> None:
        text = SCHEME_COMPILE.read_text(encoding="utf-8")
        self.assertNotIn("verify-bundle-load-commands.sh", text)

    def test_compile_dev_release_aborts_before_archive_when_load_command_check_fails(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            ws = root / "ws"
            bin_dir = root / "bin"
            bin_dir.mkdir()
            (ws / "scripts/cmux-next").mkdir(parents=True)

            shutil.copy2(COMPILE_DEV_RELEASE, ws / "scripts/cmux-next/compile-dev-release.sh")
            shutil.copy2(
                ROOT / "scripts/cmux-next/release-derived-data-path.sh",
                ws / "scripts/cmux-next/release-derived-data-path.sh",
            )
            stub_compile = ws / "scripts/cmux-next/check-cmux-scheme-compile.sh"
            stub_compile.write_text(
                '#!/usr/bin/env bash\nset -euo pipefail\nmkdir -p "$1/Build/Products/Release/cmux NEXT DEV.app/Contents/MacOS"\n',
                encoding="utf-8",
            )
            stub_compile.chmod(0o755)
            stub_pers = ws / "scripts/cmux-next/check-app-personalities.sh"
            stub_pers.write_text("#!/usr/bin/env bash\nexit 0\n", encoding="utf-8")
            stub_pers.chmod(0o755)
            stub_verify = ws / "scripts/verify-bundle-load-commands.sh"
            stub_verify.write_text(
                '#!/usr/bin/env bash\necho "error: simulated bad MetalToolchain LC_RPATH in $1" >&2\nexit 1\n',
                encoding="utf-8",
            )
            stub_verify.chmod(0o755)
            for name, body in (
                ("xcodebuild", '#!/usr/bin/env bash\necho "Xcode 26.6"\necho "Build version 17F1"\n'),
                ("xcrun", '#!/usr/bin/env bash\necho 26A1\n'),
                ("ditto", '#!/usr/bin/env bash\ntouch "${@: -1}"\n'),
            ):
                p = bin_dir / name
                p.write_text(body, encoding="utf-8")
                p.chmod(0o755)

            archive = root / "out.zip"
            env = {
                "PATH": f"{bin_dir}:/usr/bin:/bin",
                "HOME": str(root / "home"),
                "RUNNER_TEMP": str(root / "tmp"),
                "CMUX_NEXT_DEV_PRODUCT": "0",
                "CMUX_NEXT_VERIFY_LOAD_COMMANDS": "1",
                "CMUX_NEXT_COMPILATION_CACHE": "0",
            }
            (root / "home").mkdir()
            (root / "tmp").mkdir()
            proc = subprocess.run(
                ["bash", str(ws / "scripts/cmux-next/compile-dev-release.sh"), str(archive)],
                cwd=ws,
                env=env,
                capture_output=True,
                text=True,
                timeout=30,
            )
            self.assertNotEqual(proc.returncode, 0)
            self.assertIn("simulated bad MetalToolchain LC_RPATH", proc.stderr)
            self.assertFalse(archive.exists(), "archive should not be created when load-command verification fails")


if __name__ == "__main__":
    unittest.main()
