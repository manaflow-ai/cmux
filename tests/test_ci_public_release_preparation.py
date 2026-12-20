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

_YAML_SAFE_LOADER = getattr(yaml, "CSafeLoader", yaml.SafeLoader)


def _safe_load_yaml(stream):
    return yaml.load(stream, Loader=_YAML_SAFE_LOADER)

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
        return self.select(self.env, self.event, self.read, self.zips.__getitem__)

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
                patch.object(sys, "stdout", io.StringIO()) as buf:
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
        jobs = _safe_load_yaml((ROOT / ".github/workflows/release.yml").read_text())["jobs"]
        for name in ("generate-ios-screenshots", "resolve-release-ghostty-cli-helper", "build-ghostty-cli-helper", "resolve-release-cmux-tui-client"):
            self.assertIn("pick-sign-runner", jobs[name]["needs"])
            self.assertIn("needs.pick-sign-runner.outputs.tag_route == 'build'", jobs[name]["if"])
        self.assertEqual(jobs["pick-sign-runner"]["permissions"], {"actions": "read", "contents": "read"})
        self.assertIn("needs.pick-sign-runner.outputs.tag_route == 'build'", jobs["publish-release"]["if"])



class TagPreparedReuseBridge(unittest.TestCase):
    """Deterministic replay tests for full/partial prepared candidate reuse on version tag push."""

    def setUp(self):
        import public_release_tag as router
        self.router = router
        self.sha = "a" * 40
        self.tag = "v2.0.1"
        self.ref = "refs/tags/" + self.tag
        self.env = dict(
            GITHUB_REPOSITORY=prep.REPO,
            GITHUB_EVENT_NAME="push",
            GITHUB_REF=self.ref,
            GITHUB_REF_PROTECTED="true",
            GITHUB_SHA=self.sha,
            GITHUB_WORKFLOW_SHA=self.sha,
            GITHUB_WORKFLOW_REF=f"{prep.REPO}/.github/workflows/release.yml@{self.ref}",
        )
        self.event = dict(
            ref=self.ref,
            before="0" * 40,
            after="b" * 40,
            created=True,
            deleted=False,
            forced=False,
            repository=dict(id=1144115288),
        )
        self.manifest = "c" * 64
        self.run = dict(
            id=23,
            run_attempt=2,
            event="workflow_dispatch",
            workflow_id=227907677,
            path=".github/workflows/release.yml",
            head_branch="rc/v2.0.1-latest",
            head_sha=self.sha,
            head_repository=dict(id=1144115288),
            display_title="Prepare public v2.0.1 draft 19 all",
        )
        self.runs = [self.run]
        self.jobs = []
        self.artifacts = []
        self.zips = {}
        self.draft_assets = []
        self.dmg_bytes = {}
        for idx, arch in enumerate(("arm64", "x86_64", "universal")):
            dmg_name = router.DMG_FOR_ARCH[arch]
            dmg_raw = f"signed-notarized-{arch}-dmg".encode("utf-8")
            self.dmg_bytes[arch] = dmg_raw
            dmg_fp = dict(size=len(dmg_raw), digest="sha256:" + hashlib.sha256(dmg_raw).hexdigest())
            self.draft_assets.append(dict(name=dmg_name, state="uploaded", size=dmg_fp["size"], digest=dmg_fp["digest"]))

            # Package artifact ZIP (cmux-release-variant-<arch>)
            pkg_buf = io.BytesIO()
            with zipfile.ZipFile(pkg_buf, "w") as z:
                z.writestr(dmg_name, dmg_raw)
                z.writestr(f"appcast-{arch}.xml", f"<rss><channel><item>{arch}</item></channel></rss>")
            pkg_raw = pkg_buf.getvalue()
            pkg_id = 300 + idx
            pkg_digest = "sha256:" + hashlib.sha256(pkg_raw).hexdigest()
            self.zips[pkg_id] = pkg_raw
            self.artifacts.append(dict(id=pkg_id, name="cmux-release-variant-" + arch, expired=False,
                                       digest=pkg_digest, size_in_bytes=len(pkg_raw)))

            # Receipt artifact ZIP (cmux-release-receipt-<arch>-<attempt>)
            rec = dict(
                run="23",
                attempt="2",
                source=self.sha,
                tag=self.tag,
                draft="19",
                build="118",
                arch=arch,
                manifest=self.manifest,
                artifact_id=str(pkg_id),
                artifact_digest=pkg_digest,
                assets={dmg_name: dmg_fp},
            )
            rec_buf = io.BytesIO()
            with zipfile.ZipFile(rec_buf, "w") as z:
                z.writestr("release-receipt.json", json.dumps(rec))
            rec_raw = rec_buf.getvalue()
            rec_id = 200 + idx
            rec_digest = "sha256:" + hashlib.sha256(rec_raw).hexdigest()
            self.zips[rec_id] = rec_raw
            self.artifacts.append(dict(id=rec_id, name=f"cmux-release-receipt-{arch}-2", expired=False,
                                       digest=rec_digest, size_in_bytes=len(rec_raw)))
            self.jobs.append(dict(
                run_id=23,
                run_attempt=2,
                head_sha=self.sha,
                conclusion="success",
                steps=[dict(name="Retain the prepared public release receipt for " + arch, conclusion="success")],
            ))

        self.draft = dict(id=19, draft=True, tag_name=self.tag, target_commitish=self.sha, assets=self.draft_assets)
        self.latest = dict(
            draft=False,
            prerelease=False,
            assets=[
                dict(name=n, state="uploaded", size=len(n), digest="sha256:" + hashlib.sha256(n.encode()).hexdigest())
                for n in router.FEEDS
            ],
        )
        self.sha_at_tag = self.sha

    def read(self, path):
        if path == "git/ref/tags/" + self.tag:
            return dict(ref=self.ref, object=dict(type="tag", sha=self.event["after"]))
        if path == "commits/" + self.ref:
            return dict(sha=self.sha_at_tag)
        if path.startswith("actions/workflows/227907677/runs?"):
            return dict(total_count=len(self.runs), workflow_runs=self.runs)
        if path == "releases/19":
            return self.draft
        if path == "actions/runs/23/attempts/2/jobs?per_page=100":
            return dict(total_count=len(self.jobs), jobs=self.jobs)
        if path == "actions/runs/23/artifacts?per_page=100":
            return dict(total_count=len(self.artifacts), artifacts=self.artifacts)
        if path == "releases/latest":
            return self.latest
        raise AssertionError("unexpected read: " + path)

    def test_full_prepared_hit_routes_straight_to_publish_only(self):
        plan = self.router.plan_tag_reuse(self.env, self.event, self.read, self.zips.__getitem__)
        self.assertEqual(plan["route"], "prepared")
        self.assertEqual(plan["prepared_variants"], ["arm64", "x86_64", "universal"])
        self.assertEqual(plan["missing_variants"], [])
        self.assertEqual(plan["candidate"]["draft"], "19")
        self.assertEqual(plan["candidate"]["build"], "118")
        self.assertEqual(set(plan["candidate"]["receipts"]), {"arm64", "x86_64", "universal"})

    def test_partial_hit_arm_ready_intel_missing_builds_missing_only_and_restores_verified_arm(self):
        # Simulate ARM64 + universal ready while Intel (x86_64) failed -> build x86_64 only.
        self.jobs[1]["conclusion"] = "failure"
        plan = self.router.plan_tag_reuse(self.env, self.event, self.read, self.zips.__getitem__)
        self.assertEqual(plan["route"], "partial")
        self.assertEqual(plan["prepared_variants"], ["arm64", "universal"])
        self.assertEqual(plan["missing_variants"], ["x86_64"])
        self.assertEqual(set(plan["packages"]), {"arm64", "universal"})

        # Simulate ARM64-only prepared (Intel and universal missing) -> build x86_64 and universal only.
        self.jobs[2]["conclusion"] = "failure"
        plan_arm_only = self.router.plan_tag_reuse(self.env, self.event, self.read, self.zips.__getitem__)
        self.assertEqual(plan_arm_only["route"], "partial")
        self.assertEqual(plan_arm_only["prepared_variants"], ["arm64"])
        self.assertEqual(plan_arm_only["missing_variants"], ["x86_64", "universal"])

        # Replay restore_prepared_variants on verified ARM64 package ZIP.
        with tempfile.TemporaryDirectory() as tmp:
            dest = Path(tmp) / "release-stage"
            restored = self.router.restore_prepared_variants(plan_arm_only, dest, download=self.zips.__getitem__)
            self.assertEqual(restored, ["arm64"])
            self.assertEqual((dest / "cmux-macos-arm64.dmg").read_bytes(), self.dmg_bytes["arm64"])

            # Tampered DMG inside package ZIP is refused.
            bad_plan = json.loads(json.dumps(plan_arm_only))
            bad_plan["packages"]["arm64"]["assets"]["cmux-macos-arm64.dmg"]["digest"] = "sha256:" + "0" * 64
            with self.assertRaisesRegex(ValueError, "digest mismatch"):
                self.router.restore_prepared_variants(bad_plan, Path(tmp) / "bad", download=self.zips.__getitem__)

    def test_version_tag_or_commit_or_draft_mismatch_refuses_reuse(self):
        # Draft targeting wrong commit SHA -> refused.
        with patch.dict(self.draft, target_commitish="f" * 40), self.assertRaisesRegex(ValueError, "draft"):
            self.router.plan_tag_reuse(self.env, self.event, self.read, self.zips.__getitem__)

        # Draft targeting wrong version tag -> refused.
        with patch.dict(self.draft, tag_name="v2.0.0"), self.assertRaisesRegex(ValueError, "draft"):
            self.router.plan_tag_reuse(self.env, self.event, self.read, self.zips.__getitem__)

        # Published (non-draft) release -> refused.
        with patch.dict(self.draft, draft=False), self.assertRaisesRegex(ValueError, "draft"):
            self.router.plan_tag_reuse(self.env, self.event, self.read, self.zips.__getitem__)

        # Tampered DMG digest on pinned draft -> refused.
        with patch.dict(self.draft_assets[0], digest="sha256:" + "0" * 64), self.assertRaisesRegex(ValueError, "draft asset digest mismatch"):
            self.router.plan_tag_reuse(self.env, self.event, self.read, self.zips.__getitem__)

        # Tag pointing to a different commit SHA -> refused.
        self.sha_at_tag = "e" * 40
        with self.assertRaisesRegex(ValueError, "tag moved"):
            self.router.plan_tag_reuse(self.env, self.event, self.read, self.zips.__getitem__)
        self.sha_at_tag = self.sha

        # Preparation exists only for a different version tag -> no prepared reuse (falls back cleanly to build).
        with patch.dict(self.run, display_title="Prepare public v2.0.0 draft 19 all"):
            plan = self.router.plan_tag_reuse(self.env, self.event, self.read, self.zips.__getitem__)
        self.assertEqual(plan["route"], "build")
        self.assertEqual(plan["prepared_variants"], [])
        self.assertEqual(plan["missing_variants"], ["arm64", "x86_64", "universal"])

    def test_reuse_bridge_cli_and_release_workflow_wiring(self):
        with tempfile.TemporaryDirectory() as tmp:
            files = {k: str(Path(tmp) / k) for k in ("GITHUB_EVENT_PATH", "GITHUB_OUTPUT", "GITHUB_STEP_SUMMARY")}
            Path(files["GITHUB_EVENT_PATH"]).write_text(json.dumps(self.event))
            self.jobs[1]["conclusion"] = "failure"
            with patch.dict(os.environ, {**self.env, **files}),                     patch.object(sys, "argv", ["tag", "--reuse-bridge"]),                     patch.object(self.router, "get", side_effect=self.read),                     patch.object(self.router, "receipt_zip", side_effect=self.zips.__getitem__):
                self.router.main()
            out = dict(line.split("=", 1) for line in Path(files["GITHUB_OUTPUT"]).read_text().splitlines())
            self.assertEqual(out["route"], "build")
            self.assertEqual(out["reuse_mode"], "partial")
            self.assertEqual(out["prepared_variants"], "arm64 universal")
            self.assertEqual(out["missing_variants"], "x86_64")
            parsed = json.loads(out["prepared_plan"])
            self.assertEqual(parsed["route"], "partial")

        jobs = _safe_load_yaml((ROOT / ".github/workflows/release.yml").read_text())["jobs"]
        tag_route = next(s for s in jobs["pick-sign-runner"]["steps"] if s.get("id") == "tag-route")
        self.assertIn("--reuse-bridge", tag_route["run"])
        self.assertEqual(jobs["resolve-variants"]["needs"], "pick-sign-runner")
        self.assertIn("needs.pick-sign-runner.outputs.tag_route == 'build'", jobs["resolve-variants"]["if"])

    def test_release_workflow_prunes_ios_screenshots_on_dispatch_gates_ghostty_and_allows_partial_draft(self):
        jobs = _safe_load_yaml((ROOT / ".github/workflows/release.yml").read_text())["jobs"]
        ios_if = jobs["generate-ios-screenshots"]["if"]
        self.assertIn("github.event_name == 'push'", ios_if)
        self.assertIn("startsWith(github.ref, 'refs/tags/v')", ios_if)
        self.assertNotIn("github.event_name != 'push'", ios_if)

        guard_step = next(
            s for s in jobs["build-sign-notarize"]["steps"] if s.get("id") == "guard_release_assets"
        )
        guard_env = guard_step.get("env") or {}
        self.assertEqual(guard_env.get("REUSE_MODE"), "${{ needs.pick-sign-runner.outputs.reuse_mode }}")
        self.assertEqual(guard_env.get("PREPARED_PLAN"), "${{ needs.pick-sign-runner.outputs.prepared_plan }}")
        self.assertIn("plan.missing_variants.includes(variant)", guard_step["with"]["script"])
        resolve_step = next(s for s in jobs["resolve-variants"]["steps"] if s.get("id") == "resolve")
        self.assertEqual(resolve_step["env"]["REUSE_MODE"], "${{ needs.pick-sign-runner.outputs.reuse_mode }}")
        self.assertIn("--restore-plan", "\n".join(s.get("run", "") for s in jobs["publish-release"]["steps"]))


