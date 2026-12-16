"""Exercise intended tag resolution and signed handoff receipts without publishing."""
import hashlib
import io
import json
import os
import plistlib
from pathlib import Path
import sys
import tempfile
import unittest
import zipfile
from unittest.mock import patch

import yaml

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / ".github/scripts"))
import public_release_prepare as prep  # noqa: E402


class Prepare(unittest.TestCase):
    def setUp(self):
        ref = "refs/heads/rc/v2.0.1-latest"
        self.env = dict(GITHUB_REPOSITORY=prep.REPO, GITHUB_EVENT_NAME="workflow_dispatch",
                        GITHUB_REF_PROTECTED="true", GITHUB_REF=ref, GITHUB_SHA="a"*40,
                        GITHUB_WORKFLOW_SHA="a"*40, GITHUB_WORKFLOW_REF=f"{prep.REPO}/.github/workflows/release.yml@{ref}",
                        PREPARE_TAG="v2.0.1", PREPARE_SHA="a"*40, GITHUB_RUN_ID="23", GITHUB_RUN_ATTEMPT="2",
                        RELEASE_VARIANT="universal", PACKAGE_ID="77", PACKAGE_DIGEST="d"*64)

    def test_explicit_protected_source_only(self):
        self.assertEqual(prep.validate(self.env, lambda _: []), "v2.0.1")
        for key, value in (("GITHUB_REF_PROTECTED", "false"), ("GITHUB_EVENT_NAME", "push"),
                           ("GITHUB_REF", "refs/heads/other"), ("GITHUB_WORKFLOW_SHA", "b"*40),
                           ("PREPARE_SHA", ""), ("PREPARE_TAG", "rc/v2.0.1"), ("PREPARE_TAG", "v2.0.1\nbad")):
            with self.subTest(key=key), self.assertRaises(ValueError):
                prep.validate({**self.env, key: value}, self.fail)

    def test_annotated_and_lightweight_tag_conflicts(self):
        target = {"type": "commit", "sha": "a"*40}
        for kind in ("commit", "tag"):
            refs = [{"ref": "refs/tags/v2.0.1", "object": target if kind == "commit" else {"type": "tag", "sha": "e"*40}}]
            def read(path):
                return {"object": target} if path.startswith("git/tags/") else refs
            self.assertEqual(prep.validate(self.env, read), "v2.0.1")
            with patch.dict(target, sha="b"*40), self.assertRaisesRegex(ValueError, "elsewhere"):
                prep.validate(self.env, read)

    def test_draft_must_be_private_and_pinned(self):
        release = dict(id=8, tag_name="v2.0.1", target_commitish="a"*40, draft=True)
        def read(path):
            return release if path == "releases/8" else []
        env = {**self.env, "PREPARE_DRAFT": "8"}
        self.assertEqual(prep.validate(env, read), "v2.0.1")
        for key, value in (("id", 7), ("tag_name", "v1.0.0"), ("target_commitish", "main"), ("draft", False)):
            with self.subTest(key=key), patch.dict(release, {key: value}), self.assertRaises(ValueError):
                prep.validate(env, read)

    def test_signed_manifest_and_appcast_match_tag_and_build(self):
        base = f"https://github.com/{prep.REPO}/releases/download/v2.0.1"
        info = dict(CFBundleIdentifier="com.cmuxterm.app", CFBundleShortVersionString="2.0.1",
                    CFBundleVersion="118", SUFeedURL=f"https://github.com/{prep.REPO}/releases/latest/download/appcast.xml",
                    CMUXRemoteDaemonManifestJSON=json.dumps(dict(releaseTag="v2.0.1", releaseURL=base)))
        with tempfile.TemporaryDirectory() as tmp:
            folder = Path(tmp) / "release-handoff"
            folder.mkdir()
            (folder/"cmux-macos.dmg").write_bytes(b"fixture")
            xml = f"""<rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle"><channel>
<item><sparkle:version>118</sparkle:version>
<enclosure url="{base}/cmux-macos.dmg" length="7" sparkle:edSignature="fixture"/></item></channel></rss>"""
            (folder/"appcast-universal.xml").write_text(xml)
            def record():
                return prep.receipt(self.env, info, folder, False, "v2.0.1")[0]
            result = record()
            self.assertEqual((result["source"], result["run"], result["attempt"], result["artifact_id"]),
                             ("a"*40, "23", "2", "77"))
            self.assertEqual(result["assets"]["cmux-macos.dmg"]["size"], 7)
            plist = Path(tmp) / "Info.plist"
            plist.write_bytes(plistlib.dumps({**info, "SUPublicEDKey": "key"}))
            self.addCleanup(os.chdir, os.getcwd())
            os.chdir(tmp)
            for draft in ("", "19"):
                env = dict(self.env, PRIMARY="arm64", PREPARE_DRAFT=draft, GH_TOKEN="test")
                with patch.object(prep, "APP", plist), patch.object(sys, "argv", ["prepare", "record"]), \
                        patch.object(prep, "validate", return_value="v2.0.1"), patch.object(prep.subprocess, "run") as run:
                    prep.main(env)
                    self.assertEqual(run.call_count, 2 if draft else 1)
                    swift = run.call_args_list[0]
                    self.assertEqual(swift.args[0][-2:], ["key", "fixture"])
                    self.assertNotIn("GH_TOKEN", swift.kwargs["env"])
                    if draft:
                        self.assertEqual(run.call_args.args[0][-4:],
                                         ["--release-id", draft, "--immutable", "release-handoff/cmux-macos.dmg"])
                    saved = json.loads(Path("release-receipt.json").read_bytes())
                    self.assertEqual(saved["draft"], draft)
                    self.assertEqual(saved["assets"], result["assets"])
            with patch.dict(info, CMUXRemoteDaemonManifestJSON=info["CMUXRemoteDaemonManifestJSON"].replace(
                    "v2.0.1", "rc/v2.0.1-latest")), self.assertRaisesRegex(ValueError, "identity"):
                record()
            with patch.dict(self.env, CMUX_TUI_ARM64_ONLY="1"), self.assertRaises(ValueError):
                record()
            (folder/"appcast-universal.xml").write_text(xml.replace("118", "117"))
            with self.assertRaisesRegex(ValueError, "enclosure"):
                record()


