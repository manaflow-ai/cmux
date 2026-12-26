#!/usr/bin/env python3
"""Check the Nightly LAN seed and replay a proposed RC handoff offline."""
import hashlib
import io
import json
import os
import re
import subprocess
import sys
import tempfile
import unittest
import zipfile
from pathlib import Path
from unittest import mock

from functools import lru_cache

import yaml

_YAML_SAFE_LOADER = getattr(yaml, "CSafeLoader", yaml.SafeLoader)
ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts/ci"))
import nightly_sign_admit as admit
import node_product_cache as cache
import peer_product_source as peer


@lru_cache(maxsize=1)
def _nightly_workflow() -> dict:
    return yaml.load((ROOT / ".github/workflows/nightly.yml").read_text(), Loader=_YAML_SAFE_LOADER)


class NightlyDirectLanSeedOrder(unittest.TestCase):
    def test_both_build_producers_seed_before_remote_upload(self):
        workflow = _nightly_workflow()
        for job in ("nightly-next-prebuild", "nightly-next-build"):
            with self.subTest(job=job):
                steps = workflow["jobs"][job]["steps"]
                seed = next(step for step in steps if step.get("name") == "Seed the direct LAN handoff")
                pack = next(step for step in steps if step.get("id") == "prebuild-pack")
                upload = next(step for step in steps if step.get("id") == "up_app")
                retry = next(step for step in steps if step.get("id") == "up_app_retry")
                self.assertLess(steps.index(pack), steps.index(seed))
                release = next(step for step in steps if step.get("id") == "release-prebuild-tree")
                self.assertLess(steps.index(seed), steps.index(release))
                self.assertLess(steps.index(release), steps.index(upload))
                self.assertEqual(upload["with"]["path"], "prebuilt-app-handoff/")
                self.assertLess(steps.index(upload), steps.index(retry))
                self.assertIn("steps.prebuild-pack.outcome == 'success'", seed["if"])
                self.assertIn("!env.LEFT_SLOT", seed["if"])
                self.assertTrue(seed["continue-on-error"])
                self.assertEqual(seed["env"]["ARTIFACT_ID"], "1")
                for name in ("EXPECTED_SHA256", "ARTIFACT_PROVIDER_DIGEST"):
                    self.assertEqual(seed["env"][name], "${{ steps.prebuild-pack.outputs.sha256 }}")
                self.assertNotIn("steps.up_app", str(seed))
                self.assertIn("steps.up_app.outcome == 'failure'", retry["if"])
                self.assertEqual(upload["with"], retry["with"])
                self.assertIn("steps.prebuild-pack.outcome == 'success'", release["if"])
                self.assertIn("!env.LEFT_SLOT", release["if"])
                self.assertTrue(release["continue-on-error"])

    def test_prebuild_releases_only_its_own_tree_before_upload(self):
        jobs = _nightly_workflow()["jobs"]
        for job in ("nightly-next-build", "nightly-next-prebuild"):
            with self.subTest(job=job), tempfile.TemporaryDirectory() as tmp:
                steps = jobs[job]["steps"]
                checkout = next(s["with"] for s in steps
                                if s.get("name") == "Checkout publication tooling at the workflow commit")
                release = next(s for s in steps if s.get("id") == "release-prebuild-tree")
                root = Path(tmp)
                tooling = root / checkout["path"]
                tooling.mkdir()
                self.assertEqual(checkout["sparse-checkout"], "scripts")
                (tooling / "scripts").symlink_to(ROOT / "scripts")
                env = {"HOME": tmp, "PATH": os.environ["PATH"], "GITHUB_JOB": job,
                       "PUBLISH_TOOLING": jobs[job]["env"]["PUBLISH_TOOLING"].replace("${{ github.workspace }}", tmp)}
                lease = root / "Library/Caches/cmux-nightly-next/one-job/build.lease"
                lease.parent.mkdir(parents=True)
                # A late release after another worker has taken the tree must leave its lease intact.
                for owner, tracking in (("producer", "producer"), ("next", "producer"), ("", "")):
                    original = json.dumps({"tracking": owner})
                    lease.write_text(original)
                    subprocess.run(["bash", "-e", "-c", release["run"]], cwd=root, check=True, timeout=10,
                                   env={**env, "RUNNER_TRACKING_ID": tracking})
                    self.assertEqual(lease.read_text(), "" if owner == "producer" else original)


# Offline proposal only. No workflow input, runner selector or live helper invocation.
PRIMARY = "prepare-nightly-variant-primary"
POOL = "fixture-owned-nonsigning-mac"  # Deliberately no real runner label.
BRANCH = "rc/v2.0.0"
REPO = "manaflow-ai/cmux"
SOURCE = "a" * 40
RUN = {"id": 43, "head_branch": BRANCH, "head_sha": SOURCE, "repository_id": 1144115288,
       "head_repository_id": 1144115288}
