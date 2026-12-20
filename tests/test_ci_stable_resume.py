#!/usr/bin/env python3
"""Replay a failed publish run with a signed local archive. No network or release credentials."""
import base64
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest import mock
import zipfile

import yaml

_YAML_SAFE_LOADER = getattr(yaml, "CSafeLoader", yaml.SafeLoader)


def _safe_load_yaml(stream):
    return yaml.load(stream, Loader=_YAML_SAFE_LOADER)

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "tests"))
from fork_reach import eval_if  # noqa: E402

spec = importlib.util.spec_from_file_location("resume", ROOT / ".github/scripts/stable_resume.py")
resume = importlib.util.module_from_spec(spec)
spec.loader.exec_module(resume)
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
        self.root = Path(temp.name).resolve()
        self.archive = self.root / "archive"
        self.out = self.root / "output"
        self.responses = self.root / "responses"
        self.downloads = 0
        stub = self.root / "gh"
        stub.write_text("""#!/usr/bin/env python3
import json, pathlib, sys
root = pathlib.Path(__file__).parent
if sys.argv[1:] == ['api', '--help']:
    print('--allow-escape-sequences')
    sys.exit(0)
assert sys.argv[1] == 'api' and sys.argv[-1].startswith('repos/manaflow-ai/cmux/')
path = sys.argv[-1].split('/', 3)[-1]
assert ('--allow-escape-sequences' in sys.argv) == path.endswith(('/logs', '/zip'))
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
                        GITHUB_RUN_ID="90", GITHUB_RUN_ATTEMPT="3", SIGNING_SDK_FLOOR="27",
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
        self.artifact = dict(id=19, expired=False, size_in_bytes=self.archive.stat().st_size, name="stable-next-signed", digest="sha256:" + zipped,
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
        job(2, "sign", ["Select Xcode", "Re-sign the build as cmux NEXT Stable", "Notarize and staple the cmux NEXT Stable DMG",
                        "Generate the Sparkle item", "Hand the DMG to the smoke and publish jobs"],
            ["  BUILD: 101", f"  COMMIT: {COMMIT}", "  SIGN: developer-id",
             "  CMUX_CI_REQUIRED_MACOS_SDK_MAJOR: 27", "/Xcode/SDKs/MacOSX27.2.sdk",
             "  STABLE_DMG_PREFIX: cmux-nightly-next-macos-stable-arm64-",
             "Artifact stable-next-signed successfully finalized. Artifact ID 19",
             f"SHA256 digest of uploaded artifact is {zipped}"])
        for major in (26, 27):
            job(major, f"smoke-{major}", [f"UI tests of cmux NEXT Stable (macOS {major})"],
                [f"SHA256 digest of downloaded artifact is {zipped}", "  SIGNED: true", f"  DMG: stable-signed/{NAME}",
                 f"  EXPECT_SHA256: {sha(dmg)}", f"launch smoke passed: {sha(dmg)}"])

    def read(self, path, output=None):
        if path == "actions/artifacts/19/zip":
            self.downloads += 1
            output.write(self.archive.read_bytes())
        elif path.endswith("/logs"):
            return self.data[path].encode()
        else:
            return json.dumps(self.data[path]).encode()

    def replay(self, success=False):
        self.out.unlink(missing_ok=True)
        with mock.patch.object(resume, "read", self.read):
            if success:
                resume.restore(self.env)
            else:
                with self.assertRaises((ValueError, OSError, subprocess.CalledProcessError, zipfile.BadZipFile)):
                    resume.restore(self.env)
        self.assertEqual(self.out.exists(), success)

    def outputs(self):
        return dict(line.split("=", 1) for line in self.out.read_text().splitlines())

    def assert_smokes(self, *expected):
        jobs = _safe_load_yaml((ROOT / PATH).read_text())["jobs"]
        ctx = {"needs.plan.result": "success", "needs.sign.result": "skipped",
               "needs.plan.outputs.go": "true", "needs.plan.outputs.archive": "123",
               "needs.plan.outputs.restored": "true"}
        for major in (26, 27):
            key = f"tested_{major}"
            ctx["needs.plan.outputs." + key] = self.outputs().get(key, "")
            cond = jobs[f"smoke-{major}"]["if"].replace("cancelled()", "false")
            self.assertEqual(eval_if(cond, lambda path: [ctx[".".join(path)]]), [major in expected])

    def repin_zip(self):
        old = self.artifact["digest"].split(":")[1]
        new = sha(self.archive.read_bytes())
        self.artifact.update(digest="sha256:" + new, size_in_bytes=self.archive.stat().st_size)
        for key in self.data:
            if key.endswith("/logs"):
                self.data[key] = self.data[key].replace(old, new)

    def test_selected_bytes_survive_feed_rotation_without_a_feed_read(self):
        # Keep one end-to-end CLI run. All other cases mock the same API boundary in-process.
        self.responses.write_text(json.dumps(self.data))
        result = subprocess.run([sys.executable, "-I", ".github/scripts/stable_resume.py"], cwd=ROOT,
                                env=self.env, capture_output=True, text=True, timeout=30)
        self.assertEqual(result.returncode, 0, result.stderr)
        fields = self.outputs()
        self.assert_smokes()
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
        plan = _safe_load_yaml((ROOT / PATH).read_text())["jobs"]["plan"]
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
        publish = _safe_load_yaml((ROOT / PATH).read_text())["jobs"]["publish"]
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
        publish = _safe_load_yaml((ROOT / PATH).read_text())["jobs"]["publish"]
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
        fields = self.outputs()
        self.assertEqual(fields["tested_26"], self.env["DMG_SHA256"])
        self.assertNotIn("tested_27", fields)
        self.assert_smokes(27)

    def test_missing_job_requires_a_complete_page_and_never_implies_a_pass(self):
        self.jobs.pop(3)
        self.replay()  # A truncated response is not evidence of absence.
        self.data["actions/runs/42/attempts/2/jobs?per_page=100"]["total_count"] = len(self.jobs)
        self.replay(True)
        self.assert_smokes(26)
        self.data["actions/jobs/27/logs"] += "\n2026-12-15T00:00:01Z launch smoke passed: " + "0" * 64
        self.replay()

    def test_warm_zip_requires_matching_receipts_and_cache_identity(self):
        self.replay(True)
        key = "actions/jobs/2/logs"
        sign = self.data[key]
        for source, bad in [("arm64", "x86_64"), ("arm64", "universal"), (COMMIT, "f" * 40),
                            ("MacOSX27.2", "MacOSX26.4"), ("MacOSX27.2", "unknown")]:
            with self.subTest(mismatch=bad):
                self.data[key] = sign.replace(source, bad)
                self.replay()
        self.data[key] = sign.replace("MacOSX27.2", "MacOSX26.4").replace("SDK_MAJOR: 27", "SDK_MAJOR: 26")
        self.replay()  # The issuer accepted 26, but this recovery needs 27.
        self.data[key] = sign.replace("MacOSX27.2", "MacOSX27.3")
        self.replay(True)
        self.assertEqual(self.downloads, 2)
        self.assertEqual(len(list(self.root.glob("stable-*.zip"))), 2)

    def test_private_staging_and_targeted_cache_repair(self):
        def snapshot(path):
            return {f.relative_to(path): (f.stat().st_ino, f.read_bytes()) for f in path.rglob("*") if f.is_file()}

        def restored(run, attempt):
            self.env.update(GITHUB_RUN_ID=run, GITHUB_RUN_ATTEMPT=attempt)
            self.replay(True)
            folder = self.root / self.outputs()["folder"]
            self.assertTrue(folder.parent.name.startswith(f"stable-{run}-{attempt}-"))
            self.assertEqual(folder.stat().st_mode & 0o777, 0o700)
            self.assertEqual(sorted(p.name for p in folder.iterdir()), ["appcast-arm64.xml", NAME])
            self.assertEqual((folder / NAME).read_bytes(), b"signed sample")
            return folder

        sibling = restored("89", "3")
        prior = restored("90", "2")
        current = restored("90", "3")
        before = [snapshot(p) for p in (sibling, prior, current)]
        entries = {p: (p.stat().st_ino, p.read_bytes()) for p in self.root.glob("stable-*.zip")}
        self.assertEqual(len(entries), 3)
        self.assertNotEqual(restored("90", "3"), current)
        self.assertEqual(self.downloads, 3)
        target, = self.root.glob("stable-90-3-*.zip")
        target.write_bytes(b"!" * target.stat().st_size)
        restored("90", "3")
        self.assertEqual(self.downloads, 4)
        for path, (inode, data) in entries.items():
            self.assertEqual(path.read_bytes(), data)
            if path != target:
                self.assertEqual(path.stat().st_ino, inode)
        target.write_bytes(b"truncated")
        self.archive.write_bytes(b"bad refresh")
        self.replay()
        self.assertEqual(target.read_bytes(), b"truncated")
        self.assertEqual([snapshot(p) for p in (sibling, prior, current)], before)
        for path, (inode, data) in entries.items():
            if path != target:
                self.assertEqual((path.stat().st_ino, path.read_bytes()), (inode, data))

    def test_refuse_linked_cache_and_paths_outside_staging(self):
        self.replay(True)
        target, = self.root.glob("stable-*.zip")
        with tempfile.TemporaryDirectory() as other:
            outside = Path(other) / "untouched"
            outside.write_bytes(target.read_bytes())
            target.unlink()
            target.symlink_to(outside)
            self.replay()
            self.assertTrue(target.is_symlink())
            target.unlink()
            (self.root / "redirect").symlink_to(other)
            for key, value in [("RUNNER_TEMP", str(self.root / "redirect")),
                               ("GITHUB_STEP_SUMMARY", str(self.root / "redirect/untouched")),
                               ("GITHUB_RUN_ID", "../escape"), ("RESUME_ATTEMPT", "../../1")]:
                with self.subTest(key=key), mock.patch.dict(self.env, {key: value}):
                    self.replay()
            self.assertEqual(list(Path(other).iterdir()), [outside])
            self.assertEqual(outside.read_bytes(), self.archive.read_bytes())

    def test_refuse_unsafe_zip_members_and_bad_inner_hash_after_outer_hash_matches(self):
        with zipfile.ZipFile(self.archive) as archive:
            feed = archive.read("appcast-arm64.xml")
        link = zipfile.ZipInfo(NAME)
        link.external_attr = 0o120777 << 16
        for member, content in [(link, b"signed sample"), ("../outside", b"signed sample"),
                                (NAME.replace("arm64", "x86_64"), b"signed sample"), (NAME, b"changed bytes")]:
            with self.subTest(member=member):
                with zipfile.ZipFile(self.archive, "w") as archive:
                    archive.writestr(member, content)
                    archive.writestr("appcast-arm64.xml", feed)
                self.repin_zip()
                self.replay()
        self.archive.write_bytes(b"not a ZIP")
        self.repin_zip()
        self.replay()
        self.assertFalse(list(self.root.glob("stable-*")))
        self.assertFalse((self.root / "outside").exists())

    def test_readback_detects_damage_before_handoff(self):
        rename = Path.rename

        def damage(path, dst):
            result = rename(path, dst)
            (dst / NAME).write_bytes(b"changed")
            return result

        with mock.patch.object(resume, "read", self.read), mock.patch.object(Path, "rename", damage):
            with self.assertRaisesRegex(ValueError, "DMG readback"):
                resume.restore(self.env)
        self.assertFalse(self.out.exists())
        self.assertFalse(list(self.root.glob("stable-*")))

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
