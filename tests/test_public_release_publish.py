"""Replay the protected publisher against fake Actions and GitHub Releases."""
import hashlib
import io
import json
from pathlib import Path
import sys
import time
import unittest
from unittest.mock import patch
import zipfile

import yaml

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts"))
import public_release_publish as p  # noqa: E402
sys.path.insert(0, str(ROOT / "tests"))
from test_compose_stable_appcast import sparkle_pick  # noqa: E402
from test_ci_secret_jobs_secret_jit import KEY_JIT_LABELS, leads_with_jit  # noqa: E402


def pin(data):
    return dict(size=len(data), digest="sha256:" + hashlib.sha256(data).hexdigest())


class Handoff(unittest.TestCase):
    repo = p.REPO
    api_url = "https://api.github.com"

    def setUp(self):
        self.env = dict(GITHUB_REPOSITORY=p.REPO, GITHUB_REF=p.REF, GITHUB_REF_PROTECTED="true",
                        GITHUB_EVENT_NAME="workflow_dispatch", GITHUB_SHA="c"*40, GITHUB_WORKFLOW_SHA="c"*40,
                        GITHUB_WORKFLOW_REF=f"{p.REPO}/.github/workflows/publish-prepared-release.yml@{p.REF}")
        self.c = dict(run="24", attempt="2", tag="v2.0.1", source="a"*40, build="118", draft="19",
                      previous=dict.fromkeys(p.feeds.NAMES, "d"*64), receipts={})
        repo = dict(id=1144115288, full_name=p.REPO)
        self.run_data = dict(id=24, run_attempt=2, workflow_id=227907677, event="workflow_dispatch",
                             head_sha="a"*40, path=p.PRODUCER, head_branch="rc/v2.0.1", repository=repo, head_repository=repo)
        self.release = dict(id=19, tag_name="v2.0.1", draft=True, target_commitish="a"*40, prerelease=True)
        self.latest = dict(id=18, tag_name="v2.0.0")
        self.tag = dict(sha="a"*40)
        self.files, self.api, self.jobs, self.downloads, self.writes = {}, {}, [], [], []
        self.api.update({f"contents/{file}?ref={'a'*40}": {"sha": blob} for file, blob in p.BLOBS.items()})
        self.api["actions/runs/24/attempts/2"] = self.run_data
        self.api["commits/refs/tags/v2.0.1"] = self.tag
        self.api["releases/latest"] = self.latest
        self.lanes(["universal"])
        for name, result in [("preflight", None), ("publish", {"feeds_written": 3})]:
            adapter = patch.object(p.feeds, name, return_value=result)
            setattr(self, name, adapter.start())
            self.addCleanup(adapter.stop)

    def archive(self, ident, name, entries):
        output = io.BytesIO()
        with zipfile.ZipFile(output, "w") as z:
            for member, data in entries.items():
                z.writestr(member, data)
        raw = output.getvalue()
        path = f"actions/artifacts/{ident}"
        self.api[path] = dict(id=ident, name=name, digest=pin(raw)["digest"], expired=False, size_in_bytes=len(raw),
                              workflow_run=dict(head_sha="a"*40, head_branch="rc/v2.0.1", id=24,
                                                repository_id=1144115288, head_repository_id=1144115288))
        self.api[path + "/zip"] = raw
        return dict(id=str(ident), digest=pin(raw)["digest"])

    def lanes(self, arches, conflict=False):
        self.c["receipts"].clear()
        self.files.clear()
        self.jobs.clear()
        for i, arch in enumerate(arches):
            dmg = p.DMGS[arch]
            entries = {dmg: b"signed"}
            steps = [*p.STEPS, p.RECEIPT_STEP + arch]
            if i == 0:
                entries.update({name: name.encode() for name in p.COMMON})
                steps.append("Attest SSH daemon release assets")
            cpu = "arm64 x86_64" if arch == "universal" else arch
            name = "build-sign-notarize" + (f" ({arch}, {cpu})" if len(arches) > 1 else "")
            job = dict(name=name, status="completed", conclusion="success",
                       run_id=24, run_attempt=2, head_sha="a"*40, steps=[dict(name=s, conclusion="success") for s in steps])
            self.jobs.append(job)
            assets = {k: pin(v) for k, v in entries.items()}
            self.files.update({k: dict(**v, state="uploaded") for k, v in assets.items()})
            package = self.archive(100+i, "cmux-release-variant-" + arch, entries)
            mark = "<sparkle:hardwareRequirements>arm64</sparkle:hardwareRequirements>" if arch == "arm64" else ""
            xml = f"""<rss xmlns:sparkle="{p.feeds.SPARKLE[1:-1]}"><channel>
  <item><sparkle:version>118</sparkle:version>{mark}
    <enclosure url="{p.feeds.RELEASES}download/v2.0.1/{dmg}" length="6" sparkle:edSignature="fixture"/>
  </item>
</channel></rss>"""
            receipt = dict(arch=arch, source="a"*40, tag="v2.0.1", run="24", attempt="2", build="118", draft="19",
                           manifest=("f" if conflict and i else "a")*64, artifact_id=package["id"], feed=xml,
                           artifact_digest=package["digest"][7:], assets=assets, verified_at=int(time.time())-12, stage_seconds=2)
            self.c["receipts"][arch] = self.archive(200+i, "cmux-release-receipt-" + arch + "-2",
                                                   {"release-receipt.json": json.dumps(receipt)})
        self.api["actions/runs/24/attempts/2/jobs?per_page=100"] = dict(jobs=self.jobs, total_count=len(self.jobs))

    def read(self, path, output=None):
        if output is None:
            return self.api[path]
        self.downloads.append(path)
        output.write(self.api[path])

    def request(self, method, url, body=None):
        if method == "PATCH":
            self.assertTrue(self.release["draft"])
            self.assertTrue(url.endswith("/releases/19"))
            fields = json.loads(body)
            self.assertTrue(fields.keys() <= {"prerelease", "draft", "make_latest"})
            self.writes.append(fields)
            self.release.update(fields)
            if not self.release["draft"]:
                self.latest.update(self.release)
        return self.release

    def releases(self):
        return [self.release]

    def assets(self, rid):
        self.assertEqual(rid, 19)
        return self.files

    def upload(self, rid, asset):
        self.assertTrue(self.release["draft"])
        self.assertEqual(rid, 19)
        self.assertNotIn(asset.path.name, self.files)
        self.writes.append(asset.path.name)
        self.files[asset.path.name] = dict(state="uploaded", **pin(asset.path.read_bytes()))

    def promote(self, write=True):
        return p.run(self.env, self.c, self, write, self.read)

    def test_fast_path_and_retry(self):
        self.lanes(["arm64", "x86_64", "universal"])
        report = self.promote()
        self.assertCountEqual(self.writes[:3], p.feeds.NAMES)
        self.assertEqual(self.writes[3:], [{"prerelease": False}, {"draft": False, "make_latest": "true"}])
        self.assertEqual(report["reused"], len(p.COMMON)+3)
        self.assertEqual(report["feeds_written"], 3)
        self.assertEqual(report["fallback_packages"], [])
        self.assertTrue(report["under_five_minutes"])
        self.assertEqual(report["upload_bytes"], sum(self.files[n]["size"] for n in p.feeds.NAMES))
        self.assertGreaterEqual(report["verified_to_public_seconds"], 12)
        self.assertTrue(all(path.startswith("actions/artifacts/2") for path in self.downloads))
        self.assertEqual(len(self.downloads), 3)
        data = self.publish.call_args.args[0]
        self.assertEqual(len(p.feeds._downloads(data, "v2.0.1", "118")), 3)
        self.writes.clear()
        self.promote()
        self.assertFalse(self.writes)

    def test_latest_requires_universal_for_sparkle_281(self):
        self.lanes(["arm64", "x86_64"])
        with self.assertRaisesRegex(ValueError, "universal"):
            self.promote()
        self.assertFalse(self.writes)
        self.publish.assert_not_called()
        for arches in (["universal"], ["arm64", "x86_64", "universal"]):
            self.release.update(draft=True, prerelease=True)
            self.latest.update(id=18, tag_name="v2.0.0")
            self.lanes(arches)
            self.promote()
            legacy = self.publish.call_args.args[0]["appcast.xml"]
            self.assertEqual(sparkle_pick(legacy, sparkle_29=False, native_intel=True), "cmux-macos.dmg")

    def test_check_is_read_only_and_fallback_downloads_only_missing_lane(self):
        self.lanes(["arm64", "x86_64", "universal"])
        del self.files[p.DMGS["x86_64"]]
        plan = self.promote(False)
        self.assertIn(p.DMGS["x86_64"], plan["missing"])
        self.assertEqual(plan["fallback_packages"], ["x86_64"])
        self.assertFalse(self.writes)
        self.publish.assert_not_called()
        self.promote()
        self.assertNotIn("actions/artifacts/100/zip", self.downloads)
        self.assertEqual(self.downloads.count("actions/artifacts/101/zip"), 1)
        self.assertEqual(self.writes[0], "cmux-macos-x86_64.dmg")
        self.assertEqual(len(p.feeds._downloads(self.publish.call_args.args[0], "v2.0.1", "118")), 3)

    def test_reviewed_tag_route_requires_its_exact_selector(self):
        workflow = self.api[f"contents/{p.PRODUCER}?ref={self.c['source']}"]
        selector = f"contents/.github/scripts/public_release_tag.py?ref={self.c['source']}"
        workflow["sha"] = "c5108e79e7c02dc3ffaffd01ecab71d702f58d2e"
        self.api[selector] = {"sha": "6209948635e13392515c3290f1cf0aa26fe602ae"}
        self.assertFalse(self.promote(False)["fallback_packages"])
        self.api[selector]["sha"] = "f"*40
        with self.assertRaisesRegex(ValueError, "unreviewed producer"):
            self.promote()
        self.assertFalse(self.writes)
        self.publish.assert_not_called()

    def test_no_mutations_on_conflict_or_tamper(self):
        for obj, key, value in (
            (self.env, "GITHUB_REF", "refs/heads/rc/other"), (self.env, "GITHUB_REF_PROTECTED", "false"),
            (self.c, "build", "117"), (self.c, "compile", True), (self.tag, "sha", "b"*40),
            (self.latest, "tag_name", "v2.0.2"), (self.release, "target_commitish", "main"),
            (self.release, "draft", False), (self.run_data, "head_branch", "topic"),
            (self.run_data, "run_attempt", 3), (self.jobs[0]["steps"][0], "conclusion", "skipped"),
            (self.jobs[0]["steps"][-2], "name", p.RECEIPT_STEP + "arm64"),
            (self.api[f"contents/{p.PRODUCER}?ref={'a'*40}"], "sha", "e"*40),
            (self.files["cmux-macos.dmg"], "digest", "sha256:"+"0"*64),
            (self.api["actions/artifacts/100"], "expired", True), (self.api, "actions/artifacts/200/zip", b"bad"),
        ):
            with self.subTest(key=key), patch.dict(obj, {key: value}), self.assertRaises(ValueError):
                self.promote()
        self.lanes(["arm64", "x86_64", "universal"], conflict=True)
        with self.assertRaises(ValueError):
            self.promote()
        self.assertFalse(self.writes)
        self.publish.assert_not_called()

    def test_asset_changed_while_staging_stays_private(self):
        def race(*args):
            if self.writes:
                self.files[p.DMGS["universal"]]["digest"] = "sha256:" + "b"*64
        self.preflight.side_effect = race
        with self.assertRaisesRegex(ValueError, "conflicting draft"):
            self.promote()
        self.assertCountEqual(self.writes, p.feeds.NAMES)
        self.assertTrue(self.release["draft"])
        self.publish.assert_not_called()

    def test_corrupt_missing_asset_archive_never_reaches_upload(self):
        del self.files["cmux-macos.dmg"]
        self.api["actions/artifacts/100/zip"] = b"corrupt"
        with self.assertRaisesRegex(ValueError, "ZIP"):
            self.promote()
        self.assertFalse(self.writes)

    def test_dispatch_has_no_compilation_inputs_or_automatic_event(self):
        workflow = yaml.safe_load((ROOT / ".github/workflows/publish-prepared-release.yml").read_text())
        events = workflow.get("on", workflow.get(True))
        self.assertEqual(list(events), ["workflow_dispatch"])
        fields = events["workflow_dispatch"]["inputs"]
        self.assertEqual(set(fields), {"mode", "candidate"})
        self.assertEqual(fields["mode"]["default"], "check")
        job = workflow["jobs"]["finalize"]
        self.assertEqual(job["environment"], "release")
        # Only one release VM, on every attempt. Check the resolved matrix label
        # directly as well as the repository's routing tests.
        self.assertEqual(job["runs-on"], "${{ matrix.runner }}")
        self.assertEqual(job["strategy"]["matrix"], {"runner": ["cmux-need-secret"]})
        runner, = job["strategy"]["matrix"]["runner"]
        self.assertIn(runner, KEY_JIT_LABELS)
        self.assertTrue(leads_with_jit(runner))
        self.assertEqual(set(job["env"]), {"CI_READ_POOL_TOKENS"})
        self.assertNotIn("CI_READ_POOL_TOKENS", workflow["env"])
        self.assertEqual(job["steps"][-1]["env"]["GH_TOKEN"], "${{ github.token }}")
        self.assertEqual(job["permissions"], {"actions": "read", "contents": "write"})
        self.assertEqual(job["steps"][0]["with"]["ref"], "${{ github.workflow_sha }}")

    def test_reviewed_tag_bridge_producers_replay_check_and_publish_across_variants(self):
        workflow = self.api[f"contents/{p.PRODUCER}?ref={self.c['source']}"]
        selector = f"contents/.github/scripts/public_release_tag.py?ref={self.c['source']}"
        preparer = f"contents/.github/scripts/public_release_prepare.py?ref={self.c['source']}"
        cases = [
            (sha, p.BLOBS[".github/scripts/public_release_prepare.py"]) for sha in p.TAG_BRIDGE_PRODUCERS
        ] + [
            (sha, p.PREPARE_ZERO_REST) for sha in p.ZERO_REST_PREPARE_PRODUCERS
        ]
        for workflow_sha, prepare_sha in cases:
            workflow["sha"] = workflow_sha
            self.api[selector] = {"sha": p.TAG_BRIDGE_SELECTOR}
            self.api[preparer] = {"sha": prepare_sha}
            for arches in (["universal"], ["arm64", "x86_64", "universal"]):
                with self.subTest(workflow=workflow_sha[:8], arches=arches):
                    self.release.update(draft=True, prerelease=True)
                    self.latest.update(id=18, tag_name="v2.0.0")
                    self.writes.clear()
                    self.publish.reset_mock()
                    self.lanes(arches)
                    check_result = self.promote(False)
                    self.assertFalse(check_result["fallback_packages"])
                    self.assertFalse(self.writes)
                    self.publish.assert_not_called()

                    pub_result = self.promote(True)
                    self.assertFalse(self.release["draft"])
                    self.assertIn("total_seconds", pub_result)
                    self.publish.assert_called_once()
                    # Retrying publish after finalization stays idempotent without mutating GitHub assets.
                    self.writes.clear()
                    self.latest.update(id=self.release["id"], tag_name=self.c["tag"])
                    self.promote(True)
                    self.assertFalse(self.writes)

        # Tampered tag-bridge selector or mismatched prepare script is rejected.
        workflow["sha"] = p.TAG_BRIDGE_PRODUCERS[-1]
        self.api[preparer] = {"sha": p.BLOBS[".github/scripts/public_release_prepare.py"]}
        self.api[selector] = {"sha": "f" * 40}
        with self.assertRaisesRegex(ValueError, "unreviewed producer"):
            self.promote(False)

        workflow["sha"] = p.ZERO_REST_PREPARE_PRODUCERS[-1]
        self.api[selector] = {"sha": p.TAG_BRIDGE_SELECTOR}
        self.api[preparer] = {"sha": p.BLOBS[".github/scripts/public_release_prepare.py"]}
        with self.assertRaisesRegex(ValueError, "unreviewed producer"):
            self.promote(False)

    def test_go_restore_producer_requires_all_four_reviewed_files(self):
        # Independent git ls-tree snapshot. Only release.yml changed from #85365.
        source = "d9bd4e27b6dec56e330138d2b50ab4321372ae3b"
        self.c.update(source=source, tag="v2.0.0")
        self.run_data.update(head_sha=source, head_branch="rc/v2.0.0")
        self.jobs[0]["head_sha"] = source
        blobs = {
            ".github/workflows/release.yml": "d59b80b5d5146328fe7b7f45681529e39c156206",
            ".github/scripts/public_release_prepare.py": "85a290841d6b6a6f84a2893905b17e6bf506f9a9",
            ".github/scripts/public_release_tag.py": "c337460cf7ada749617a33b9848f89e56b760ccc",
            "scripts/cmux-next/appcast-require-arm64.py": "b6bf0af078175b9f1e257ce20780935b4a4e7ebd",
        }
        self.api.update({f"contents/{path}?ref={source}": {"sha": sha} for path, sha in blobs.items()})
        self.assertEqual(p.producer(self.c, self.read), "rc/v2.0.0")
        for path, sha in blobs.items():
            with self.subTest(path=path):
                record = self.api[f"contents/{path}?ref={source}"]
                record["sha"] = "f" * 40
                with self.assertRaisesRegex(ValueError, "unreviewed producer"):
                    p.producer(self.c, self.read)
                record["sha"] = sha

    def test_split_or_thin_only_candidates_are_rejected_without_mutations(self):
        for thin_set in (["arm64", "x86_64"], ["arm64"], ["x86_64"]):
            with self.subTest(variants=thin_set):
                self.lanes(["arm64", "x86_64", "universal"])
                self.c["receipts"] = {k: self.c["receipts"][k] for k in thin_set}
                self.writes.clear()
                self.publish.reset_mock()
                with self.assertRaisesRegex(ValueError, "universal archive"):
                    self.promote(False)
                self.assertFalse(self.writes)
                self.publish.assert_not_called()


if __name__ == "__main__":
    unittest.main()
