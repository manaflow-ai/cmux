"""Exercise the release build step with a stub compiler and isolated slot."""

import os
from pathlib import Path
import subprocess
import tempfile
import unittest

import yaml


WORKFLOW = Path(__file__).resolve().parents[1] / ".github/workflows/release.yml"


class ReleaseCacheRoute(unittest.TestCase):
    def test_build_reports_slot_and_plugin_independently(self):
        steps = yaml.safe_load(WORKFLOW.read_text())["jobs"]["build-sign-notarize"]["steps"]
        script = next(step["run"] for step in steps if step.get("name") == "Build app (Release)")
        cases = [
            ("unset", False),
            ("symlink", False),
            ("selected", False),
            ("unset", True),
            ("selected", True),
        ]
        for slot, plugin in cases:
            with self.subTest(slot=slot, plugin=plugin), tempfile.TemporaryDirectory() as tmp:
                root = Path(tmp)
                env = dict(PATH=os.defpath, RELEASE_VARIANT="arm64", NIGHTLY_COMPILE_ARCHS="arm64")
                if slot != "unset":
                    path = root / "private-slot"
                    if slot == "symlink":
                        path.symlink_to(root / "missing")
                    env["CMUX_DERIVED_DATA_SLOT"] = str(path)
                if plugin:
                    helper = root / "scripts/ci/fleet-compilation-cache.sh"
                    helper.parent.mkdir(parents=True)
                    helper.write_text("echo COMPILATION_CACHE_ENABLE_PLUGIN=YES\n")
                result = subprocess.run(
                    ["bash", "-c", 'xcodebuild() { echo "compiler $*"; }\n' + script],
                    cwd=root, env=env, capture_output=True, text=True, check=True,
                )
                route = f"Release compiler cache slot={slot} fleet_plugin={'yes' if plugin else 'no'}"
                self.assertIn(route, result.stdout.splitlines())
                dd = root / ("private-slot/release-arm64" if slot == "selected" else "build-universal")
                self.assertIn(f"-derivedDataPath {dd} ", result.stdout)
                self.assertEqual("COMPILATION_CACHE_ENABLE_PLUGIN=YES" in result.stdout, plugin)


if __name__ == "__main__":
    unittest.main()
