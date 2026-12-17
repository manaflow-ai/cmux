#!/usr/bin/env python3
"""The production Cloud journey calls no real model and reads no model secret.

Leo, 2026-11-30 (ask-30c20ba881): "id rather we just remove all the true calls to models cuz we've basically got a
handle on what kinds of tools and folders they expect at this point". Every row (and the staging preclaim) runs on the
shared model stub (tests/fixtures/model-stub) with a made-up login; the stub logs cred_sha256 per request, so the
credential hop is still proved. This holds the workflow to that: no real-model row, no `--model real`, and none of
the real-model secrets (the journey's Claude login, its pool, the repository's Claude token, the Codex auth.json,
provider API keys).
"""
from pathlib import Path
import re
import unittest

import yaml

WORKFLOW = Path(__file__).resolve().parents[1] / ".github/workflows/cloud-journey-prod.yml"
MODEL_SECRETS = (
    "CLAUDE_CODE_OAUTH_TOKEN",
    "CMUX_JOURNEY_CLAUDE_CODE_OAUTH_TOKEN",
    "CMUX_JOURNEY_CLAUDE_OAUTH_POOL",
    "CODEX_AUTH_JSON",
    "ANTHROPIC_API_KEY",
    "OPENAI_API_KEY",
)


class NoModelSecretsTest(unittest.TestCase):
    def test_no_model_secret_is_read(self):
        text = WORKFLOW.read_text()
        read = set(re.findall(r"secrets\.([A-Z0-9_]+)", text))
        self.assertEqual(read & set(MODEL_SECRETS), set())

    def test_no_real_model_run(self):
        text = WORKFLOW.read_text()
        self.assertNotIn("--model real", text)
        doc = yaml.safe_load(text)
        on = doc.get("on", doc.get(True))  # PyYAML reads a bare `on:` key as True.
        self.assertEqual(on["workflow_dispatch"]["inputs"]["model"]["options"], ["stub"])
        for job in doc["jobs"].values():
            for row in job.get("strategy", {}).get("matrix", {}).get("include", []):
                self.assertEqual(row["model"], "stub", row)

    def test_every_journey_run_is_on_the_stub(self):
        runs = re.findall(r"bun scripts/cmux-next/cloud-journey\.ts[^\n]*", WORKFLOW.read_text())
        self.assertTrue(runs)
        for run in runs:
            self.assertRegex(run, r'--model (stub|"\$MODEL")', run)


if __name__ == "__main__":
    unittest.main()
