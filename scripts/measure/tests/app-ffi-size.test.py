#!/usr/bin/env python3
"""The macOS size harness reads the release dylib and never relinks the archive."""

import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest


class AppFFISize(unittest.TestCase):
    def test_measures_release_output(self):
        measure = Path(__file__).resolve().parents[1] / "app-ffi-size.sh"
        with tempfile.TemporaryDirectory() as temp:
            repo = Path(temp)
            (repo / "scripts/measure").mkdir(parents=True)
            (repo / "scripts/lib").mkdir()
            (repo / "scripts/cmux-next").mkdir()
            (repo / "cmux-tui/crates/cmux-app-ffi").mkdir(parents=True)
            (repo / "bin").mkdir()
            shutil.copyfile(measure, repo / "scripts/measure" / measure.name)
            (repo / "scripts/lib/rust-targets.sh").write_text(
                "ensure_rust_targets() { test \"$1\" = aarch64-apple-darwin; }\n"
            )
            (repo / "scripts/cmux-next/build-app-ffi.sh").write_text(
                "set -eu\n"
                "test \"$CMUX_APP_FFI_ARCHS\" = arm64\n"
                "test \"$CMUX_APP_FFI_LTO:$CARGO_PROFILE_RELEASE_OPT_LEVEL\" = fat:z\n"
                "mkdir -p \"$CMUX_APP_FFI_OUT/macos\"\n"
                "printf 'archive' > \"$CMUX_APP_FFI_OUT/macos/libcmux_app_ffi.a\"\n"
                "printf 'release dylib' > \"$CMUX_APP_FFI_OUT/macos/libcmux_app_ffi.dylib\"\n"
            )
            tools = {
                "size": 'test "${2##*/}" = libcmux_app_ffi.dylib && echo "Section __text: 9"',
                "stat": 'wc -c < "$3"',
                "nm": 'test "${2##*/}" = libcmux_app_ffi.dylib && printf "_cmux_a\\n_acpmux_client_b\\n"',
                "clang": "exit 99",
                "strip": "exit 99",
            }
            for name, body in tools.items():
                tool = repo / "bin" / name
                tool.write_text(f"#!/bin/sh\n{body}\n")
                tool.chmod(0o755)
            env = dict(os.environ, PATH=f"{repo / 'bin'}:{os.environ['PATH']}")
            result = subprocess.run(
                ["bash", "scripts/measure/app-ffi-size.sh", "fat@z"],
                cwd=repo, env=env, text=True, capture_output=True,
            )
            self.assertEqual(result.returncode, 0, result.stderr)
            report = json.loads((repo / "artifacts/app-ffi-size.json").read_text())
            self.assertGreaterEqual(report["fat@z"].pop("build_seconds"), 0)
            self.assertEqual(report, {"fat@z": {"text": 9, "file": 13, "archive": 7, "exports": 2}})


if __name__ == "__main__":
    unittest.main()
