"""A diff the suite mapping cannot judge runs every unit suite; one it can judge stays narrow."""
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts/ci"))
import choose_ci_suite as choose  # noqa: E402


class SelectionFallbackTests(unittest.TestCase):
    def run_route(self, paths):
        with tempfile.TemporaryDirectory() as tmp:
            labels = Path(tmp, "labels")
            labels.write_text("")
            files = Path(tmp, "files")
            files.write_text("\n".join(paths) + "\n")
            out = Path(tmp, "out")
            result = subprocess.run(
                [sys.executable, str(ROOT / "scripts/ci/choose_ci_suite.py"), "--event-name", "pull_request",
                 "--pull-request-policy", choose.COMPILE_ONLY_POLICY, "--labels-file", str(labels),
                 "--files-from", str(files), "--github-output", str(out), "--root", str(ROOT)],
                capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stderr)
            return dict(line.split("=", 1) for line in out.read_text().splitlines()), result.stderr

    def test_project_file_runs_every_unit_suite_and_says_why(self):
        got, err = self.run_route(["cmux.xcodeproj/project.pbxproj"])
        self.assertEqual((got["unit_suite"], got["unit_selectors"]), ("true", ""))
        self.assertIn("cannot be mapped to suites", err)

    def test_shared_module_manifest_runs_every_unit_suite(self):
        got, _ = self.run_route(["Packages/Shared/CmuxAPIClient/Package.swift", "Sources/Foo.swift"])
        self.assertEqual((got["unit_suite"], got["unit_selectors"]), ("true", ""))

    def test_plain_source_edit_is_not_unsure(self):
        self.assertEqual(choose.unsure_paths(["Sources/Foo.swift", "Packages/Shared/CmuxAPIClient/Sources/A.swift"]), [])
        got, _ = self.run_route(["Sources/Foo.swift"])
        self.assertEqual(got["unit_suite"], "false")

    def test_unsure_matcher(self):
        for path in ("cmux.xcodeproj/project.pbxproj", "Packages/macOS/X/Package.swift", "Package.resolved",
                     "Config/Debug.xcconfig"):
            self.assertEqual(choose.unsure_paths([path]), [path], path)


if __name__ == "__main__":
    unittest.main()
