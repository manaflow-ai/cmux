import json
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
DOCS_VERCEL_CONFIG = ROOT / "web/vercel.docs-channel.json"
PRODUCTION_VERCEL_CONFIG = ROOT / "web/vercel.json"
HEALTH_WORKFLOW = ROOT / ".github/workflows/vercel-auth-health.yml"
# The one declared bun (webviews/package.json devEngines); tests/test_ci_change_areas.py
# ties every setup-bun step to it.
BUN_PIN = json.loads((ROOT / "webviews/package.json").read_text())["devEngines"]["packageManager"]["version"]


class DocsDeployAuthGuardTests(unittest.TestCase):
    def test_docs_deploy_excludes_production_crons(self) -> None:
        config = json.loads(DOCS_VERCEL_CONFIG.read_text())
        production_config = json.loads(PRODUCTION_VERCEL_CONFIG.read_text())

        self.assertNotIn("crons", config)
        self.assertEqual(
            config,
            {key: value for key, value in production_config.items() if key != "crons"},
        )

    def test_vercel_auth_is_checked_daily(self) -> None:
        workflow = HEALTH_WORKFLOW.read_text()

        self.assertIn("schedule:", workflow)
        self.assertIn("workflow_dispatch:", workflow)
        self.assertIn(f'bun-version: "{BUN_PIN}"', workflow)
        self.assertIn("bunx vercel@56.3.1 whoami", workflow)
        self.assertIn("VERCEL_TOKEN: ${{ secrets.VERCEL_TOKEN }}", workflow)
        self.assertNotIn("--token", workflow)


if __name__ == "__main__":
    unittest.main()
