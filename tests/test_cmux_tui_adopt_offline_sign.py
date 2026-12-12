#!/usr/bin/env python3
"""adopt-commit-manifest writes the commit manifest with no GitHub API budget in its way.

Run 48895965614 (2026-12-11): both actions/attest-build-provenance tries in
adopt-commit-manifest failed "Failed to persist attestation: API rate limit
exceeded for installation" (the attestations API write), the last try failed
the job before "Upload the commit prefix to R2", no cmux-tui/<sha>/manifest.json
was written, and verify-cdn-publication read a 404 until the next push re-ran
the job. The job now signs offline (scripts/ci/attest-offline/sign.mjs: OIDC,
Fulcio, Rekor), uploads that bundle and the manifest, and stores the
attestation with the API once afterwards, never red. A signing failure fails
the job before any upload.
"""

import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github/workflows/cmux-tui-artifacts.yml"
BUNDLE = "$RUNNER_TEMP/cmux-tui-adopted.sigstore.json"


class AdoptSignsOffline(unittest.TestCase):
    def setUp(self) -> None:
        self.job = yaml.safe_load(WORKFLOW.read_text(encoding="utf-8"))["jobs"]["adopt-commit-manifest"]
        self.steps = self.job["steps"]
        self.names = [s.get("name", "") for s in self.steps]

    def step(self, name: str) -> dict:
        self.assertIn(name, self.names)
        return self.steps[self.names.index(name)]

    def test_no_attestations_api_write_gates_the_upload(self) -> None:
        upload = self.names.index("Upload the commit prefix to R2")
        for s in self.steps[:upload]:
            self.assertNotIn("attest-build-provenance", str(s.get("uses", "")), "the action's API write can be rate limited")
            self.assertNotIn("gh_budget_wait", str(s.get("run", "")), "nothing waits on the REST budget before the manifest")
            self.assertNotIn("attest-store", str(s.get("run", "")), "the API store runs after the manifest")

    def test_signing_is_offline_and_fails_red(self) -> None:
        sign = self.step("Sign raw binary subjects offline")
        self.assertFalse(sign.get("continue-on-error"), "a signing failure fails the job before any upload")
        self.assertEqual(sign.get("if"), "steps.adopt.outputs.state == 'adopted'")
        run = sign["run"]
        self.assertIn("set -euo pipefail", run)
        self.assertIn(f'node scripts/ci/attest-offline/sign.mjs "{BUNDLE}"', run)
        self.assertIn("assets/cmux-tui/cmux-tui-*", run)
        self.assertIn("assets/cmux-tui/manifest.json", run)
        self.assertIn("public-good", sign["env"]["SIGSTORE"])
        self.assertLess(self.names.index("Put the pinned Node on PATH"), self.names.index("Sign raw binary subjects offline"))
        self.assertLess(self.names.index("Sign raw binary subjects offline"), self.names.index("Upload the commit prefix to R2"))
        self.assertEqual(self.job["permissions"].get("id-token"), "write", "sign.mjs needs the job's OIDC token")

    def test_the_upload_requires_the_signed_bundle(self) -> None:
        run = self.step("Upload the commit prefix to R2")["run"]
        self.assertIn(f'BUNDLE="{BUNDLE}"', run)
        self.assertIn('[[ -s "$BUNDLE" ]] || {', run, "no bundle, no manifest: installers verify it offline")
        self.assertLess(run.index("cmux-tui-attestations/"), run.index('manifest_key="cmux-tui/'), "the bundle goes before the manifest")

    def test_the_api_store_is_one_try_after_the_manifest(self) -> None:
        mint = self.step("Mint the cmux-bot attestation token")
        store = self.step("Store the attestation (one try, no budget wait)")
        upload_at = self.names.index("Upload the commit prefix to R2")
        mint_at = self.names.index(mint["name"])
        self.assertLess(upload_at, mint_at)
        self.assertLess(mint_at, self.names.index(store["name"]))
        self.assertTrue(mint["continue-on-error"])
        self.assertTrue(mint["uses"].startswith("actions/create-github-app-token@"))
        self.assertEqual(mint["with"]["repositories"], "${{ github.event.repository.name }}")
        self.assertEqual(
            {key: value for key, value in mint["with"].items() if key.startswith("permission-")},
            {"permission-attestations": "write"},
        )
        self.assertTrue(store.get("continue-on-error"))
        self.assertEqual(store.get("if"), "steps.sign_adopted.outcome == 'success'")
        self.assertIn(f'attest-store.sh "{BUNDLE}"', store["run"])
        self.assertEqual(store["env"]["GH_TOKEN"], "${{ steps.attest-token.outputs.token || github.token }}")

    def test_both_sparse_checkouts_carry_the_offline_signing_inputs(self) -> None:
        sparse = [s for s in self.steps if "sparse" in s.get("with", {}) or "sparse-checkout" in s.get("with", {})]
        self.assertEqual(len(sparse), 2)
        for s in sparse:
            listed = s["with"].get("sparse") or s["with"].get("sparse-checkout")
            self.assertLessEqual(
                {
                    ".node-version",
                    "scripts/ci/attest-offline/",
                    "scripts/ci/ensure-setup-node.sh",
                    "scripts/ci/nightly-steps/attest-store.sh",
                },
                set(listed.split()),
            )


if __name__ == "__main__":
    unittest.main()
