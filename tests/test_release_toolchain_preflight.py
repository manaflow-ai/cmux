#!/usr/bin/env python3
"""Offline deterministic tests for scripts/release_toolchain_preflight.py and release.yml pre-compile wiring."""
from __future__ import annotations

from pathlib import Path
import sys
import tempfile
import unittest

import yaml

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts"))

import release_toolchain_preflight as preflight


class FakeClock:
    def __init__(self, ticks: list[float]) -> None:
        self._ticks = list(ticks)
        self._last = ticks[-1] if ticks else 0.0

    def __call__(self) -> float:
        if self._ticks:
            self._last = self._ticks.pop(0)
        return self._last


def _write_fake_repo(tmp: Path, *, alias_mode: bool = False) -> Path:
    (tmp / ".github/workflows").mkdir(parents=True, exist_ok=True)
    (tmp / ".github/workflows/release.yml").write_text("env:\n  CREATE_DMG_VERSION: 8.0.0\n", encoding="utf-8")
    (tmp / "cmux-tui").mkdir(parents=True, exist_ok=True)
    (tmp / "cmux-tui/rust-toolchain.toml").write_text('[toolchain]\nchannel = "1.95.0"\n', encoding="utf-8")
    (tmp / "daemon/remote").mkdir(parents=True, exist_ok=True)
    (tmp / "daemon/remote/go.mod").write_text("module example/remote\n\ngo 1.25.0\n", encoding="utf-8")
    (tmp / ".node-version-22").write_text("22.23.4\n", encoding="utf-8")
    (tmp / "ghostty").mkdir(parents=True, exist_ok=True)
    (tmp / "ghostty/build.zig.zon").write_text('.{ .minimum_zig_version = "0.16.0" }\n', encoding="utf-8")
    (tmp / "scripts/cmux-next").mkdir(parents=True, exist_ok=True)
    (tmp / "scripts/cmux-next/bundle-acpmux.sh").write_text(
        "mode=alias-to-cmux\n" if alias_mode else "mode=build\n",
        encoding="utf-8",
    )
    return tmp


def _fake_which_all(overrides: dict[str, str | None] | None = None):
    defaults = {
        "create-dmg": "/usr/local/bin/create-dmg",
        "rustc": "/Users/runner/.cargo/bin/rustc",
        "cargo": "/Users/runner/.cargo/bin/cargo",
        "rustup": "/Users/runner/.cargo/bin/rustup",
        "go": "/usr/local/go/bin/go",
        "node": "/usr/local/bin/node",
        "zig": "/usr/local/bin/zig",
        "xcode-select": "/usr/bin/xcode-select",
        "xcrun": "/usr/bin/xcrun",
        "hdiutil": "/usr/bin/hdiutil",
        "spctl": "/usr/sbin/spctl",
        "codesign": "/usr/bin/codesign",
    }
    if overrides:
        defaults.update(overrides)
    return lambda name: defaults.get(name)


def _fake_runner(overrides: dict[tuple[str, ...], preflight.CmdOutput] | None = None):
    responses: dict[tuple[str, ...], preflight.CmdOutput] = {
        ("create-dmg", "--version"): preflight.CmdOutput(0, "8.0.0\n"),
        ("rustc", "+1.95.0", "--version"): preflight.CmdOutput(0, "rustc 1.95.0 (deadbeef 2026-04-01)\n"),
        ("rustup", "target", "list", "--installed", "--toolchain", "1.95.0"): preflight.CmdOutput(
            0, "aarch64-apple-darwin\nx86_64-apple-darwin\n"
        ),
        ("go", "version"): preflight.CmdOutput(0, "go version go1.25.0 darwin/arm64\n"),
        ("node", "--version"): preflight.CmdOutput(0, "v22.23.4\n"),
        ("zig", "version"): preflight.CmdOutput(0, "0.16.0\n"),
        ("xcode-select", "-p"): preflight.CmdOutput(0, "/Applications/Xcode_27.2.app/Contents/Developer\n"),
        ("xcrun", "--find", "notarytool"): preflight.CmdOutput(
            0, "/Applications/Xcode_27.2.app/Contents/Developer/usr/bin/notarytool\n"
        ),
        ("xcrun", "notarytool", "--version"): preflight.CmdOutput(0, "notarytool 1.0.0\n"),
        ("xcrun", "--find", "stapler"): preflight.CmdOutput(
            0, "/Applications/Xcode_27.2.app/Contents/Developer/usr/bin/stapler\n"
        ),
        ("xcrun", "stapler"): preflight.CmdOutput(
            64,
            stderr="Usage: stapler staple [-q] [-v] path\n        Retrieves a ticket and attaches it.\n",
        ),
    }
    if overrides:
        responses.update(overrides)

    def _run(argv, _timeout):
        key = (Path(argv[0]).name, *argv[1:])
        return responses.get(key, preflight.CmdOutput(1, stderr=f"unexpected cmd {key}"))

    return _run


