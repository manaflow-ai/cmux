"""Exercise intended tag resolution and signed handoff receipts without publishing."""
import json
import os
import plistlib
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch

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


if __name__ == "__main__":
    unittest.main()
