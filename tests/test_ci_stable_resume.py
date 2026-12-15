#!/usr/bin/env python3
"""Replay a failed publish run with a signed local archive. No network or release credentials."""
import base64
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
import zipfile

import yaml

ROOT = Path(__file__).resolve().parents[1]
REPO = "manaflow-ai/cmux"
PATH = ".github/workflows/stable-next.yml"
HEAD = "1" * 40
COMMIT = "2" * 40
NAME = "cmux-nightly-next-macos-stable-arm64-101-42.dmg"


def sha(data):
    return hashlib.sha256(data).hexdigest()


class StableResume(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.archive = self.root / "archive"
        self.out = self.root / "output"
        self.responses = self.root / "responses"
        stub = self.root / "gh"
        stub.write_text("""#!/usr/bin/env python3
import json, pathlib, sys
root = pathlib.Path(__file__).parent
assert sys.argv[1] == 'api' and sys.argv[2].startswith('repos/manaflow-ai/cmux/')
path = sys.argv[2].split('/', 3)[-1]
if path == 'actions/artifacts/19/zip':
    sys.stdout.buffer.write((root / 'archive').read_bytes())
else:
    data = json.loads((root / 'responses').read_text())[path]
    print(data if path.endswith('/logs') else json.dumps(data))
""")
        stub.chmod(0o755)
        # The private test key lives only in the temporary directory.
        def openssl(*args):
            return subprocess.check_output(["openssl", *args], cwd=self.root, timeout=10)
        openssl("genpkey", "-algorithm", "ed25519", "-out", "key")
        key = openssl("pkey", "-in", "key", "-pubout", "-outform", "DER")[-32:]
        dmg = b"signed sample"
        (self.root / NAME).write_bytes(dmg)
        sig = openssl("pkeyutl", "-sign", "-inkey", "key", "-rawin", "-in", NAME)
        self.env = dict(os.environ, PATH=str(self.root) + os.pathsep + os.environ["PATH"],
                        GITHUB_REPOSITORY=REPO, GITHUB_REF="refs/heads/nightly-next", MODE="publish",
                        GITHUB_EVENT_NAME="workflow_dispatch", BUILD="101", RESUME_RUN="42", RESUME_ATTEMPT="2", SOURCE_SHA=COMMIT,
                        DMG_SHA256=sha(dmg), STABLE_FEED_BASE="https://files-next.cmux.com/nightly-next/stable",
                        NIGHTLY_NEXT_SPARKLE_PUBLIC_KEY=base64.b64encode(key).decode(), RUNNER_TEMP=str(self.root),
                        GITHUB_OUTPUT=str(self.out), GITHUB_STEP_SUMMARY=str(self.root / "summary"))
        feed = f"""<rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
        <channel><item><sparkle:version>101</sparkle:version>
        <enclosure url="https://files-next.cmux.com/nightly-next/stable/{NAME}" length="{len(dmg)}"
          sparkle:edSignature="{base64.b64encode(sig).decode()}"/></item></channel></rss>"""
        with zipfile.ZipFile(self.archive, "w") as archive:
            archive.writestr(NAME, dmg)
            archive.writestr("appcast-arm64.xml", feed)
        zipped = sha(self.archive.read_bytes())
        repo = {"full_name": REPO, "id": 1144115288}
        self.run = dict(id=42, repository=repo, head_repository=repo, path=PATH, workflow_id=401342480, run_attempt=2, head_sha=HEAD,
                        event="workflow_dispatch", head_branch="nightly-next", status="completed", conclusion="failure")
        self.artifact = dict(id=19, expired=False, name="stable-next-signed", digest="sha256:" + zipped,
                             workflow_run=dict(id=42, head_sha=HEAD, head_branch="nightly-next",
                                               repository_id=1144115288, head_repository_id=1144115288))
        self.jobs = [dict(name="publish", conclusion="skipped", steps=[], status="completed",
                          run_id=42, run_attempt=2, head_sha=HEAD)]
        self.data = {"actions/runs/42": self.run, "actions/runs/42/attempts/2": self.run, "actions/artifacts/19": self.artifact,
                     "actions/runs/42/attempts/2/jobs?per_page=100": dict(total_count=5, jobs=self.jobs),
                     f"contents/{PATH}?ref={HEAD}": dict(sha="ce61a504dc8a3a18126e635d697a70d56e77dc1e")}

        def job(i, name, steps, lines):
            self.jobs.append(dict(id=i, name=name, status="completed", head_sha=HEAD, run_id=42, run_attempt=2, conclusion="success",
                                  steps=[dict(name=s, conclusion="success") for s in steps]))
            self.data[f"actions/jobs/{i}/logs"] = "\n".join(f"2026-12-15T00:00:01Z {line}" for line in lines)

        job(1, "plan", ["Pick the candidate build", "Resolve the commit the build was compiled from"],
            [f"build 101 was compiled from {COMMIT}", "short_version=2.0.0-nightly.101"])
        job(2, "sign", ["Re-sign the build as cmux NEXT Stable", "Notarize and staple the cmux NEXT Stable DMG",
                        "Generate the Sparkle item", "Hand the DMG to the smoke and publish jobs"],
            ["  BUILD: 101", f"  COMMIT: {COMMIT}", "  SIGN: developer-id",
             "Artifact stable-next-signed successfully finalized. Artifact ID 19",
             f"SHA256 digest of uploaded artifact is {zipped}"])
        for major in (26, 27):
            job(major, f"smoke-{major}", [f"UI tests of cmux NEXT Stable (macOS {major})"],
                [f"SHA256 digest of downloaded artifact is {zipped}", "  SIGNED: true", f"  DMG: stable-signed/{NAME}",
                 f"  EXPECT_SHA256: {sha(dmg)}", f"launch smoke passed: {sha(dmg)}"])

    def replay(self, success=False):
        self.responses.write_text(json.dumps(self.data))
        result = subprocess.run([sys.executable, "-I", ".github/scripts/stable_resume.py"], cwd=ROOT,
                                env=self.env, capture_output=True, text=True, timeout=30)
        self.assertEqual(result.returncode == 0, success, result.stderr)
        self.assertEqual(self.out.exists(), success)

    def test_selected_bytes_survive_feed_rotation_without_a_feed_read(self):
        self.replay(True)
        fields = dict(line.split("=", 1) for line in self.out.read_text().splitlines())
        self.assertEqual(fields["commit"], COMMIT)
        self.assertEqual(fields["verified"], "true")
        for key in ["sha256", "tested_26", "tested_27"]:
            self.assertEqual(fields[key], self.env["DMG_SHA256"])

    def test_refuse_wrong_inputs_and_untrusted_or_incomplete_evidence(self):
        for record, key, value in [
            (self.env, "MODE", "dry-run"), (self.env, "BUILD", "102"), (self.env, "SOURCE_SHA", "9" * 40),
            (self.env, "DMG_SHA256", "9" * 64), (self.run, "head_branch", "other"),
            (self.run, "event", "pull_request"), (self.run, "status", "in_progress"),
            (self.data[f"contents/{PATH}?ref={HEAD}"], "sha", "a" * 40), (self.artifact, "expired", True),
            (self.artifact["workflow_run"], "id", 43), (self.jobs[0], "conclusion", "success"),
            (self.jobs[2]["steps"][1], "conclusion", "skipped"), (self.jobs[3], "conclusion", "failure"),
            (self.data, "actions/jobs/27/logs", ""), (self.jobs[4], "run_attempt", 1),
        ]:
            with self.subTest(key=key, value=value):
                prior, record[key] = record[key], value
                try:
                    self.replay()
                finally:
                    record[key] = prior

    def test_pin_cannot_follow_a_rerun(self):
        plan = yaml.safe_load((ROOT / PATH).read_text())["jobs"]["plan"]
        resume, = [s for s in plan["steps"] if s.get("id") == "resume"]
        self.assertIn("inputs.resume_attempt != ''", resume["if"])
        self.assertEqual(resume["env"]["RESUME_ATTEMPT"], "${{ inputs.resume_attempt }}")
        for value in ("", "0", "01", "1", "latest"):
            with self.subTest(attempt=value):
                self.env["RESUME_ATTEMPT"] = value
                self.replay()
        self.env["RESUME_ATTEMPT"] = "2"
        self.data["actions/runs/42"] = dict(self.run, run_attempt=3)
        self.replay()
        self.data["actions/runs/42"] = self.run
        self.data["actions/runs/42/attempts/2"] = dict(self.run, run_attempt=1)
        self.replay()

    def test_unstarted_jobs_still_need_matching_receipts(self):
        prior = self.jobs[4]
        prior.update(conclusion="cancelled", steps=[])
        for record in (prior, self.jobs[0]):
            for key, value in (("run_attempt", 1), ("head_sha", "0" * 40), ("run_id", 8), ("status", "queued")):
                with self.subTest(job=record["name"], key=key):
                    old, record[key] = record[key], value
                    self.replay()
                    record[key] = old
        for conclusion in ("skipped", "cancelled"):
            prior.update(conclusion=conclusion, steps=[dict(name="UI tests of cmux NEXT Stable (macOS 27)",
                                                          conclusion="failure")])
            self.replay()

    def test_old_publisher_cannot_publish_a_restored_candidate(self):
        publish = yaml.safe_load((ROOT / PATH).read_text())["jobs"]["publish"]
        check, = [s["run"] for s in publish["steps"] if "stable-next-publish.sh" in s.get("run", "")]
        scripts = self.root / "scripts/ci"
        scripts.mkdir(parents=True)
        for restored, signature, guard, ok in [
            ("true", False, True, False), ("true", True, False, False),
            ("true", True, True, True), ("", False, False, True),
        ]:
            with self.subTest(restored=restored, signature=signature, guard=guard):
                (scripts / "stable_next.py").write_text(
                    "import sys\nassert sys.argv[1:] == ['stable-signature', '--help']\n" +
                    ("pass" if signature else "sys.exit(2)"))
                (scripts / "stable-next-publish.sh").write_text(
                    ("echo --publish-build\n" if guard else "") + "echo invoked")
                command = check.replace("${{ needs.plan.outputs.restored }}", restored)
                result = subprocess.run(["bash", "-c", command], cwd=self.root, capture_output=True, timeout=10)
                self.assertEqual(result.returncode == 0, ok, result.stderr)
                self.assertEqual(b"invoked" in result.stdout, ok)

    def test_live_stable_rollback_check(self):
        publish = yaml.safe_load((ROOT / PATH).read_text())["jobs"]["publish"]
        check, = [s["run"] for s in publish["steps"] if "stable-pulled.json" in s.get("run", "")]
        stub = 'curl() { printf "%s" "$RESPONSE" > "$ledger"; echo "$STATUS"; }\n'
        for status, body, ok in [(404, "", True), (200, "[]", True), (503, "", False),
                                 (200, '[{"build":"101"}]', False), (200, "", False), (200, "{", False)]:
            with self.subTest(status=status, body=body):
                result = subprocess.run(["bash", "-c", stub + check], cwd=ROOT, capture_output=True,
                                        env=dict(self.env, STATUS=str(status), RESPONSE=body), timeout=10)
                self.assertEqual(result.returncode == 0, ok, result.stderr)

    def test_cancelled_run_reuses_only_the_successful_smoke(self):
        self.run["conclusion"] = self.jobs[0]["conclusion"] = self.jobs[4]["conclusion"] = "cancelled"
        self.jobs[4]["steps"] = []
        self.env["RESUME_ATTEMPT"] = "1"
        self.run["run_attempt"] = 1
        for job in self.jobs:
            job["run_attempt"] = 1
        for suffix in ("", "/jobs?per_page=100"):
            self.data["actions/runs/42/attempts/1" + suffix] = self.data.pop("actions/runs/42/attempts/2" + suffix)
        del self.data["actions/jobs/27/logs"]
        self.replay(True)
        fields = dict(line.split("=", 1) for line in self.out.read_text().splitlines())
        self.assertEqual(fields["tested_26"], self.env["DMG_SHA256"])
        self.assertNotIn("tested_27", fields)

    def test_cancelled_during_publication_cannot_resume(self):
        self.run["conclusion"] = self.jobs[0]["conclusion"] = "cancelled"
        self.jobs[0]["steps"] = [{"name": "Publish"}]
        self.replay()

    def test_corrupted_archive(self):
        self.archive.write_bytes(b"changed")
        self.replay()

    def test_wrong_sparkle_key(self):
        self.env["NIGHTLY_NEXT_SPARKLE_PUBLIC_KEY"] = base64.b64encode(b"x" * 32).decode()
        self.replay()


if __name__ == "__main__":
    unittest.main()
