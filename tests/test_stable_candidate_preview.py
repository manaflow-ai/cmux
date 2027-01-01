"""Exercise Stable preview and publication with separate workflow revisions and fake I/O."""
import base64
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


class CandidateApi(unittest.TestCase):
    def test_coloured_log_and_binary_zip_are_private_raw_reads(self):
        flag = "--allow-escape-sequences"
        log = b"\x1b[36;1msetup\x1b[0m\n2026-12-15T00:00:00Z build 321 was compiled from abc"
        for modern in (True, False):
            def run(argv, **kwargs):
                if argv == ["gh", "api", "--help"]:
                    return mock.Mock(stdout=flag.encode() if modern else b"usage")
                self.assertIs(kwargs["stderr"], preview.subprocess.DEVNULL)
                path = argv[-1]
                raw = path.endswith(("/logs", "/zip"))
                if (flag in argv) != (modern and raw):
                    return mock.Mock(returncode=1)
                if path.endswith("/zip"):
                    kwargs["stdout"].write(b"PK\x1b")
                    return mock.Mock(returncode=0, stdout=None)
                self.assertIs(kwargs["stdout"], preview.subprocess.PIPE)
                return mock.Mock(returncode=0, stdout=log if raw else b"{}")

            with self.subTest(modern=modern), mock.patch.object(preview.subprocess, "run", side_effect=run):
                self.assertEqual(preview.api("runs/99/attempts/2"), b"{}")
                self.assertEqual(preview.api("jobs/123/logs"), log)
                output = io.BytesIO()
                preview.api("artifacts/77/zip", output)
                self.assertEqual(output.getvalue(), b"PK\x1b")

    def test_log_read_error_stays_fatal_and_private(self):
        failure = mock.Mock(returncode=1, stdout=b"private redirect", stderr=b"private redirect")
        with mock.patch.object(preview.subprocess, "run", return_value=failure):
            with self.assertRaisesRegex(ValueError, "^cannot read jobs/123/logs$"):
                preview.api("jobs/123/logs")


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