def _eval_gha_run_name(template: str, *, event_name: str, inputs: dict[str, str], workflow_name: str) -> str:
    """Evaluate a GitHub Actions run-name expression supporting (), &&, ||, ==, format(), and context lookups."""
    expr = template.strip()
    if not (expr.startswith("${{") and expr.endswith("}}")):
        return expr or workflow_name
    src = expr[3:-2].strip()
    pos = 0

    def skip_ws() -> None:
        nonlocal pos
        while pos < len(src) and src[pos].isspace():
            pos += 1

    def parse_or():
        nonlocal pos
        val = parse_and()
        while True:
            skip_ws()
            if src.startswith("||", pos):
                pos += 2
                rhs = parse_and()
                val = val if val else rhs
            else:
                return val

    def parse_and():
        nonlocal pos
        val = parse_eq()
        while True:
            skip_ws()
            if src.startswith("&&", pos):
                pos += 2
                rhs = parse_eq()
                val = rhs if val else val
            else:
                return val

    def parse_eq():
        nonlocal pos
        val = parse_atom()
        skip_ws()
        if src.startswith("==", pos):
            pos += 2
            rhs = parse_atom()
            return val == rhs
        if src.startswith("!=", pos):
            pos += 2
            rhs = parse_atom()
            return val != rhs
        return val

    def parse_atom():
        nonlocal pos
        skip_ws()
        if src[pos] == "(":
            pos += 1
            val = parse_or()
            skip_ws()
            assert src[pos] == ")", f"missing ) at {pos}: {src[pos:]}"
            pos += 1
            return val
        if src[pos] == "'":
            pos += 1
            out = []
            while pos < len(src):
                if src[pos] == "'":
                    if pos + 1 < len(src) and src[pos + 1] == "'":
                        out.append("'")
                        pos += 2
                        continue
                    pos += 1
                    return "".join(out)
                out.append(src[pos])
                pos += 1
            raise AssertionError("unterminated string literal")
        start = pos
        while pos < len(src) and (src[pos].isalnum() or src[pos] in "._-"):
            pos += 1
        ident = src[start:pos]
        skip_ws()
        if pos < len(src) and src[pos] == "(":
            pos += 1
            args = []
            skip_ws()
            if src[pos] != ")":
                while True:
                    args.append(parse_or())
                    skip_ws()
                    if src[pos] == ",":
                        pos += 1
                        continue
                    break
            assert src[pos] == ")", f"missing ) for {ident}(...) at {pos}"
            pos += 1
            assert ident == "format", f"unsupported function {ident}"
            fmt = str(args[0])
            for idx, arg in enumerate(args[1:]):
                fmt = fmt.replace("{" + str(idx) + "}", str(arg))
            return fmt
        if ident == "github.event_name":
            return event_name
        if ident.startswith("inputs."):
            return inputs.get(ident.removeprefix("inputs."), "")
        raise AssertionError(f"unsupported identifier {ident}")

    rendered = str(parse_or())
    skip_ws()
    assert pos == len(src), f"unparsed tail: {src[pos:]}"
    return rendered or workflow_name


