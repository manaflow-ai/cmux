#!/usr/bin/env python3
"""The golden compile's SwiftPM seed names the tree it was copied into, not the tree it was filed from.

Run 49080853809 (2026-12-13, golden Release compile of c2a89e7e): a workflow_dispatch from another
branch (run 49046389173) resolved its packages into its own RUNNER_TEMP/golden-source-packages and filed that tree as
the host's seed; the toolchain store promoted it, and the next production compile copied it into
derived-data/SourcePackages. SwiftPM's workspace-state.json still named every binary artifact under the deleted
_temp tree, so xcodebuild stopped on "There is no XCFramework found at '.../_temp/golden-source-packages/artifacts/
sparkle/Sparkle/Sparkle.xcframework'" for every binary target.
"""
from __future__ import annotations

import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
HELPER = ROOT / "scripts/ci/swiftpm_seed_rebase.py"
GOLDEN = ROOT / "scripts/ci/nightly-golden-compile.sh"
OLD = "/Users/runner/work/_temp/golden-source-packages"


def state(prefix: str) -> dict:
    return {
        "object": {
            "artifacts": [
                {
                    "kind": {"xcframework": {}},
                    "packageRef": {"identity": "sparkle", "kind": "remoteSourceControl", "location": "https://github.com/sparkle-project/Sparkle", "name": "Sparkle"},
                    "path": f"{prefix}/artifacts/sparkle/Sparkle/Sparkle.xcframework",
                    "source": {"remote": {"checksum": "abc", "url": "https://example.invalid/Sparkle.zip"}},
                    "targetName": "Sparkle",
                },
                {
                    "kind": {"xcframework": {}},
                    "packageRef": {"identity": "sentry-cocoa", "kind": "remoteSourceControl", "location": "https://github.com/getsentry/sentry-cocoa", "name": "Sentry"},
                    "path": f"{prefix}/artifacts/sentry-cocoa/Sentry-Dynamic/Sentry-Dynamic.xcframework",
                    "source": {"remote": {"checksum": "def", "url": "https://example.invalid/Sentry.zip"}},
                    "targetName": "Sentry-Dynamic",
                },
            ],
            "dependencies": [
                {
                    "basedOn": None,
                    "packageRef": {"identity": "sparkle", "kind": "remoteSourceControl", "location": "https://github.com/sparkle-project/Sparkle", "name": "Sparkle"},
                    "state": {"checkoutState": {"revision": "r", "version": "2.10.0"}, "name": "sourceControlCheckout"},
                    "subpath": "Sparkle",
                },
                {
                    "basedOn": None,
                    "packageRef": {"identity": "cmuxvnc", "kind": "fileSystem", "location": "/somewhere/Packages/Shared/CmuxVNC", "name": "CmuxVNC"},
                    "state": {"name": "fileSystem", "path": "/somewhere/Packages/Shared/CmuxVNC"},
                    "subpath": "CmuxVNC",
                },
            ],
        },
        "version": 7,
    }


class SeedRebaseTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory(prefix="golden-seed-")
        self.addCleanup(tmp.cleanup)
        self.packages = Path(tmp.name) / "derived-data" / "SourcePackages"
        for sub in ("sparkle/Sparkle/Sparkle.xcframework", "sentry-cocoa/Sentry-Dynamic/Sentry-Dynamic.xcframework"):
            (self.packages / "artifacts" / sub).mkdir(parents=True)

    def write(self, data: dict) -> Path:
        path = self.packages / "workspace-state.json"
        path.write_text(json.dumps(data, indent=2))
        return path

    def run_helper(self) -> subprocess.CompletedProcess:
        return subprocess.run([sys.executable, "-I", str(HELPER), str(self.packages)], capture_output=True, text=True, check=False)

    def test_a_seed_filed_from_another_tree_names_this_tree(self):
        path = self.write(state(OLD))
        res = self.run_helper()
        self.assertEqual(res.returncode, 0, res.stderr)
        after = json.loads(path.read_text())
        paths = [a["path"] for a in after["object"]["artifacts"]]
        self.assertEqual(paths, [
            f"{self.packages}/artifacts/sparkle/Sparkle/Sparkle.xcframework",
            f"{self.packages}/artifacts/sentry-cocoa/Sentry-Dynamic/Sentry-Dynamic.xcframework",
        ])
        # Only the seed's own tree moves: a local package's path is not the seed's to rewrite.
        self.assertEqual(after["object"]["dependencies"][1]["state"]["path"], "/somewhere/Packages/Shared/CmuxVNC")
        self.assertEqual(after["version"], 7)
        self.assertIn(OLD, res.stdout)

    def test_a_seed_filed_from_this_tree_is_left_as_it_is(self):
        path = self.write(state(str(self.packages)))
        before = path.read_bytes()
        res = self.run_helper()
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertEqual(path.read_bytes(), before)

    def test_an_artifact_the_copied_tree_lacks_refuses_the_seed(self):
        data = state(OLD)
        data["object"]["artifacts"][0]["path"] = f"{OLD}/artifacts/webrtc/WebRTC/WebRTC.xcframework"
        self.write(data)
        res = self.run_helper()
        self.assertEqual(res.returncode, 3, res.stdout + res.stderr)
        self.assertIn("WebRTC.xcframework", res.stdout + res.stderr)

    def test_no_state_file_is_nothing_to_rebase(self):
        res = self.run_helper()
        self.assertEqual(res.returncode, 0, res.stderr)


class GoldenCompileWiringTests(unittest.TestCase):
    def test_the_golden_compile_rebases_a_copied_seed_and_drops_one_it_cannot_use(self):
        text = GOLDEN.read_text()
        self.assertIn("scripts/ci/swiftpm_seed_rebase.py", text)
        self.assertIn("swiftpm_seed_state=stale", text)

    def test_a_dispatch_from_another_branch_keeps_its_own_derived_data_and_files_no_seed(self):
        text = GOLDEN.read_text()
        self.assertIn('derived="${CMUX_GOLDEN_DERIVED_DATA:-${RUNNER_TEMP:?}/golden-derived-data}"', text)
        self.assertIn('"$files_seed" == 1', text)


if __name__ == "__main__":
    unittest.main()