class CandidatePublish(unittest.TestCase):
    """Drive the publisher with a write-once object store and the preview's GitHub fixtures."""

    def setUp(self):
        import stable_candidate_publish as publish
        self.publish = publish
        f = self.f = CandidatePreview()
        f.setUp()
        self.addCleanup(f.doCleanups)
        self.env = {**f.env, "GITHUB_REF": "refs/heads/nightly-next",
                    "GITHUB_WORKFLOW_REF": "manaflow-ai/cmux/.github/workflows/stable-candidate-publish.yml@refs/heads/nightly-next"}
        self.name = preview.dmg_name(f.inputs)
        # RFC 8032 Ed25519 test vector 2. No private key or signing operation.
        key = bytes.fromhex("3d4017c3e843895a92b70aa74d1b7ebc9c982ccf2ec4968cc0cd55f12af4660c")
        signature = bytes.fromhex("92a009a9f0d4cab8720e820b5f642540a2b27b5416503f8fb3762223ebdb69da"
                                  "085ac1e43e15996e458f3613d0f11d8c387b2eaeb4302aeeb00d291612bb0c00")
        self.key = mock.patch.object(publish, "PUBLIC_KEY", key)
        self.key.start()
        self.addCleanup(self.key.stop)
        self.new = (f.xml.replace('length="7"', 'length="1"')
                    .replace("fixture", base64.b64encode(signature).decode())
                    .replace("<enclosure", "<sparkle:shortVersionString>1.2</sparkle:shortVersionString>\n<enclosure"))
        with zipfile.ZipFile(f.bundle, "w") as z:
            z.writestr(self.name, b"r")
            z.writestr("appcast-arm64.xml", self.new)
        size = f.bundle.stat().st_size
        digest = hashlib.sha256(b"r").hexdigest()
        archive = hashlib.sha256(f.bundle.read_bytes()).hexdigest()
        for path, log in f.logs.items():
            f.logs[path] = (log.replace(f.inputs["dmg_sha256"], digest)
                            .replace(f.inputs["artifact_sha256"], archive)
                            .replace(f'Size: {f.artifact["size_in_bytes"]}', f"Size: {size}"))
        f.inputs.update(dmg_sha256=digest, artifact_sha256=archive)
        f.artifact.update(size_in_bytes=size, digest="sha256:" + archive, created_at="2026-12-15T17:09:39Z")
        f.run.update(status="completed", conclusion="failure")
        steps = [
            ["Pick the candidate build", "Resolve the commit the build was compiled from"],
            ["Crash-class concurrency rules", "No crash-class hit added since the last stable build"],
            ["Re-sign the build as cmux NEXT Stable", "Notarize and staple the cmux NEXT Stable DMG",
             "Generate the Sparkle item", "Hand the DMG to the smoke and publish jobs"],
            ["UI tests of cmux NEXT Stable (macOS 26)"], ["UI tests of cmux NEXT Stable (macOS 27)"],
        ]
        for job, names in zip(f.jobs, steps):
            job["steps"] = [dict(name=n, conclusion="success") for n in names]
        self.base = "d" * 40
        for job_id, line in [(10, "short_version=1.2"), (11, f"stable serves 320 ({self.base}); candidate {'b'*40}"),
                             (13, "launch smoke passed: " + digest), (14, "launch smoke passed: " + digest)]:
            f.logs[f"jobs/{job_id}/logs"] += "2026-12-15T17:17:13Z " + line + "\n"
        self.blob = "ce61a504dc8a3a18126e635d697a70d56e77dc1e"
        self.prefix = "nightly-next/stable/"
        self.feed = self.prefix + "appcast-arm64.xml"
        self.live = self.compose(self.new, "", source=self.base).replace(">321<", ">320<").replace("-321-", "-320-")
        self.objects = {self.feed: self.live.encode(), "nightly-next/next/pulled.json": b"[]"}
        self.writes = []
        self.crashes = mock.Mock(return_value=[])
        self.race = False

    def github(self, path, out=None):
        if path == "contents/.github/workflows/stable-next.yml?ref=" + "c"*40:
            return json.dumps({"sha": self.blob})
        if path == "actions/artifacts/77/zip":
            return out.write(self.f.bundle.read_bytes())
        self.assertTrue(path.startswith("actions/"))
        return self.f.read(path[8:])

    @staticmethod
    def compose(new, live, *, source):
        tag = '<cmux:sourceCommit xmlns:cmux="https://cmux.com/xml-namespaces/cmux">' + source + "</cmux:sourceCommit>"
        old = live[live.index("<item>"):live.index("</channel>")] if live else ""
        return new.replace("<item>", "<item><sparkle:channel>cmux-next-stable</sparkle:channel>").replace(
            "</item>", tag + "</item>" + old)

    def read(self, bucket, key):
        self.assertEqual(bucket, "cmux-nightly-next")
        return self.objects.get(key)

    def digest(self, bucket, key):
        value = self.read(bucket, key)
        return hashlib.sha256(value).hexdigest() if value is not None else None

    def create(self, bucket, key, path):
        self.assertIsNone(self.read(bucket, key))
        self.objects[key] = path.read_bytes()
        self.writes.append(key)

    def replace(self, bucket, key, expected, data):
        if self.race:
            self.objects[key] = b"concurrent change"
        if self.digest(bucket, key) != expected:
            raise ValueError("lost CAS")
        self.objects[key] = data
        self.writes.append(key)

    def promote(self):
        return self.publish.publish(self.env, [self.f.inputs], github=self.github, store=self,
                                    merge_feed=self.compose, new_crashes=self.crashes)

    def test_independent_selection_requires_one_source_and_distinct_artifacts(self):
        arm = self.f.inputs
        intel = {**arm, "arch": "x86_64", "artifact_id": "78", "artifact_sha256": "1"*64, "dmg_sha256": "2"*64}
        universal = {**arm, "arch": "universal", "artifact_id": "79", "artifact_sha256": "3"*64, "dmg_sha256": "4"*64}
        for lanes in ([arm], [intel], [universal], [arm, intel], [intel, universal], [arm, intel, universal]):
            self.assertEqual(self.publish.select(lanes), {c["arch"]: c for c in lanes})
        for field in ("candidate_run", "candidate_attempt", "candidate_workflow_sha", "build", "source_sha"):
            with self.subTest(field=field), self.assertRaises(ValueError):
                self.publish.select([arm, {**intel, field: "8"*len(arm[field])}])
        for field in ("arch", "artifact_id", "artifact_sha256", "dmg_sha256"):
            with self.subTest(field=field), self.assertRaises(ValueError):
                self.publish.select([arm, {**intel, field: arm[field]}])
        with self.assertRaisesRegex(ValueError, "no Stable destination"):
            self.publish.publish(self.env, [arm, intel, universal], github=self.fail, store=self,
                                 merge_feed=self.fail, new_crashes=self.fail)
        self.assertFalse(self.writes)

    def test_only_exact_bytes_and_feed_then_no_writes_on_retry(self):
        self.promote()
        key = self.prefix + self.name
        self.assertEqual(self.writes, [key, key + ".signature.json", self.feed])
        self.assertEqual(self.objects[key], b"r")
        self.assertEqual(json.loads(self.objects[key + ".signature.json"])["sha256"], self.f.inputs["dmg_sha256"])
        self.assertEqual(self.objects[self.feed], self.compose(self.new, self.live, source="b"*40).encode())
        self.crashes.assert_called_with("cmux-next@1.2+321")
        self.writes.clear()
        self.promote()
        self.assertFalse(self.writes)
        self.objects[key] = b"wrong"
        with self.assertRaises(ValueError):
            self.promote()
        self.assertFalse(self.writes)

    def test_partial_retry_reuses_only_identical_immutable_files(self):
        self.race = True
        with self.assertRaisesRegex(ValueError, "lost CAS"):
            self.promote()
        self.assertEqual(self.objects[self.feed], b"concurrent change")
        self.race = False
        self.objects[self.feed] = self.live.encode()
        self.writes.clear()
        key = self.prefix + self.name + ".signature.json"
        original = self.objects[key]
        self.objects[key] = b"conflicting signature"
        with self.assertRaises(ValueError):
            self.promote()
        self.assertFalse(self.writes)
        self.objects[key] = original
        self.promote()
        self.assertEqual(self.writes, [self.feed])

    def test_wrong_ref_identity_attempt_or_untested_bytes(self):
        f = self.f
        for obj, field, value in (
            (self.env, "GITHUB_REF", "refs/heads/main"), (self.env, "GITHUB_REF_PROTECTED", "false"),
            (self.env, "GITHUB_WORKFLOW_SHA", "c"*40), (self.env, "GITHUB_WORKFLOW_REF", "other"),
            (f.run, "head_branch", "rc/v1.2.3"), (f.run, "path", ".github/workflows/nightly.yml"),
            (f.inputs, "arch", "universal"), (f.inputs, "arch", "x86_64"), (f.inputs, "compile", "true"),
            (f.inputs, "source_sha", "c"*40), (f.jobs[2], "run_attempt", 1),
            (f.jobs[2]["steps"][1], "conclusion", "skipped"), (f.jobs[4], "conclusion", "failure"),
            (f.logs, "jobs/13/logs", f.logs["jobs/13/logs"].replace("smoke passed", "smoke failed")),
        ):
            with self.subTest(field=field), mock.patch.dict(obj, {field: value}), self.assertRaises(ValueError):
                self.promote()
        with mock.patch.object(self, "blob", "f"*40), self.assertRaises(ValueError):
            self.promote()
        with mock.patch.object(self.publish, "PUBLIC_KEY", b"x"*32), self.assertRaises(ValueError):
            self.promote()
        self.f.bundle.write_bytes(b"changed")
        with self.assertRaises(ValueError):
            self.promote()
        self.assertFalse(self.writes)

    def test_fresh_verdict_required_even_after_immutable_upload(self):
        for key, data in ((self.feed, self.live.replace(">320<", ">322<").encode()),
                          (self.feed, self.live.replace(self.base, "a"*40).encode()),
                          (self.feed, self.live.replace(">320<", ">321<").encode()),
                          (self.prefix + "pulled.json", b'[{"build":"321"}]'),
                          ("nightly-next/next/pulled.json", b'{"build":321}'),
                          ("nightly-next/next/verdicts/321.json", b'{"verdict":"fail"}')):
            with self.subTest(key=key), mock.patch.dict(self.objects, {key: data}), self.assertRaises(ValueError):
                self.promote()
        self.assertFalse(self.writes)
        self.crashes.return_value = [{"id": 1}]
        with self.assertRaises(ValueError):
            self.promote()
        self.assertFalse(self.writes)

        def pull_during_upload(release):
            self.objects[self.prefix + "pulled.json"] = b'[{"build":"321"}]'
            return []

        self.crashes.side_effect = pull_during_upload
        with self.assertRaisesRegex(ValueError, "pulled"):
            self.promote()
        self.assertEqual(len(self.writes), 2)
        self.assertEqual(self.objects[self.feed], self.live.encode())


if __name__ == "__main__":
    unittest.main()