class ReleaseRunNameTests(unittest.TestCase):
    def _render(self, *, event_name: str, inputs: dict[str, str]) -> str:
        doc = _safe_load_yaml((ROOT / ".github/workflows/release.yml").read_text())
        return _eval_gha_run_name(
            doc["run-name"],
            event_name=event_name,
            inputs=inputs,
            workflow_name=doc["name"],
        )

    def test_prepare_tag_without_draft_renders_unpublished_prepare_only(self) -> None:
        title = self._render(
            event_name="workflow_dispatch",
            inputs={"prepare_tag": "v2.0.0", "prepare_draft_id": "", "variants": "all"},
        )
        self.assertEqual(title, "Prepare ONLY (unpublished) v2.0.0 (all)")

    def test_prepare_tag_with_draft_renders_unpublished_prepare_only_and_matches_tag_router(self) -> None:
        import public_release_tag as router

        title = self._render(
            event_name="workflow_dispatch",
            inputs={"prepare_tag": "v2.0.0", "prepare_draft_id": "19", "variants": "universal"},
        )
        self.assertEqual(title, "Prepare ONLY (unpublished) v2.0.0 draft 19 (universal)")
        self.assertTrue(router._is_staged_title(title, "v2.0.0"))
        self.assertEqual(router._match_prepared_title(router.TITLE, title), ("v2.0.0", "19", "universal"))
        self.assertEqual(router._match_prepared_title(router.TITLE_ANY, title), ("v2.0.0", "19", "universal"))

        # Legacy prepared titles remain accepted for already-staged drafts.
        legacy = "Prepare public v2.0.0 draft 19 all"
        self.assertTrue(router._is_staged_title(legacy, "v2.0.0"))
        self.assertEqual(router._match_prepared_title(router.TITLE, legacy), ("v2.0.0", "19", "all"))

        # Non-draft preparation titles must NOT match as staged drafts.
        no_draft = self._render(
            event_name="workflow_dispatch",
            inputs={"prepare_tag": "v2.0.0", "prepare_draft_id": "", "variants": "all"},
        )
        self.assertFalse(router._is_staged_title(no_draft, "v2.0.0"))
        self.assertIsNone(router._match_prepared_title(router.TITLE, no_draft))

    def test_plain_workflow_dispatch_renders_unpublished_dry_run(self) -> None:
        title = self._render(
            event_name="workflow_dispatch",
            inputs={"prepare_tag": "", "prepare_draft_id": "", "variants": "arm64"},
        )
        self.assertEqual(title, "Prepare ONLY (unpublished) dry-run (arm64)")

    def test_tag_push_still_renders_release_macos_app(self) -> None:
        title = self._render(event_name="push", inputs={})
        self.assertEqual(title, "Release macOS app")