class TagRoute(unittest.TestCase):
    def setUp(self):
        from public_release_tag import select
        self.select = select
        self.sha = "a"*40
        self.ref = "refs/tags/v2.0.1"
        self.env = dict(GITHUB_REPOSITORY=prep.REPO, GITHUB_REF=self.ref, GITHUB_EVENT_NAME="push",
                        GITHUB_SHA=self.sha, GITHUB_WORKFLOW_SHA=self.sha, GITHUB_REF_PROTECTED="true",
                        GITHUB_WORKFLOW_REF=f"{prep.REPO}/.github/workflows/release.yml@{self.ref}")
        self.event = dict(ref=self.ref, before="0"*40, after=self.sha, created=True, deleted=False, forced=False,
                          repository=dict(id=1144115288))
        self.run = dict(id=23, run_attempt=2, head_sha=self.sha, head_branch="rc/v2.0.1", event="workflow_dispatch",
                        workflow_id=227907677, path=".github/workflows/release.yml",
                        display_title="Prepare public v2.0.1 draft 19 all", head_repository={"id": 1144115288})
        self.jobs, self.artifacts, self.zips = [], [], {}
        self.latest = dict(draft=False, prerelease=False, assets=[
            dict(name=n, state="uploaded", size=100, digest="sha256:"+hashlib.sha256(n.encode()).hexdigest())
            for n in ("appcast.xml", "appcast-arm64.xml", "appcast-x86_64.xml")])
        self.runs = [self.run]
        self.sha_at_tag = self.sha
        for i, arch in enumerate(("arm64", "x86_64", "universal")):
            self.lane(arch, i)

    def lane(self, arch, i, **changes):
        record = dict(run="23", attempt="2", tag="v2.0.1", source=self.sha, draft="19", arch=arch, build="118",
                      manifest="e"*64, artifact_id=str(100+i), artifact_digest="b"*64)
        record.update(changes)
        out = io.BytesIO()
        with zipfile.ZipFile(out, "w") as z:
            z.writestr("release-receipt.json", json.dumps(record))
        data = out.getvalue()
        self.zips[200+i] = data
        self.artifacts.extend([
            dict(name=f"cmux-release-receipt-{arch}-2", id=200+i, size_in_bytes=len(data), expired=False,
                 digest="sha256:"+hashlib.sha256(data).hexdigest()),
            dict(name=f"cmux-release-variant-{arch}", id=100+i, digest="sha256:"+"b"*64, expired=False)])
        self.jobs.append(dict(run_attempt=2, run_id=23, head_sha=self.sha, conclusion="success",
                              steps=[dict(name=f"Retain the prepared public release receipt for {arch}", conclusion="success")]))

    def read(self, path):
        if path == "releases/latest":
            return self.latest
        if path == "commits/" + self.ref:
            return {"sha": self.sha_at_tag}
        if path == "git/ref/tags/v2.0.1":
            return {"ref": self.ref, "object": {"sha": self.sha, "type": "commit"}}
        if path == f"actions/workflows/227907677/runs?event=workflow_dispatch&head_sha={self.sha}&per_page=100":
            return dict(workflow_runs=self.runs, total_count=len(self.runs))
        if path == "actions/runs/23/artifacts?per_page=100":
            return dict(artifacts=self.artifacts, total_count=len(self.artifacts))
        if path in ("actions/runs/23/attempts/2/jobs?per_page=100", "actions/runs/23/attempts/3/jobs?per_page=100"):
            return dict(jobs=self.jobs, total_count=len(self.jobs))
        self.fail(path)

    def route(self):
        return self.select(self.env, self.event, self.read, self.zips.__getitem__, lambda name: name.encode())

    def test_normal_build_only_without_a_matching_preparation(self):
        self.runs = []
        self.assertIsNone(self.route())
        self.runs = [{**self.run, "display_title": "Release macOS app"}]
        self.assertIsNone(self.route())

    def test_generate_exact_pins_for_staged_preparation(self):
        result = self.route()
        self.assertEqual(result["receipts"]["x86_64"],
                         dict(id="201", digest="sha256:"+hashlib.sha256(self.zips[201]).hexdigest()))
        self.assertEqual(set(result["receipts"]), {"arm64", "x86_64", "universal"})
        self.assertEqual(result["previous"]["appcast.xml"], hashlib.sha256(b"appcast.xml").hexdigest())
        self.assertEqual(result["build"], "118")
        self.assertEqual(result["draft"], "19")
        self.assertEqual(result["attempt"], "2")

    def test_previous_pins_must_come_from_uploaded_release_feeds(self):
        for key, value in (("state", "starter"), ("digest", None), ("name", "missing.xml")):
            with self.subTest(key=key), patch.dict(self.latest["assets"][0], {key: value}), self.assertRaises(ValueError):
                self.route()

    def test_cli_and_tag_summary_round_trip(self):
        import public_release_tag as router
        expected = self.route()
        with patch.object(sys, "argv", ["tag", "--run", "23", "--attempt", "2"]), \
                patch.object(router, "get", side_effect=lambda p: self.run if p == "actions/runs/23/attempts/2"
                             else self.read(p)), patch.object(router, "receipt_zip", self.zips.__getitem__), \
                patch.object(router, "public_feed", lambda n: n.encode()), patch.object(sys, "stdout", io.StringIO()) as buf:
            router.main()
            self.assertEqual(json.loads(buf.getvalue()), expected)
        with tempfile.TemporaryDirectory() as tmp:
            files = {key: str(Path(tmp) / key) for key in ("GITHUB_EVENT_PATH", "GITHUB_OUTPUT", "GITHUB_STEP_SUMMARY")}
            Path(files["GITHUB_EVENT_PATH"]).write_text(json.dumps(self.event))
            with patch.dict(os.environ, files), patch.object(sys, "argv", ["tag"]), \
                    patch.object(router, "select", return_value=expected):
                router.main()
            self.assertEqual(Path(files["GITHUB_OUTPUT"]).read_text(), "route=prepared\n")
            self.assertIn(json.dumps(expected, sort_keys=True), Path(files["GITHUB_STEP_SUMMARY"]).read_text())

    def test_partial_wrong_attempt_or_ambiguous_staging_stops_both_paths(self):
        for obj, key, value in ((self.env, "GITHUB_REF_PROTECTED", "false"), (self.event, "forced", True),
                                (self.event, "ref", "refs/heads/main"), (self.run, "head_branch", "topic"),
                                (self.run, "run_attempt", 3), (self.jobs[1], "conclusion", "failure"),
                                (self.artifacts[0], "expired", True), (self.artifacts[1], "digest", "sha256:"+"f"*64),
                                (self.zips, 201, b"corrupt")):
            with self.subTest(key=key), patch.dict(obj, {key: value}), self.assertRaises(ValueError):
                self.route()
        self.run["display_title"] = "Prepare public v2.0.1 draft 19 split"
        with self.assertRaises(ValueError):
            self.route()
        self.run["display_title"] = "Prepare public v2.0.1 draft 19 all"
        self.runs.append(self.run)
        with self.assertRaises(ValueError):
            self.route()
        self.runs.pop()
        self.artifacts.pop()
        with self.assertRaises(ValueError):
            self.route()
        self.sha_at_tag = "f"*40
        self.runs = []
        with self.assertRaises(ValueError):
            self.route()

    def test_every_mac_root_requires_an_explicit_build_result(self):
        jobs = yaml.safe_load((ROOT / ".github/workflows/release.yml").read_text())["jobs"]
        for name in ("generate-ios-screenshots", "build-ghostty-cli-helper", "resolve-release-cmux-tui-client"):
            self.assertIn("pick-sign-runner", jobs[name]["needs"])
            self.assertIn("needs.pick-sign-runner.outputs.tag_route == 'build'", jobs[name]["if"])
        self.assertEqual(jobs["pick-sign-runner"]["permissions"], {"actions": "read", "contents": "read"})
        self.assertIn("needs.pick-sign-runner.outputs.tag_route == 'build'", jobs["publish-release"]["if"])


if __name__ == "__main__":
    unittest.main()
