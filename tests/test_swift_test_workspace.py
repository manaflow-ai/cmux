"""A Swift test build and all its --skip-build consumers must use the same checkout."""
from pathlib import Path
import subprocess
import unittest

import yaml


class SwiftTestWorkspace(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        workflow = Path(__file__).resolve().parents[1] / ".github/workflows/cmux-next.yml"
        cls.steps = yaml.safe_load(workflow.read_text())["jobs"]["swift-test"]["steps"]

    def test_lease_fallback(self):
        step = next(s for s in self.steps if s.get("id") == "spm-root")
        self.assertTrue(step["continue-on-error"])
        self.assertIn("steps.reuse.outputs.hit != 'true'", step["if"])
        for gate in ("CI_SWIFT_TEST_SHARED_ROOT", "CMUX_NEXT_FOLD_GENERATED", "CMUX_OVERMAC_EXEC",
                     "runner.environment == 'self-hosted'", "SWIFT_TARGETS"):
            self.assertIn(gate, step["env"]["SHARE"])
        # Stub the two commands so neither path touches the runner's scratch or contacts the network.
        for share in ("true", "false"):
            script = 'python3() { echo "$@"; }\nbash() { echo "$@"; }\n' + step["run"]
            result = subprocess.run(["bash", "-e", "-c", script], check=True, capture_output=True,
                                    text=True, env={"SHARE": share, "GITHUB_WORKSPACE": "/test checkout"})
            self.assertEqual('owned_spm_scratch.py lease /test checkout' in result.stdout, share == "true")
            self.assertEqual('swift-test-keep-swift-package-builds' in result.stdout, share == "false")

    def test_starts_from_the_base_seed_by_daemon_tests_steps(self):
        """swift-test leases the seed root and restores the seed there, by the very steps daemon-test runs."""
        workflow = Path(__file__).resolve().parents[1] / ".github/workflows/cmux-next.yml"
        daemon = yaml.safe_load(workflow.read_text())["jobs"]["daemon-test"]["steps"]
        names = ["Compute the fast-tier seed keys", "Build on the seed root's kept seed",
                 "Restore the CmuxNext build the base seeded", "Replay the seed's input times"]
        ours, theirs = ([s for s in steps if s.get("name") in names] for steps in (self.steps, daemon))
        self.assertEqual([s["name"] for s in ours], names)
        self.assertEqual(ours, theirs)
        lease = next(s for s in self.steps if s.get("id") == "spm-root")
        self.assertIn("&& '1' || ''", lease["env"]["CMUX_FAST_TIER_OWNED_SEED"])
        self.assertIn("CI_SWIFT_TEST_OWNED_SEED", lease["env"]["CMUX_FAST_TIER_OWNED_SEED"])
        self.assertNotIn("CMUX_FAST_TIER_OWNED_SEED", lease["run"], "the step's env decides, not the command")
        order = [s.get("name") for s in self.steps]
        self.assertLess(order.index(names[-1]), order.index("Build package and tests"))

    def test_same_root_through_tests(self):
        root = "${{ steps.spm-root.outputs.root || github.workspace }}"
        package = root + "/Packages/macOS/CmuxNext"
        dirs = {step["name"]: step.get("working-directory") for step in self.steps if "name" in step}
        for name in ("Install the restored web bundles", "Build the web bundles", "Find the main-thread-heavy suites"):
            self.assertEqual(dirs[name], root)
        self.assertEqual(dirs["Build package and tests"], package)
        self.assertEqual(dirs["Compile string catalogs into the resource bundles"], package)
        for step in self.steps:
            run = step.get("run", "")
            if "build-web-bundles.sh --from" in run:
                self.assertIn('"$GITHUB_WORKSPACE/web-bundles-out"', run)
            if "../../../scripts/" in run or "--skip-build" in run:
                self.assertEqual(step.get("working-directory"), package, step["name"])


if __name__ == "__main__":
    unittest.main()
