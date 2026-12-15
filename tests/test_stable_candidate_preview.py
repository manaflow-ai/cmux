"""Exercise the read-only Stable candidate preview with two independent workflow revisions."""
import contextlib
import hashlib
import io
import json
import os
from pathlib import Path
import sys
import tempfile
import unittest
from unittest import mock
import zipfile

import yaml

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts"))
import stable_candidate_preview as preview  # noqa: E402


class CandidatePreview(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.bundle = Path(tmp.name) / "signed.zip"
        self.env = dict(GITHUB_REPOSITORY="manaflow-ai/cmux", GITHUB_EVENT_NAME="workflow_dispatch",
                        GITHUB_REF="refs/heads/main", GITHUB_REF_PROTECTED="true",
                        GITHUB_SHA="a" * 40, GITHUB_WORKFLOW_SHA="a" * 40,
                        GITHUB_WORKFLOW_REF="manaflow-ai/cmux/.github/workflows/stable-candidate-preview.yml@refs/heads/main")
        self.setup_run(99)

    def setup_run(self, run):
        source = "b" * 40
        name = f"cmux-nightly-next-macos-stable-arm64-321-{run}.dmg"
        dmg = b"fixture"
        digest = hashlib.sha256(dmg).hexdigest()
        self.xml = f"""<rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
<channel><item><sparkle:version>321</sparkle:version>
<enclosure url="https://files-next.cmux.com/nightly-next/stable/{name}" length="{len(dmg)}"
 sparkle:edSignature="fixture"/></item></channel></rss>"""
        with zipfile.ZipFile(self.bundle, "w") as z:
            z.writestr(name, dmg)
            z.writestr("appcast-arm64.xml", self.xml)
        size = self.bundle.stat().st_size
        archive = hashlib.sha256(self.bundle.read_bytes()).hexdigest()
        self.inputs = dict(candidate_run=str(run), candidate_attempt="2", candidate_workflow_sha="c" * 40,
                           build="321", source_sha=source, arch="arm64", artifact_id="77",
                           artifact_sha256=archive, dmg_sha256=digest)
        repo = {"id": 1144115288, "full_name": "manaflow-ai/cmux"}
        self.run = dict(id=run, run_attempt=2, head_sha="c" * 40, head_branch="nightly-next",
                        path=".github/workflows/stable-next.yml", workflow_id=401342480,
                        repository=repo, head_repository=repo, event="workflow_dispatch")
        self.artifact = dict(id=77, name="stable-next-signed", expired=False, size_in_bytes=size,
                             digest="sha256:" + archive, workflow_run=dict(id=run, head_sha="c" * 40,
                             repository_id=repo["id"], head_repository_id=repo["id"], head_branch="nightly-next"))
        smoke = (f"- stable-next-signed (ID: 77, Size: {size}, Expected Digest: sha256:{archive})\n"
                 f"  DMG: stable-signed/{name}\n  EXPECT_SHA256: {digest}\n  SIGNED: true")
        logs = {
            "plan": f"build 321 was compiled from {source}",
            "crash-class": f"  COMMIT: {source}",
            "sign": (f"  BUILD: 321\n  COMMIT: {source}\n  SIGN: developer-id\n"
                     f"SHA256 digest of uploaded artifact is {archive}\n"
                     "Artifact stable-next-signed successfully finalized. Artifact ID 77"),
            "smoke-26": smoke, "smoke-27": smoke,
        }
        self.jobs = []
        self.logs = {}
        for i, (job, log) in enumerate(logs.items(), 10):
            self.jobs.append(dict(name=job, status="completed", conclusion="success", id=i,
                                  run_id=run, run_attempt=2, head_sha="c" * 40))
            self.logs[f"jobs/{i}/logs"] = "".join("2026-12-15T17:17:13.1478270Z " + line + "\n"
                                                  for line in log.splitlines())
        self.responses = {f"runs/{run}/attempts/2": self.run, "artifacts/77": self.artifact,
                          f"runs/{run}/attempts/2/jobs?per_page=100": dict(jobs=self.jobs, total_count=len(self.jobs))}

    def read(self, path):
        return self.logs[path] if path in self.logs else json.dumps(self.responses[path])

    def check(self):
        preview.validate_receipts(self.env, self.inputs, self.read)

    def test_earlier_and_later_candidates_replay_only_the_chosen_attempt(self):
        for run in (101, 99):
            self.setup_run(run)
            self.check()
            self.assertEqual(preview.validate_bundle(self.inputs, self.bundle), self.xml)

    def test_wrong_workflow_or_ref_fails_before_reads(self):
        for field, value in (("GITHUB_REF", "refs/heads/nightly-next"), ("GITHUB_REF_PROTECTED", "false"),
                             ("GITHUB_REPOSITORY", "fork/cmux"), ("GITHUB_WORKFLOW_SHA", "c" * 40),
                             ("GITHUB_EVENT_NAME", "push"), ("GITHUB_WORKFLOW_REF", "other")):
            with self.subTest(field=field), self.assertRaises(ValueError):
                preview.validate_receipts({**self.env, field: value}, self.inputs, self.fail)

    def test_no_optional_identity_or_architecture_fallback(self):
        for field in self.inputs:
            with self.subTest(field=field), self.assertRaises(ValueError):
                preview.validate_receipts(self.env, {**self.inputs, field: ""}, self.fail)
        for field, value in (("arch", "x86_64"), ("candidate_run", "latest"), ("candidate_attempt", "0"),
                             ("source_sha", "1234"), ("artifact_id", "../77")):
            with self.subTest(field=field), self.assertRaises(ValueError):
                preview.validate_receipts(self.env, {**self.inputs, field: value}, self.fail)

    def test_mixed_or_incomplete_api_receipts_fail(self):
        for obj, key, value in (
            (self.run, "head_branch", "main"), (self.run, "path", ".github/workflows/nightly.yml"),
            (self.run, "head_repository", {"id": 1}), (self.run, "run_attempt", 3),
            (self.run, "head_sha", "b" * 40), (self.artifact, "expired", True),
            (self.artifact, "digest", "sha256:" + "0" * 64), (self.artifact["workflow_run"], "id", 100),
            (self.responses["runs/99/attempts/2/jobs?per_page=100"], "total_count", 6),
            (self.jobs[1], "run_id", 100), (self.jobs[2], "run_attempt", 3),
            (self.jobs[3], "conclusion", "skipped"), (self.jobs[4], "conclusion", "failure"),
            (self.jobs[4], "name", "smoke-26"),
        ):
            with self.subTest(key=key, value=value):
                old, obj[key] = obj[key], value
                with self.assertRaises(ValueError):
                    self.check()
                obj[key] = old

    def test_conflicting_job_evidence_fails(self):
        for job, old, new in ((10, "321", "322"), (11, "b" * 40, "d" * 40), (12, "developer-id", "ad-hoc"),
                              (12, "ID 77", "ID 78"), (13, "ID: 77", "ID: 78"), (13, "arm64", "x86_64"),
                              (14, self.inputs["dmg_sha256"], "d" * 64), (14, "SIGNED: true", "SIGNED: false"),
                              (14, "SIGNED: true", "SIGNED: true\n2026-12-15T17:17:14Z   SIGNED: false")):
            path = f"jobs/{job}/logs"
            with self.subTest(job=job, old=old):
                log = self.logs[path]
                self.logs[path] = log.replace(old, new)
                with self.assertRaises(ValueError):
                    self.check()
                self.logs[path] = log

    def test_validate_actual_zip_dmg_and_feed_identity(self):
        for field in ("artifact_sha256", "dmg_sha256", "build", "candidate_run"):
            with self.subTest(field=field), self.assertRaises(ValueError):
                preview.validate_bundle({**self.inputs, field: "0" * 64}, self.bundle)
        for before, after in ((">321<", ">322<"), ("-99.dmg", "-100.dmg"), ('length="7"', 'length="8"'),
                              ("fixture", "dry-run"), ("</item>", '<cmux:sourceCommit xmlns:cmux="https://cmux.com/xml-namespaces/cmux">' + "a" * 40 + "</cmux:sourceCommit></item>")):
            with self.subTest(before=before):
                with zipfile.ZipFile(self.bundle, "w") as z:
                    z.writestr("cmux-nightly-next-macos-stable-arm64-321-99.dmg", b"fixture")
                    z.writestr("appcast-arm64.xml", self.xml.replace(before, after))
                self.inputs["artifact_sha256"] = hashlib.sha256(self.bundle.read_bytes()).hexdigest()
                with self.assertRaises(ValueError):
                    preview.validate_bundle(self.inputs, self.bundle)

    def test_entrypoint_only_stages_a_feed_for_a_newer_verified_build(self):
        def get(path, output=None):
            if path == "artifacts/77/zip":
                output.write(self.bundle.read_bytes())
                return
            return self.read(path).encode()

        for live in ("320", "321", "322"):
            with tempfile.TemporaryDirectory() as work, mock.patch.dict(os.environ, {
                **self.env, "CANDIDATE": json.dumps(self.inputs),
            }, clear=True), mock.patch.object(preview, "api", get), contextlib.redirect_stdout(io.StringIO()):
                original = Path.cwd()
                try:
                    os.chdir(work)
                    Path("live.xml").write_text(self.xml.replace(">321<", f">{live}<"))
                    if live == "320":
                        preview.main()
                        self.assertEqual(Path("new.xml").read_text(), self.xml)
                    else:
                        with self.assertRaises(ValueError):
                            preview.main()
                        self.assertFalse(Path("new.xml").exists())
                finally:
                    os.chdir(original)

    def test_dispatch_has_no_publish_or_branch_mutation_path(self):
        workflow = yaml.safe_load((ROOT / ".github/workflows/stable-candidate-preview.yml").read_text())
        trigger = workflow.get("on", workflow.get(True))
        self.assertEqual(list(trigger), ["workflow_dispatch"])
        fields = trigger["workflow_dispatch"]["inputs"]
        self.assertEqual(set(fields), set(self.inputs))
        self.assertTrue(all(v["required"] and "default" not in v for v in fields.values()))
        self.assertEqual(workflow["permissions"], {"contents": "read", "actions": "read"})
        self.assertEqual(list(workflow["jobs"]), ["preview"])
        job = workflow["jobs"]["preview"]
        self.assertNotIn("environment", job)
        self.assertNotIn("permissions", job)
        self.assertIn("github.ref == 'refs/heads/main'", job["if"])
        self.assertIn("github.ref_protected", job["if"])
        self.assertNotRegex(str(workflow), r"secrets\.|git (push|checkout)|gh (workflow|run)|publish\.sh|: write")
        self.assertIn("merge-feed", str(job))
        self.assertNotIn("actions/checkout", str(job))


if __name__ == "__main__":
    unittest.main()