class ReleasePostNotarizeOverlapTests(unittest.TestCase):
    def test_sentry_dsym_upload_starts_in_background_and_joins_after_sparkle_and_upload(self) -> None:
        doc = _safe_load_yaml((ROOT / ".github/workflows/release.yml").read_text())
        steps = doc["jobs"]["build-sign-notarize"]["steps"]
        names = [step.get("name", "") for step in steps]

        notarize_idx = names.index("Notarize app")
        sentry_start_idx = names.index("Upload dSYMs to Sentry")
        syspolicy_idx = names.index("Gate distribution with syspolicy_check")
        appcast_idx = names.index("Generate Sparkle appcast")
        upload_idx = names.index("Upload signed variant bundle")
        sentry_finish_idx = names.index("Finish uploading dSYMs to Sentry")
        cleanup_idx = names.index("Cleanup keychain")

        self.assertLess(notarize_idx, sentry_start_idx)
        self.assertLess(sentry_start_idx, syspolicy_idx)
        self.assertLess(syspolicy_idx, appcast_idx)
        self.assertLess(appcast_idx, upload_idx)
        self.assertLess(upload_idx, sentry_finish_idx)
        self.assertLess(sentry_finish_idx, cleanup_idx)

        start_step = steps[sentry_start_idx]
        self.assertIn("background_build.py start", start_step["run"])
        self.assertIn("./scripts/upload-sentry-dsyms.sh", start_step["run"])
        self.assertIn("sentry-dsyms", start_step["run"])

        finish_step = steps[sentry_finish_idx]
        self.assertTrue(finish_step.get("continue-on-error"))
        self.assertIn("background_build.py join", finish_step["run"])
        self.assertIn("sentry-dsyms", finish_step["run"])

        cleanup_step = steps[cleanup_idx]
        self.assertIn("background_build.py stop", cleanup_step["run"])
        self.assertIn("sentry-dsyms", cleanup_step["run"])


