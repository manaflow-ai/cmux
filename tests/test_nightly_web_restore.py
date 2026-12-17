"""Nightly web-bundle exact R2 restores must not download actions for other providers."""

from pathlib import Path
import unittest

import yaml

ROOT = Path(__file__).resolve().parents[1]


def read(path):
    return yaml.load((ROOT / path).read_text(), Loader=getattr(yaml, "CSafeLoader", yaml.SafeLoader))


class NightlyWebRestore(unittest.TestCase):
    def test_split_builders_only_prepare_the_selected_provider(self):
        jobs = read(".github/workflows/nightly.yml")["jobs"]

        def restore(job, step_id="app-web-r2"):
            return next(step for step in jobs[job]["steps"] if step.get("id") == step_id)

        action = "./.github/actions/cache-restore-r2"
        original = restore("build-nightly-app")
        self.assertEqual(original["uses"], action)
        for job in ("nightly-next-build", "nightly-next-prebuild", "nightly-next-hedge"):
            self.assertEqual(restore(job), original)
        # RFD 0217: the signer compiles nothing, so it restores no web bundles; its builders above do.
        self.assertFalse(any(step.get("id") == "app-web-r2" for step in jobs["nightly-next-one"]["steps"]))
        inputs_restore = restore("build-nightly-inputs", "web-bundle-r2")
        self.assertEqual(inputs_restore["uses"], action)
        self.assertEqual(original["with"]["backend"], "r2")
        self.assertTrue(original["continue-on-error"])
        self.assertNotIn("restore-keys", original["with"])

        # GitHub prepares nested uses before checking their if expressions.
        # Keep the same R2 shell, outputs and best-effort receipt as the general action.
        general = read(".github/actions/cache-restore/action.yml")
        direct = read(action + "/action.yml")
        expected = [step for step in general["runs"]["steps"] if step["id"] in ("receipt-clock", "r2", "receipt")]
        receipt = expected[-1]["env"]
        expected[-1]["env"] = {k: v for k, v in receipt.items() if not k.startswith(("CACHE_WARP_", "CACHE_GITHUB_"))}
        self.assertEqual(direct["runs"]["steps"], expected)
        self.assertFalse(any("uses" in step for step in expected))
        for output in ("cache-hit", "cache-matched-key"):
            self.assertEqual(direct["outputs"][output]["value"], "${{ steps.r2.outputs." + output + " }}")


if __name__ == "__main__":
    unittest.main()
