#!/usr/bin/env python3
"""The signer reads the grafted live code variant over parallel range requests first.

One actions/download-artifact stream read the ~550 MB variant at under 0.4 MB/s on
a signing Mac, so both the 8 and the 15 minute attempts timed out and the variant
was never signed. The fast path reads the same exact-run ZIP, pinned by digest,
and any miss leaves the unchanged download steps to run.
"""
from __future__ import annotations

import hashlib
import io
import os
import sys
import tempfile
import unittest
import zipfile
from pathlib import Path
from unittest import mock

import yaml

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts/ci"))
import parallel_artifact_download as transport  # noqa: E402


def zip_of(members) -> bytes:
    buffer = io.BytesIO()
    with zipfile.ZipFile(buffer, "w", zipfile.ZIP_STORED) as zipped:
        for name, payload in members:
            zipped.writestr(name, payload)
    return buffer.getvalue()


class GraftedVariantTransportTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name)
        self.variant = os.urandom(40_000)

    def tearDown(self):
        self.tmp.cleanup()

    def run_main(self, payload, digest=None):
        output = self.root / "output"
        output.unlink(missing_ok=True)

        def metadata(repository, artifact_id, token=None):
            return {"id": 77, "expired": False, "size_in_bytes": len(payload),
                    "digest": "sha256:" + hashlib.sha256(payload).hexdigest(), "workflow_run": {"id": 9}}

        def fetch(repository, artifact_id, target, size, token=None):
            Path(target).write_bytes(payload)

        real_restore = transport.restore_aggregate

        def restore(*args, **kwargs):
            return real_restore(*args, **kwargs, metadata=metadata, fetch_zip=fetch)

        env = {"RUNNER_TEMP": str(self.root), "GITHUB_OUTPUT": str(output),
               "GITHUB_REPOSITORY": "manaflow-ai/cmux", "GITHUB_RUN_ID": "9", "ARTIFACT_ID": "77",
               "ARTIFACT_PROVIDER_DIGEST": digest or hashlib.sha256(payload).hexdigest(),
               "ARTIFACT_PRODUCT_KIND": "live-code-variant", "GH_TOKEN": "must-not-reach-blob"}
        with mock.patch.dict(os.environ, env, clear=True), \
                mock.patch.object(transport, "restore_aggregate", side_effect=restore):
            self.assertEqual(transport.main(), 0)
        return output.read_text()

    def test_variant_lands_where_the_signer_reads_it(self):
        out = self.run_main(zip_of([("live-code-variant.tar.gz", self.variant)]))
        self.assertEqual((self.root / "live-code-variant/live-code-variant.tar.gz").read_bytes(), self.variant)
        self.assertIn("hit=true", out)

    def test_wrong_member_or_digest_is_a_clean_miss(self):
        for payload, digest in ((zip_of([("overlay.tar.gz", self.variant)]), None),
                                (zip_of([("live-code-variant.tar.gz", self.variant)]), "0" * 64)):
            with self.subTest(digest=digest):
                out = self.run_main(payload, digest)
                self.assertNotIn("hit=true", out)
                self.assertFalse((self.root / "live-code-variant").exists())


class GraftedVariantWiringTests(unittest.TestCase):
    def test_sign_job_tries_parallel_ranges_then_the_unchanged_download(self):
        jobs = yaml.safe_load((ROOT / ".github/workflows/nightly.yml").read_text(encoding="utf-8"))["jobs"]
        prepare, sign = jobs["prepare-live-code-variant"], jobs["sign-live-code-variant"]
        self.assertIn("steps.upload-grafted.outputs.artifact-id", prepare["outputs"]["grafted_id"])
        self.assertIn("steps.upload-grafted.outputs.artifact-digest", prepare["outputs"]["grafted_digest"])
        upload = next(s for s in prepare["steps"]
                      if isinstance(s, dict) and s.get("name") == "Upload the grafted variant")
        self.assertEqual(upload["id"], "upload-grafted")
        self.assertEqual(sign["permissions"], {"contents": "read", "actions": "read"})
        names = [s.get("name") for s in sign["steps"] if isinstance(s, dict)]
        steps = {s.get("name"): s for s in sign["steps"] if isinstance(s, dict)}
        fast = steps["Download the grafted variant (parallel ranges)"]
        self.assertTrue(fast["continue-on-error"])
        self.assertEqual(fast["env"]["ARTIFACT_PRODUCT_KIND"], "live-code-variant")
        self.assertIn("grafted_id", fast["env"]["ARTIFACT_ID"])
        self.assertIn("grafted_digest", fast["env"]["ARTIFACT_PROVIDER_DIGEST"])
        self.assertIn("parallel_artifact_download.py", fast["run"])
        slow = steps["Download the grafted variant"]
        self.assertEqual(slow["if"], "steps.grafted-parallel.outputs.hit != 'true'")
        self.assertLess(names.index("Download the grafted variant (parallel ranges)"),
                        names.index("Download the grafted variant"))
        # The retry still keys on the canonical download failing; a skipped step never fails.
        self.assertEqual(steps["Download the grafted variant (retry)"]["if"],
                         "!cancelled() && steps.grafted-download.outcome == 'failure'")


if __name__ == "__main__":
    unittest.main(verbosity=2)
