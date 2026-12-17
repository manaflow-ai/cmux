"""The optional web-bundle Node restore has a shared fetch deadline and the pinned installer fallback."""
from pathlib import Path
import sys
import unittest

import yaml

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "tests"))
from nightly_workflow_text import nightly_source  # noqa: E402  (nightly.yml with its moved jobs inline)
BUDGET = "CI_CACHE_R2_RESTORE_FETCH_TIMEOUT_SECONDS"


class NightlyWebNodeRestore(unittest.TestCase):
    def test_web_bundle_builders_bound_optional_node_fetch(self):
        jobs = yaml.load(nightly_source(),
                         Loader=getattr(yaml, "CSafeLoader", yaml.SafeLoader))["jobs"]
        for name in ("build-nightly-app", "nightly-next-one", "nightly-next-build",
                     "nightly-next-prebuild", "nightly-next-hedge"):
            with self.subTest(job=name):
                steps = jobs[name]["steps"]
                index = next(i for i, s in enumerate(steps)
                             if s.get("name") == "Restore pinned Node from the CI cache bucket"
                             and "web-node-pin" in s.get("run", ""))
                restore, setup, check = steps[index:index + 3]
                self.assertEqual(restore["env"][BUDGET], "90")
                self.assertEqual(restore["env"]["TOOLCHAIN_R2_ALL"], "1")
                self.assertTrue(restore["continue-on-error"])
                self.assertIn('restore node "${{ steps.web-node-pin.outputs.node_version }}" || true',
                              restore["run"])
                self.assertEqual(setup["name"], "Setup Node (cmux-next web bundles)")
                self.assertEqual(setup["with"]["node-version"],
                                 "${{ steps.web-node-pin.outputs.node_version }}")
                self.assertEqual(check["name"], "Check node is on PATH (cmux-next web bundles)")
                self.assertEqual(check["run"],
                                 'scripts/ci/ensure-setup-node.sh "${{ steps.web-node-pin.outputs.node_version }}"')
                self.assertEqual(restore["if"], setup["if"])
                self.assertEqual(restore["if"], check["if"])


if __name__ == "__main__":
    unittest.main()