if __name__ == "__main__":
    unittest.main()


class ReleaseWarmDerivedDataAndCacheTests(unittest.TestCase):
    def test_build_app_release_wires_persistent_slot_and_compilation_cache_with_retry(self) -> None:
        doc = _safe_load_yaml((ROOT / ".github/workflows/release.yml").read_text())
        steps = doc["jobs"]["build-sign-notarize"]["steps"]
        build_step = next(step for step in steps if step.get("name") == "Build app (Release)")
        script = build_step["run"]
        self.assertIn("CMUX_DERIVED_DATA_SLOT", script)
        self.assertIn("scripts/ci/apfs_clone.py", script)
        self.assertIn("scripts/ci/fleet-compilation-cache.sh", script)
        self.assertIn("CMUX_FLEET_CAS_DERIVED_DATA", script)
        self.assertIn('COMPILATION_CACHE_ENABLE_CACHING="$caching"', script)
        self.assertIn("run_build YES", script)
        self.assertIn("run_build NO", script)
        self.assertIn("name '*.app' -exec rm -rf", script)


class ZeroRestAndAppTokenRouting(unittest.TestCase):
    """Deterministic proof: tag checks make 0 REST calls, App tokens precede github.token."""

    def setUp(self):
        import public_release_tag as router
        self.router = router
        self.sha = "a" * 40
        self.tag = "v2.0.1"
        self.ref = "refs/tags/" + self.tag
        self.env = dict(
            GITHUB_REPOSITORY=prep.REPO,
            GITHUB_EVENT_NAME="push",
            GITHUB_REF=self.ref,
            GITHUB_REF_PROTECTED="true",
            GITHUB_SHA=self.sha,
            GITHUB_WORKFLOW_SHA=self.sha,
            GITHUB_WORKFLOW_REF=f"{prep.REPO}/.github/workflows/release.yml@{self.ref}",
        )
        self.event = dict(
            ref=self.ref,
            before="0" * 40,
            after="b" * 40,
            created=True,
            deleted=False,
            forced=False,
            repository=dict(id=1144115288),
        )

    def test_tag_ref_verification_makes_zero_rest_calls(self):
        rest_calls = []

        def read_no_tag_rest(path):
            rest_calls.append(path)
            if path.startswith(("git/ref/", "git/matching-refs/", "commits/")):
                self.fail(f"unexpected REST call for tag verification: {path}")
            if path.startswith("actions/workflows/227907677/runs?"):
                return {"workflow_runs": [], "total_count": 0}
            self.fail(f"unexpected path: {path}")

        # Annotated tag: direct ref matches event["after"], peeled ref matches commit SHA.
        annotated = {self.ref: self.event["after"], f"{self.ref}^{{}}": self.sha}
        plan = self.router.plan_tag_reuse(
            self.env, self.event, read=read_no_tag_rest, ls_remote=lambda tag: annotated
        )
        self.assertEqual(plan["route"], "build")
        self.assertFalse(any(p.startswith(("git/", "commits/")) for p in rest_calls))

        # Lightweight tag: direct ref equals both event["after"] and commit SHA.
        lightweight_event = {**self.event, "after": self.sha}
        self.assertIsNone(
            self.router.select(
                self.env, lightweight_event, read=read_no_tag_rest, ls_remote=lambda tag: {self.ref: self.sha}
            )
        )

        # Moved or missing tag fails closed without any REST call.
        for bad_refs in ({}, {self.ref: "c" * 40}, {self.ref: self.event["after"], f"{self.ref}^{{}}": "c" * 40}):
            with self.subTest(bad_refs=bad_refs), self.assertRaisesRegex(ValueError, "tag moved"):
                self.router.plan_tag_reuse(
                    self.env, self.event, read=read_no_tag_rest, ls_remote=lambda tag: bad_refs
                )

    def test_ls_remote_tag_parses_direct_and_peeled_refs(self):
        fake_out = f"{self.event['after']}\t{self.ref}\n{self.sha}\t{self.ref}^{{}}\n"
        with patch.object(self.router.subprocess, "check_output", return_value=fake_out) as check_output:
            parsed = self.router.ls_remote_tag(self.tag)
        self.assertEqual(parsed, {self.ref: self.event["after"], f"{self.ref}^{{}}": self.sha})
        cmd = check_output.call_args.args[0]
        self.assertEqual(cmd[:2], ["git", "ls-remote"])
        self.assertIn(f"refs/tags/{self.tag}", cmd)
        self.assertIn(f"refs/tags/{self.tag}^{{}}", cmd)

    def test_public_release_tag_prefers_app_token_over_github_token(self):
        import subprocess
        seen_tokens = []

        def fake_check_output(cmd, env=None, timeout=None):
            seen_tokens.append((env or {}).get("GH_TOKEN"))
            return b'{"ok": true}'

        with patch.dict(os.environ, {"GH_APP_TOKEN": "app-tok", "GH_TOKEN": "job-tok"}),                 patch.object(self.router.subprocess, "check_output", side_effect=fake_check_output):
            self.assertEqual(self.router.get("releases/latest"), {"ok": True})
            self.assertEqual(self.router.receipt_zip(42), b'{"ok": true}')
        self.assertEqual(seen_tokens, ["app-tok", "app-tok"])

        # Fallback to GH_TOKEN only when the App token call fails (e.g. draft 404 or rate limit).
        seen_tokens.clear()

        def fail_app_then_succeed(cmd, env=None, timeout=None):
            tok = (env or {}).get("GH_TOKEN")
            seen_tokens.append(tok)
            if tok == "app-tok":
                raise subprocess.CalledProcessError(1, cmd)
            return b'{"draft": true}'

        with patch.dict(os.environ, {"GH_APP_TOKEN": "app-tok", "GH_TOKEN": "job-tok"}),                 patch.object(self.router.subprocess, "check_output", side_effect=fail_app_then_succeed):
            self.assertEqual(self.router.get("releases/19"), {"draft": True})
        self.assertEqual(seen_tokens, ["app-tok", "job-tok"])

    def test_release_and_stable_next_workflows_use_app_tokens_and_stay_under_size_limit(self):
        release_path = ROOT / ".github/workflows/release.yml"
        stable_path = ROOT / ".github/workflows/stable-next.yml"
        for wf in (release_path, stable_path):
            self.assertLess(wf.stat().st_size, 512_000 - 4_000, f"{wf.name} exceeds safe workflow size headroom")

        release = _safe_load_yaml(release_path.read_text(encoding="utf-8"))["jobs"]

        # build-ghostty-cli-helper stays secretless/environmentless (test_ci_release_sdk_lane.sh)
        self.assertNotIn("environment", release["build-ghostty-cli-helper"])

        # resolve-release-cmux-tui-client: write-capable CI pool tokens (1 & 2 only) + spares
        resolve_steps = release["resolve-release-cmux-tui-client"]["steps"]
        pool_step = next(s for s in resolve_steps if "ci_pool_tokens.py" in s.get("run", ""))
        self.assertIn("CI_POOL_TOKEN_1", pool_step["env"]["CI_POOL_TOKENS"])
        self.assertIn("CI_POOL_TOKEN_2", pool_step["env"]["CI_POOL_TOKENS"])
        self.assertNotIn("CI_POOL_TOKEN_3", pool_step["env"]["CI_POOL_TOKENS"])
        resolve_step = next(s for s in resolve_steps if s.get("id") == "resolve")
        self.assertIn("env.CI_POOL_GH_TOKEN || github.token", resolve_step["env"]["GH_TOKEN"])
        self.assertIn("env.CI_POOL_GH_TOKEN_SPARES", resolve_step["env"]["GH_TOKEN_SPARES"])

        # pick-sign-runner: CI pool token for tag-route + signing_runner snapshot
        pick_steps = release["pick-sign-runner"]["steps"]
        self.assertTrue(any("ci_pool_tokens.py" in s.get("run", "") for s in pick_steps))
        tag_route = next(s for s in pick_steps if s.get("id") == "tag-route")
        self.assertIn("env.CI_POOL_GH_TOKEN", tag_route["env"]["GH_APP_TOKEN"])
        pick_step = next(s for s in pick_steps if s.get("id") == "pick")
        self.assertIn("env.CI_POOL_GH_TOKEN || github.token", pick_step["env"]["SNAPSHOT_TOKEN"])

        # build-sign-notarize (& blacksmith twin via anchor): App token minted after claim,
        # wired into gh_app_token.sh and Guard immutable release assets, and refreshed after notarization.
        for job_name in ("build-sign-notarize", "build-sign-notarize-blacksmith"):
            steps = release[job_name]["steps"]
            claim_idx = next(i for i, s in enumerate(steps) if s.get("name") == "Claim the signing slot")
            mint_idx = next(i for i, s in enumerate(steps) if s.get("id") == "release-app-token")
            guard_idx = next(i for i, s in enumerate(steps) if s.get("id") == "guard_release_assets")
            refresh_idx = next(i for i, s in enumerate(steps) if s.get("id") == "release-app-token-post")
            appcast_idx = next(i for i, s in enumerate(steps) if s.get("name") == "Generate Sparkle appcast")
            self.assertLess(claim_idx, mint_idx)
            self.assertLess(mint_idx, guard_idx)
            self.assertLess(refresh_idx, appcast_idx)
            self.assertIn("steps.release-app-token.outputs.token || github.token",
                          steps[guard_idx]["with"]["github-token"])
            install_steps = [s for s in steps if "gh_app_token.sh --install" in s.get("run", "")]
            self.assertEqual(len(install_steps), 2)
            refresh_wrapper = next(
                s for s in steps if s.get("name") == "Update this job's gh wrapper with the refreshed release App token"
            )
            self.assertIn('if [ -x "$dir/bin/gh" ]; then', refresh_wrapper["run"])
            record_step = next(s for s in steps if s.get("name") == "Record the prepared public release and stage only to the pinned draft")
            self.assertIn("steps.release-app-token-post.outputs.token", record_step["env"]["GH_APP_TOKEN"])

        # publish-release: App token minted + gh_app_token.sh + GH_APP_TOKEN passed to upload/finalize/restore
        pub_steps = release["publish-release"]["steps"]
        pub_mint = next(s for s in pub_steps if s.get("id") == "publish-app-token")
        self.assertEqual(pub_mint["with"]["permission-contents"], "write")
        self.assertEqual(pub_mint["with"]["permission-actions"], "read")
        self.assertTrue(any("gh_app_token.sh --install" in s.get("run", "") for s in pub_steps))
        for name in ("Restore verified prepared variant bundles", "Upload release asset", "Publish verified release"):
            step = next(s for s in pub_steps if s.get("name") == name)
            self.assertIn("steps.publish-app-token.outputs.token", step["env"]["GH_APP_TOKEN"])

        # stable-next.yml: tick, plan, slack-*, report all route through CI pool tokens
        stable = _safe_load_yaml(stable_path.read_text(encoding="utf-8"))["jobs"]
        tick_pool = next(s for s in stable["tick"]["steps"] if "ci_pool_tokens.py" in s.get("run", ""))
        self.assertIn("CI_POOL_TOKEN_1", tick_pool["env"]["CI_POOL_TOKENS"])
        self.assertIn("CI_POOL_TOKEN_2", tick_pool["env"]["CI_POOL_TOKENS"])
        self.assertNotIn("CI_POOL_TOKEN_3", tick_pool["env"]["CI_POOL_TOKENS"])
        tick_dispatch = next(s for s in stable["tick"]["steps"] if s.get("name") == "Dispatch tonight's stable run")
        self.assertIn("env.CI_POOL_GH_TOKEN || github.token", tick_dispatch["env"]["GH_TOKEN"])

        plan_resume = next(s for s in stable["plan"]["steps"] if s.get("id") == "resume")
        self.assertIn("env.CI_POOL_GH_TOKEN || github.token", plan_resume["env"]["GH_TOKEN"])
        self.assertTrue(any("ci_pool_tokens.py" in s.get("run", "") for s in stable["plan"]["steps"]))

        for job_name in ("slack-crash-class", "slack-sign", "slack-smoke-27", "slack-smoke-26", "report"):
            steps = stable[job_name]["steps"]
            self.assertTrue(any("ci_pool_tokens.py" in s.get("run", "") for s in steps), job_name)
            slack_step = next(s for s in steps if "stable_next_slack.py" in s.get("run", ""))
            self.assertIn("env.CI_POOL_GH_TOKEN || github.token", slack_step["env"]["GITHUB_TOKEN"], job_name)


