#!/usr/bin/env python3
"""Exercise the shared root Release command with a recording producer, no Xcode."""
from __future__ import annotations

import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
RECIPE = ROOT / "scripts/ci/lib/root-release-recipe.sh"


class RootReleaseRecipeTests(unittest.TestCase):
    def run_recipe(self, values: list[str], *, status: int = 0) -> tuple[subprocess.CompletedProcess[str], dict]:
        with tempfile.TemporaryDirectory() as scratch:
            work = Path(scratch)
            producer = work / "xcodebuild"
            producer.write_text(
                "#!/usr/bin/env python3\nimport json, os, sys\n"
                "with open(os.environ['CAPTURE'], 'w') as f:\n"
                " json.dump({'argv': sys.argv[1:], 'tui': os.getenv('CMUX_NEXT_TUI_MODE'), "
                "'zig': os.getenv('CMUX_SKIP_ZIG_BUILD')}, f)\n"
                "sys.exit(int(os.environ['PRODUCER_STATUS']))\n"
            )
            producer.chmod(0o755)
            capture = work / "capture.json"
            env = dict(os.environ, PATH=str(work) + os.pathsep + os.environ["PATH"],
                       CAPTURE=str(capture), PRODUCER_STATUS=str(status))
            result = subprocess.run(
                ["bash", "-c", 'source "$1"; shift; cmux_root_release_recipe "$@" || exit $?; "${CMUX_ROOT_RELEASE_COMMAND[@]}"',
                 "recipe-test", str(RECIPE), *values], env=env, text=True, capture_output=True
            )
            return result, json.loads(capture.read_text()) if capture.exists() else {}

    def inputs(self) -> list[str]:
        return ["derived data", "arm64 x86_64", "NO", ".spm-cache", "/root with spaces/.spm-cache/.package-cache",
                "YES", "10737418240", "AppIconNightly", "--", "COMPILATION_CACHE_CAS_PATH=/cache with spaces", "--",
                "OTHER_SWIFT_FLAGS=$(inherited) -DCMUX_BLOCKING_CHECKS", "build"]

    def test_exec_preserves_paths_flags_and_environment(self) -> None:
        result, captured = self.run_recipe(self.inputs())
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(captured["tui"], "deferred")
        self.assertEqual(captured["zig"], "1")
        argv = captured["argv"]
        self.assertEqual(argv[argv.index("-scheme") + 1], "cmux")
        self.assertEqual(argv[argv.index("-derivedDataPath") + 1], "derived data")
        self.assertEqual(argv[argv.index("-packageCachePath") + 1], "/root with spaces/.spm-cache/.package-cache")
        self.assertIn("ARCHS=arm64 x86_64", argv)
        self.assertIn("OTHER_SWIFT_FLAGS=$(inherited) -DCMUX_BLOCKING_CHECKS", argv)
        self.assertIn("COMPILATION_CACHE_CAS_PATH=/cache with spaces", argv)
        self.assertEqual(argv[-1], "build")

    def test_producer_status_is_preserved(self) -> None:
        result, _ = self.run_recipe(self.inputs(), status=65)
        self.assertEqual(result.returncode, 65)

    def test_retry_configuration_remains_in_actual_command(self) -> None:
        normal = self.inputs()
        retry = list(normal)
        retry[5] = "NO"
        _, first = self.run_recipe(normal)
        _, second = self.run_recipe(retry)
        self.assertIn("COMPILATION_CACHE_ENABLE_CACHING=YES", first["argv"])
        self.assertIn("COMPILATION_CACHE_ENABLE_CACHING=NO", second["argv"])
        self.assertNotEqual(first["argv"], second["argv"])

    def test_invalid_input_does_not_start_producer(self) -> None:
        for index, value in [(2, "maybe"), (5, "maybe"), (6, "not-bytes"), (8, "missing-separator")]:
            with self.subTest(index=index):
                values = self.inputs()
                values[index] = value
                result, captured = self.run_recipe(values)
                self.assertEqual(result.returncode, 2)
                self.assertEqual(captured, {})


if __name__ == "__main__":
    unittest.main()