# Each slice has a different producing job and durable upload in the same run.
PINS = {"arm64": (19, 21), "x86_64": (22, 23), "universal": (24, 25)}
STEPS = ROOT / "scripts/ci/nightly-steps"


def canary_projection(jobs, *, requested=False, repository=REPO, event="workflow_dispatch",
                      branch=BRANCH, protected=True, track="rc", attempt=1):
    """Return the proposed primary stage, or None to leave the entire graph alone."""
    if not (requested is True and protected is True and repository == REPO and event == "workflow_dispatch"
            and track == "rc" and re.fullmatch(r"rc/v[0-9]+\.[0-9]+\.[0-9]+", branch) and attempt == 1):
        return None
    return {**jobs[PRIMARY], "runs-on": POOL}


class RcMacStagingReplay(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.jobs = yaml.safe_load((ROOT / ".github/workflows/nightly.yml").read_text())["jobs"]

    def test_disabled_unless_explicit_protected_rc(self):
        self.assertIsNone(canary_projection(self.jobs))
        for change in (dict(requested="false"), dict(protected=False), dict(repository="fork/cmux"),
                       dict(event="push"), dict(event="schedule"), dict(branch="nightly-next"),
                       dict(branch="rc-dry/v2.0.0"), dict(track="nightly"), dict(attempt=2)):
            with self.subTest(change=change):
                self.assertIsNone(canary_projection(self.jobs, **{"requested": True, **change}))

    def test_one_unsigned_build_same_preparation_no_signer(self):
        build = self.jobs["build-nightly-app"]
        self.assertNotIn("strategy", build)
        self.assertEqual(sum(s.get("name") == "Build nightly app (Release)" for s in build["steps"]), 1)
        stage = canary_projection(self.jobs, requested=True)
        self.assertEqual(stage["runs-on"], POOL)
        original = self.jobs[PRIMARY]
        self.assertIn("cmux-need-xl", original["runs-on"])
        self.assertEqual({**stage, "runs-on": original["runs-on"]}, original)
        self.assertEqual(stage["permissions"], {"actions": "read", "contents": "read"})
        self.assertNotIn("environment", stage)
        self.assertNotRegex(json.dumps(stage), r"secrets[.\[]|mac-trusted-signing|xcodebuild")
        self.assertTrue({"build-nightly-app", "build-nightly-ghostty-cli-helper", "build-nightly-remote-daemon",
                         "resolve-nightly-cmux-tui-client"} <= set(stage["needs"]))
        fallback = self.jobs["prepare-nightly-variant"]["steps"]
        self.assertEqual(fallback[0]["id"], "reuse")
        self.assertEqual(stage["steps"][1:], fallback[1:])
        scripts = [s["run"].split("/")[-1] for s in stage["steps"]
                   if s.get("run", "").startswith("bash scripts/ci/nightly-steps/prepare-")]
        self.assertEqual(scripts, [f"prepare-{name}.sh" for name in (
            "restore-unsigned-products", "inject-ghostty-cli-helper", "inject-ghostty-licenses",
            "require-cmux-tui-client", "thin-bundle", "verify-libintl-source",
            "verify-binary-architectures", "package-app", "record-app-digest")])
        upload, retry = stage["steps"][-2:]
        self.assertEqual(upload["with"]["path"], "prepared-app-handoff/" + admit.TARBALL)
        self.assertEqual({**upload["with"], "overwrite": True}, retry["with"])

    def unsigned_archive(self, root):
        # One synthetic build per run. The real build currently has no raw SHA output.
        app = root / "build-universal/Build/Products/Release/cmux.app"
        app.mkdir(parents=True)
        (app / "fixture").write_text("universal")
        subprocess.run(["bash", STEPS / "app-archive-unsigned.sh"], env=dict(PATH="/usr/bin:/bin",
                       RUNNER_TEMP=str(root)), cwd=root, check=True, timeout=10)
        archive = root / "cmux-nightly-unsigned.tar.gz"
        digest = hashlib.sha256(archive.read_bytes()).hexdigest()
        # Pre-upload convention used by the direct prebuild seed. These are never admission pins.
        identity = cache.Identity(REPO, 1, digest, digest, hashlib.sha256(b"rc-unsigned").hexdigest(),
                                  SOURCE, RUN["id"], 1)
        store = cache.Store(root / "unsigned-store")
        self.assertEqual(cache.seed_nightly(store, identity, archive)["status"], "seeded")
        return store, identity

    def prepare(self, root, variant, unsigned):
        store, identity = unsigned
        inputs = root / "nightly-inputs/app"
        self.assertTrue(cache.materialize_nightly(store, identity, inputs))
        archive = inputs / "cmux-nightly-unsigned.tar.gz"
        (inputs / cache.ARCHIVE_NAME).rename(archive)
        self.assertEqual(hashlib.sha256(archive.read_bytes()).hexdigest(), identity.archive_digest)
        subprocess.run(["bash", STEPS / "prepare-restore-unsigned-products.sh"], cwd=root, check=True,
                       env=dict(PATH="/usr/bin:/bin", RUNNER_OS="macOS"), timeout=10)
        # Synthetic post-compile contents. The graph test above covers the Mac-only steps.
        app = root / "build-universal/Build/Products/Release/cmux.app"
        self.assertEqual((app / "fixture").read_text(), "universal")
        host = app / "Contents/Resources/bin/cmux-mobile-host"
        host.parent.mkdir(parents=True)
        host.write_text("fixture " + variant)
        host.chmod(0o755)
        name = f"cmux-rc-prepared-app-{variant}-{SOURCE[:7]}"
        env = dict(PATH="/usr/bin:/bin", CHANNEL_RELEASE_TAG="rc", NIGHTLY_VARIANT=variant,
                   PREPARED_APP_ARTIFACT=name, NIGHTLY_SHOULD_PUBLISH="false", NIGHTLY_FAST_BUILD="false")
        for step in ("prepare-package-app.sh", "prepare-record-app-digest.sh"):
            output = subprocess.check_output(["bash", STEPS / step], cwd=root, env=env, timeout=10, text=True)
        title, message = output.strip().removeprefix("::notice title=").split("::")
        note = {"title": title, "annotation_level": "notice", "message": message}
        tarball = root / "prepared-app-handoff" / admit.TARBALL
        buf = io.BytesIO()
        with zipfile.ZipFile(buf, "w") as z:
            z.writestr(admit.TARBALL, tarball.read_bytes())
        blob = buf.getvalue()
        job_id, artifact_id = PINS[variant]
        job = {"id": job_id, "run_id": RUN["id"], "run_attempt": 1, "head_sha": SOURCE, "head_branch": BRANCH,
               "name": f"{PRIMARY} ({variant})", "labels": [POOL], "status": "completed", "conclusion": "success",
               "started_at": "2026-01-01T00:00:00Z", "completed_at": "2026-01-01T00:02:00Z"}
        artifact = {"name": name, "id": artifact_id, "expired": False, "workflow_run": RUN.copy(),
                    "created_at": "2026-01-01T00:01:00Z",
                    "digest": "sha256:" + hashlib.sha256(blob).hexdigest(), "size_in_bytes": len(blob)}
        return tarball, job, note, artifact, blob

    def verify(self, variant, job, note, artifact, tarball, upload_digest):
        # Model independently pinned run, job and upload outputs. Peers supply bytes only.
        job_id, artifact_id = PINS[variant]
        expected = {"id": job_id, "run_id": RUN["id"], "run_attempt": 1, "head_branch": BRANCH,
                    "head_sha": SOURCE, "name": f"{PRIMARY} ({variant})", "status": "completed", "conclusion": "success"}
        if any(job.get(key) != value for key, value in expected.items()):
            raise admit.Refused("wrong producer")
        admit.check_runner_pool(job, frozenset({POOL}))
        gh = mock.Mock()
        gh.pages.side_effect = [[note], [artifact]]
        name, digest, publish, _ = admit.producer_digest(gh, REPO, job, variant, "rc")
        self.assertFalse(publish)
        self.assertTrue(note["message"].endswith(" publish=false fast=false"))
        self.assertEqual(name, f"cmux-rc-prepared-app-{variant}-{SOURCE[:7]}")
        found = admit.find_artifact(gh, REPO, RUN, name)
        if (found["id"] != artifact_id or found["workflow_run"] != RUN or found["digest"] != upload_digest
                or not job["started_at"] <= found["created_at"] <= job["completed_at"]
                or not 0 < found["size_in_bytes"] <= 2 << 30
                or not re.fullmatch(r"sha256:[0-9a-f]{64}", upload_digest)):
            raise admit.Refused("wrong upload")
        if hashlib.sha256(tarball.read_bytes()).hexdigest() != digest:
            raise admit.Refused("wrong prepared archive")
        return cache.Identity(REPO, found["id"], found["digest"][7:], digest,
                              hashlib.sha256(("rc-canary/" + variant).encode()).hexdigest(), SOURCE, RUN["id"], 1)

    def test_reject_wrong_producer_or_artifact_before_transport(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            tar, job, note, artifact, _ = self.prepare(root / "arm64", "arm64", self.unsigned_archive(root))
            pin = artifact["digest"]
            for change in (dict(run_attempt=2), dict(run_id=42), dict(head_sha="b" * 40), dict(id=1),
                           dict(head_branch="nightly-next"), dict(labels=["mac-trusted-signing"]),
                           dict(conclusion="failure"), dict(name=f"{PRIMARY} (x86_64)")):
                with self.subTest(change=change), self.assertRaises(admit.Refused):
                    self.verify("arm64", {**job, **change}, note, artifact, tar, pin)
            for change in (dict(expired=True), dict(id=2), dict(digest="sha256:" + "d" * 64),
                           dict(workflow_run={**RUN, "head_sha": "b" * 40}), dict(size_in_bytes=0),
                           dict(created_at="2025-12-31T23:59:59Z"), dict(workflow_run={**RUN, "repository_id": 1})):
                with self.subTest(change=change), self.assertRaises(admit.Refused):
                    self.verify("arm64", job, note, {**artifact, **change}, tar, pin)
            with self.assertRaises(admit.Refused):
                self.verify("arm64", job, {**note, "message": "invalid"}, artifact, tar, pin)
            tar.write_bytes(b"wrong bytes")
            with self.assertRaises(admit.Refused):
                self.verify("arm64", job, note, artifact, tar, pin)

    def test_untrusted_or_unsupported_helper_is_unavailable(self):
        with tempfile.TemporaryDirectory() as tmp:
            helper = Path(tmp) / "helper"
            helper.touch(mode=0o755)
            self.assertIsNone(peer.lan_helper({"RUNNER_NAME": "fixture-glaeda-1"}, helper))
            self.assertIsNone(peer.lan_helper({"RUNNER_NAME": "linux"}, helper))

    def test_first_delivery_or_verified_durable_fallback(self):
        with tempfile.TemporaryDirectory() as tmp:
            unsigned = self.unsigned_archive(Path(tmp))
            for variant in PINS:
                root = Path(tmp) / variant
                tar, job, note, artifact, blob = self.prepare(root, variant, unsigned)
                identity = self.verify(variant, job, note, artifact, tar, "sha256:" + hashlib.sha256(blob).hexdigest())
                store = cache.Store(root / "producer")
                self.assertEqual(cache.seed_nightly(store, identity, tar)["status"], "seeded")
                obj = store.entry(identity.key()) / cache.OBJECT_NAME
                for mode in ("local", "lan", "miss", "corrupt", "timeout", "unavailable", "bad-zip", "bad-member"):
                    with self.subTest(variant=variant, mode=mode):
                        self.receive(mode, root / mode, identity, store, obj, artifact, blob)

    def receive(self, mode, dest, identity, store, obj, artifact, blob):
        def exchange(argv, *, timeout, env, **kwargs):
            self.assertEqual(argv[:3], [str(peer.LAN_FETCH_HELPER), "product", identity.archive_digest])
            self.assertEqual(timeout, 30)
            self.assertEqual(set(env), {"HOME", "PATH", "LANG"})
            if mode == "timeout":
                raise subprocess.TimeoutExpired(argv, timeout)
            if mode not in ("lan", "corrupt"):
                return subprocess.CompletedProcess(argv, 3, "")
            Path(argv[3]).write_bytes(obj.read_bytes() if mode == "lan" else b"corrupt")
            return subprocess.CompletedProcess(argv, 0, "")

        # Only the helper's availability and wire exchange are simulated. Never contact a peer.
        local = store if mode == "local" else None
        helper = None if mode == "unavailable" else peer.LAN_FETCH_HELPER
        with mock.patch.object(peer, "lan_helper", return_value=helper) as lookup, \
                mock.patch.object(peer, "run_bounded", side_effect=exchange) as wire:
            hit = cache.materialize_nightly(local, identity, dest)
            if not hit and (trusted := peer.lan_helper()):
                hit = peer.lan_fetch_exact(identity, dest, trusted, timeout=30)["hit"]
            self.assertEqual(lookup.call_count, int(mode != "local"))
            self.assertEqual(wire.call_count, int(mode not in ("local", "unavailable")))
            self.assertEqual(hit, mode in ("local", "lan"))
        payload = dest / cache.ARCHIVE_NAME
        if not hit:
            gh = mock.Mock()
            gh.blob_url.return_value = "https://fixture.invalid/archive"
            data = blob + b"corrupt" if mode == "bad-zip" else blob
            with mock.patch.object(admit.deadline_http, "stream", return_value=io.BytesIO(data)):
                if mode in ("bad-zip", "bad-member"):
                    with self.assertRaises(admit.Refused):
                        admit.fetch_tarball(gh, artifact, "0" * 64 if mode == "bad-member" else identity.archive_digest,
                                            payload)
                    self.assertFalse(payload.exists())
                    return
                admit.fetch_tarball(gh, artifact, identity.archive_digest, payload)
        self.assertEqual(hashlib.sha256(payload.read_bytes()).hexdigest(), identity.archive_digest)


if __name__ == "__main__":
    unittest.main()
