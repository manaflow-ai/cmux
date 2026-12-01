"""The iOS verify post-token mint runs with Node's proxy switch on.

A Mac runner behind the egress front has HTTPS_PROXY set, and actions/create-github-app-token (Node 24) refuses to
start without NODE_USE_ENV_PROXY=1, so the continue-on-error mint left the post token empty and the record's comment
was refused on a read-only pool token (job 141487489165).
"""
import unittest
from pathlib import Path

import yaml

WF = Path(__file__).resolve().parents[1] / ".github/workflows/cmux-next-ios-verify-auto.yml"


class PostTokenMintProxy(unittest.TestCase):
    def test_post_token_mint_sets_node_use_env_proxy(self) -> None:
        doc = yaml.safe_load(WF.read_text(encoding="utf-8"))
        steps = [s for job in doc["jobs"].values() for s in job.get("steps", []) if s.get("id") == "post-token"]
        self.assertEqual(len(steps), 1)
        self.assertIn("create-github-app-token", steps[0]["uses"])
        self.assertEqual(str(steps[0].get("env", {}).get("NODE_USE_ENV_PROXY")), "1")


if __name__ == "__main__":
    unittest.main()
