from pathlib import Path
import json
import os
import shutil
import subprocess
import tarfile
import tempfile
import unittest


SCRIPT = Path(__file__).resolve().parents[1] / "scripts/measure/ui-shell-edit-shoot.sh"
SOURCE = Path("Packages/macOS/CmuxNext/Sources/CmuxNextTabs/Playground/TabBarPlaygroundView.swift")
ORIGINAL = "    private var tabCount = 26\n"

CAPTURE_STUB = """#!/usr/bin/env python3
import os
import sys
from pathlib import Path

out = Path(sys.argv[2])
tab_count = Path(os.environ["BENCH_SOURCE"]).read_text().split("=")[1].strip()
mode = os.environ["BENCH_CAPTURE_MODE"]
if mode != "missing" or out.name == "before":
    (out / "tabs.png").write_bytes((tab_count if mode != "identical" else "26").encode())
"""


class UiShellEditShootTest(unittest.TestCase):
    def run_benchmark(self, mode, scene="tabs"):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            script = root / "scripts/measure/ui-shell-edit-shoot.sh"
            script.parent.mkdir(parents=True)
            shutil.copyfile(SCRIPT, script)
            source = root / SOURCE
            source.parent.mkdir(parents=True)
            source.write_text(ORIGINAL)
            package = root / "Prototypes/UiLayerHost"
            (package / ".build").mkdir(parents=True)

            bin_dir = root / "bin"
            bin_dir.mkdir()
            swift = bin_dir / "swift"
            swift.write_text('#!/bin/sh\ncase "$*" in *--show-bin-path*) dirname "$0";; esac\n')
            swift.chmod(0o755)
            capture = bin_dir / "cmux-ui-layer"
            capture.write_text(CAPTURE_STUB)
            capture.chmod(0o755)
            env = {
                **os.environ,
                "BENCH_SOURCE": str(source),
                "BENCH_CAPTURE_MODE": mode,
                "PATH": f"{bin_dir}{os.pathsep}{os.environ['PATH']}",
            }
            env.pop("CMUX_CI_STEP_KEY", None)
            out = package / ".build/ui-shell-edit"
            result = subprocess.run(
                ["bash", str(script), str(out), scene],
                env=env, text=True, capture_output=True, timeout=20,
            )
            self.assertEqual(source.read_text(), ORIGINAL)
            archive = package / ".build/ui-shell-edit.tar"
            if not archive.is_file():
                return result, None, {}
            with tarfile.open(archive) as artifacts:
                members = {
                    member.name.removeprefix("./"): artifacts.extractfile(member).read()
                    for member in artifacts.getmembers() if member.isfile()
                }
            return result, json.loads(members["timings.json"]), members

    def test_changed_capture_records_timing_and_both_shots(self):
        result, report, members = self.run_benchmark("changed", "tabs,settings")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIsNone(report["capture_error"])
        self.assertGreaterEqual(report["edit_to_png_s"], 0)
        self.assertEqual(members["before/tabs.png"], b"26")
        self.assertEqual(members["after/tabs.png"], b"10")

    def test_identical_capture_fails_and_keeps_evidence(self):
        result, report, members = self.run_benchmark("identical")
        self.assertEqual(result.returncode, 1)
        self.assertIn("are identical", report["capture_error"])
        self.assertEqual(members["before/tabs.png"], members["after/tabs.png"])

    def test_missing_capture_fails_and_keeps_evidence(self):
        result, report, members = self.run_benchmark("missing")
        self.assertEqual(result.returncode, 1)
        self.assertIn("missing or empty", report["capture_error"])
        self.assertIn("before/tabs.png", members)
        self.assertNotIn("after/tabs.png", members)

    def test_unrelated_scene_is_refused(self):
        result, report, _ = self.run_benchmark("changed", "settings")
        self.assertEqual(result.returncode, 1)
        self.assertIn("SCENE must include tabs", result.stderr)
        self.assertIsNone(report)


if __name__ == "__main__":
    unittest.main()