class ReleaseToolchainPreflightTests(unittest.TestCase):
    def test_all_pinned_toolchains_and_xcode_notary_tools_pass(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            repo = _write_fake_repo(Path(tmp), alias_mode=False)
            report = preflight.run_preflight(
                repo_root=repo,
                env={},
                zig_policy="require",
                run_cmd=_fake_runner(),
                which=_fake_which_all(),
                clock=FakeClock([0.0, 0.1, 0.2, 0.3, 0.4, 0.5, 0.6, 0.7]),
            )
            self.assertEqual(report.status, "PASS")
            self.assertEqual(report.exit_code, 0)
            self.assertTrue(report.within_budget)
            self.assertEqual([c.status for c in report.checks], ["PASS"] * 6)
            rendered = preflight.format_report(report)
            self.assertIn("TOOLCHAIN PREFLIGHT [PASS]", rendered)

    def test_fails_loud_on_version_mismatches_and_missing_rust_target(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            repo = _write_fake_repo(Path(tmp), alias_mode=False)
            runner = _fake_runner(
                {
                    ("create-dmg", "--version"): preflight.CmdOutput(0, "7.2.0\n"),
                    ("rustup", "target", "list", "--installed", "--toolchain", "1.95.0"): preflight.CmdOutput(
                        0, "aarch64-apple-darwin\n"
                    ),
                    ("go", "version"): preflight.CmdOutput(0, "go version go1.24.3 darwin/arm64\n"),
                    ("node", "--version"): preflight.CmdOutput(0, "v20.11.0\n"),
                    ("zig", "version"): preflight.CmdOutput(0, "0.17.0\n"),
                }
            )
            report = preflight.run_preflight(
                repo_root=repo,
                env={},
                zig_policy="require",
                run_cmd=runner,
                which=_fake_which_all(),
                clock=FakeClock([0.0, 0.1, 0.2, 0.3, 0.4, 0.5, 0.6, 0.7]),
            )
            self.assertEqual(report.status, "FAIL")
            self.assertEqual(report.exit_code, 2)
            by_name = {c.name: c for c in report.checks}
            self.assertEqual(by_name["create-dmg"].status, "FAIL")
            self.assertIn("pinned 8.0.0", by_name["create-dmg"].summary)
            self.assertEqual(by_name["rust"].status, "FAIL")
            self.assertIn("x86_64-apple-darwin", by_name["rust"].summary)
            self.assertEqual(by_name["go"].status, "FAIL")
            self.assertIn("go1.25.0", by_name["go"].summary)
            self.assertEqual(by_name["node"].status, "FAIL")
            self.assertIn("v22.23.4", by_name["node"].summary)
            self.assertEqual(by_name["zig"].status, "FAIL")
            self.assertIn("0.16.0", by_name["zig"].summary)

    def test_fails_when_selected_xcode_lacks_notarytool_or_stapler(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            repo = _write_fake_repo(Path(tmp), alias_mode=True)
            runner = _fake_runner(
                {
                    ("xcrun", "--find", "stapler"): preflight.CmdOutput(1, stderr="xcrun: error: unable to find utility stapler"),
                }
            )
            report = preflight.run_preflight(
                repo_root=repo,
                env={},
                zig_policy="auto",
                run_cmd=runner,
                which=_fake_which_all({"zig": None}),
                clock=FakeClock([0.0, 0.1, 0.2, 0.3, 0.4, 0.5, 0.6, 0.7]),
            )
            by_name = {c.name: c for c in report.checks}
            # In acpmux alias mode with auto policy, absent zig is explicitly allowed.
            self.assertEqual(by_name["zig"].status, "PASS")
            self.assertEqual(by_name["xcode_notary_stapler"].status, "FAIL")
            self.assertIn("stapler", by_name["xcode_notary_stapler"].summary)

    def test_enforces_budget_with_injected_fake_clock(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            repo = _write_fake_repo(Path(tmp), alias_mode=False)
            # Virtual clock jumps past 4.5s after the first check.
            report = preflight.run_preflight(
                repo_root=repo,
                env={},
                zig_policy="require",
                budget_seconds=4.5,
                run_cmd=_fake_runner(),
                which=_fake_which_all(),
                clock=FakeClock([10.0, 10.2, 15.0, 15.1, 15.2, 15.3, 15.4, 15.5, 15.6]),
            )
            self.assertFalse(report.within_budget)
            self.assertEqual(report.status, "FAIL")
            self.assertEqual(report.exit_code, 2)
            self.assertTrue(any("budget" in c.summary for c in report.checks))

    def test_fails_when_stapler_binary_is_unrunnable_despite_xcrun_find(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            repo = _write_fake_repo(Path(tmp), alias_mode=True)
            runner = _fake_runner(
                {
                    ("xcrun", "stapler"): preflight.CmdOutput(1, stderr="dyld: Library not loaded"),
                }
            )
            report = preflight.run_preflight(
                repo_root=repo,
                env={},
                zig_policy="auto",
                run_cmd=runner,
                which=_fake_which_all({"zig": None}),
                clock=FakeClock([0.0, 0.1, 0.2, 0.3, 0.4, 0.5, 0.6, 0.7]),
            )
            by_name = {c.name: c for c in report.checks}
            self.assertEqual(by_name["xcode_notary_stapler"].status, "FAIL")
            self.assertIn("stapler (unrunnable", by_name["xcode_notary_stapler"].summary)

    def test_release_workflow_runs_toolchain_preflight_before_compile_and_notary(self) -> None:
        doc = yaml.safe_load((ROOT / ".github/workflows/release.yml").read_text(encoding="utf-8"))
        steps = doc["jobs"]["build-sign-notarize"]["steps"]
        names = [s.get("name", "") for s in steps]
        preflight_idx = next(
            i for i, s in enumerate(steps) if "scripts/release_toolchain_preflight.py" in str(s.get("run", ""))
        )
        acpmux_idx = names.index("Build in-tree acpmux for the app bundle")
        notices_idx = names.index("Start generating third-party notices (this commit's cmux-tui)")
        notary_idx = names.index("Notarize app")
        self.assertLess(preflight_idx, acpmux_idx)
        self.assertLess(preflight_idx, notices_idx)
        self.assertLess(preflight_idx, notary_idx)

    def test_parallel_real_subprocess_preflight_preserves_check_order(self) -> None:
        import os
        from unittest import mock

        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            repo = _write_fake_repo(base / "repo", alias_mode=False)
            shims = base / "shims"
            shims.mkdir()
            scripts = {
                "create-dmg": 'echo "8.0.0"',
                "rustc": 'echo "rustc 1.95.0 (deadbeef 2026-04-01)"',
                "cargo": 'echo "cargo 1.95.0"',
                "rustup": 'printf "aarch64-apple-darwin\\nx86_64-apple-darwin\\n"',
                "go": 'echo "go version go1.25.0 darwin/arm64"',
                "node": 'echo "v22.23.4"',
                "zig": 'echo "0.16.0"',
                "xcode-select": 'echo "/Applications/Xcode.app/Contents/Developer"',
                "xcrun": (
                    'if [ "$1" = "--find" ]; then echo "/Applications/Xcode.app/Contents/Developer/usr/bin/$2"; exit 0; fi\n'
                    'if [ "$1" = "notarytool" ]; then echo "notarytool 1.0.0"; exit 0; fi\n'
                    'if [ "$1" = "stapler" ]; then echo "Usage: stapler staple path" >&2; exit 64; fi\n'
                    'exit 1'
                ),
                "hdiutil": "exit 0",
                "spctl": "exit 0",
                "codesign": "exit 0",
            }
            for name, body in scripts.items():
                p = shims / name
                p.write_text(f"#!/bin/sh\n{body}\n", encoding="utf-8")
                p.chmod(0o755)

            env_path = f"{shims}:/usr/bin:/bin"
            with mock.patch.dict(os.environ, {"PATH": env_path}):
                report = preflight.run_preflight(repo_root=repo, env={"PATH": env_path}, zig_policy="require")
            self.assertEqual(report.status, "PASS", preflight.format_report(report))
            self.assertEqual(report.exit_code, 0)
            self.assertEqual(
                [c.name for c in report.checks],
                ["create-dmg", "rust", "go", "node", "zig", "xcode_notary_stapler"],
            )
            self.assertEqual([c.status for c in report.checks], ["PASS"] * 6)


if __name__ == "__main__":
    unittest.main()