class ReleaseWebBundleCacheTests(unittest.TestCase):
    def test_release_checks_shared_r2_and_local_web_bundle_cache_before_building(self) -> None:
        doc = _safe_load_yaml((ROOT / ".github/workflows/release.yml").read_text())
        steps = doc["jobs"]["build-sign-notarize"]["steps"]
        names = [step.get("name", "") for step in steps]
        key_idx = names.index("Source key of the cmux-next web bundles")
        r2_idx = names.index("Restore the published web bundles from R2")
        provide_idx = names.index("Provide the cmux-next web bundles")
        self.assertLess(key_idx, r2_idx)
        self.assertLess(r2_idx, provide_idx)
        r2_step = steps[r2_idx]
        self.assertEqual(r2_step["uses"], "./.github/actions/cache-restore-r2")
        self.assertEqual(r2_step["with"]["backend"], "r2")
        self.assertIn("cmux-next-web-bundles-v1-", r2_step["with"]["key"])
        provide_run = steps[provide_idx]["run"]
        self.assertIn("build-web-bundles.sh --from web-bundles-out", provide_run)
        self.assertIn("CMUX_WEB_BUNDLE_CACHE_DIR", provide_run)
        self.assertIn("build-web-bundles.sh --force --out-root", provide_run)


class ReleaseRestorePinnedGoTests(unittest.TestCase):
    def test_release_restores_pinned_go_from_toolchain_cache_before_setup_go(self) -> None:
        doc = _safe_load_yaml((ROOT / ".github/workflows/release.yml").read_text())
        steps = doc["jobs"]["build-sign-notarize"]["steps"]
        names = [step.get("name", "") for step in steps]
        restore_idx = names.index("Restore pinned Go from the CI cache bucket")
        setup_idx = names.index("Set up Go for bundled daemons")
        self.assertLess(restore_idx, setup_idx)
        restore_step = steps[restore_idx]
        self.assertTrue(restore_step.get("continue-on-error"))
        self.assertEqual((restore_step.get("env") or {}).get("TOOLCHAIN_R2_ALL"), "1")
        self.assertIn("toolchain-r2.sh", restore_step["run"])
        self.assertIn("daemon/remote/go.mod", restore_step["run"])


if __name__ == "__main__":
    unittest.main()
