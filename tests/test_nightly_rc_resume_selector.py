import argparse
import hashlib
import json
import os
import subprocess
import sys
import tempfile
import unittest
import zipfile
from dataclasses import replace
from pathlib import Path
from unittest import mock

# scripts/rc_resume_selector.py is a product-owned offline planner.
sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts"))
import rc_fetch_prepared as transfer
from rc_resume_selector import STAGES, Candidate, Pin, Receipt, artifact_name, select


def digest(value):
    return hashlib.sha256(value.encode()).hexdigest()


C = Candidate("a" * 40, "rc", "2.0.1", "123", 8765)
ARCHES = ("arm64", "x86_64", "universal")


def fixture(arch, count):
    pins, receipts = {}, {}
    previous = None
    for i, stage in enumerate(STAGES[:count]):
        attempt = (1 if arch != "x86_64" else 2) + (i >= 4)
        key = f"{arch}/{stage}"
        payload = digest(key) if stage not in ("smoke", "publish") else previous.payload
        pin = Pin(attempt, 100 * (ARCHES.index(arch) + 1) + i, digest("zip/" + key), payload)
        pins[stage] = pin
        receipts[stage] = Receipt(
            C,
            arch,
            stage,
            pin,
            previous,
            artifact_name(C, arch, stage, pins),
            valid=True,
            status="accepted" if stage == "notarize" else "success",
            submission="apple-1" if stage == "notarize" else "",
            slices=("arm64", "x86_64") if arch == "universal" or stage == "compile" else (arch,),
            launches=("arm64", "x86_64") if arch == "universal" else (arch,),
        )
        previous = pin
    return pins, receipts


class Replay(unittest.TestCase):
    def pick(self, stage, count, arch="x86_64"):
        return select(C, stage, {arch: fixture(arch, count)})[arch]

    def test_all_resume_points_and_no_rework(self):
        for arch in ARCHES:
            for index, stage in enumerate(STAGES):
                with self.subTest(arch=arch, stage=stage):
                    plan = self.pick(stage, index, arch)
                    self.assertEqual(plan["next"], "publisher-review" if stage == "publish" else stage)
                    self.assertEqual(plan["reuse"], list(STAGES[:index]))
                    self.assertEqual(self.pick(stage, len(STAGES), arch)["next"], "complete")
                    if index:
                        blocked = self.pick(stage, index - 1, arch)
                        self.assertEqual(blocked["next"], "blocked")
                        self.assertIn(f"{arch}/{STAGES[index - 1]}/pin", blocked["error"])

    def test_intel_only_with_good_siblings(self):
        lanes = {a: fixture(a, 3 if a == "x86_64" else 5) for a in ARCHES}
        before = repr(lanes)
        out = select(C, "notarize", lanes)
        self.assertEqual([r["next"] for r in out.values()], ["verified", "notarize", "verified"])
        self.assertEqual(out["x86_64"]["input"], lanes["x86_64"][0]["sign"])
        self.assertEqual(repr(lanes), before)
        self.assertEqual(select(C, "publish", lanes)["arm64"]["next"], "hold")
        self.assertEqual(select(C, "publish", lanes)["x86_64"]["next"], "blocked")

    def test_wrong_identity(self):
        for field, value in {
            "source": "a" * 7 + "b" * 33,
            "tag": "other",
            "version": "2.0.2",
            "build": "124",
            "run": 8766,
        }.items():
            pins, rs = fixture("arm64", 5)
            rs["sign"] = replace(rs["sign"], candidate=replace(C, **{field: value}))
            self.assertIn(
                "arm64/sign/" + field, select(C, "publish", {"arm64": (pins, rs)})["arm64"]["error"]
            )

    def test_exact_keys(self):
        for field, value in {
            "attempt": 9,
            "id": 999,
            "archive": digest("bad"),
            "payload": digest("bad"),
        }.items():
            pins, rs = fixture("x86_64", 5)
            rs["sign"] = replace(rs["sign"], pin=replace(pins["sign"], **{field: value}))
            self.assertIn(
                "x86_64/sign/" + field, select(C, "smoke", {"x86_64": (pins, rs)})["x86_64"]["error"]
            )

    def test_no_skip_on_conflicting_evidence(self):
        for stage, change in [
            ("sign", {"arch": "arm64"}),
            ("compile", {"valid": False}),
            ("sign", {"name": "latest"}),
            ("notarize", {"parent": None}),
            ("notarize", {"submission": ""}),
            ("notarize", {"status": "pending"}),
            ("smoke", {"launches": ("arm64",)}),
            ("smoke", {"status": "failed"}),
        ]:
            pins, rs = fixture("universal", 5)
            rs[stage] = replace(rs[stage], **change)
            self.assertIn(
                "universal/" + stage + "/",
                select(C, "publish", {"universal": (pins, rs)})["universal"]["error"],
            )

    def test_missing_or_unpinned_record(self):
        for which in (0, 1):
            lane = fixture("arm64", 5)
            del lane[which]["sign"]
            self.assertIn("arm64/sign/", select(C, "compile", {"arm64": lane})["arm64"]["error"])

    def test_tested_digest_must_match_dmg(self):
        pins, rs = fixture("x86_64", 5)
        pins["smoke"] = replace(pins["smoke"], payload=digest("other DMG"))
        rs["smoke"] = replace(rs["smoke"], pin=pins["smoke"])
        self.assertIn("smoke/payload", select(C, "publish", {"x86_64": (pins, rs)})["x86_64"]["error"])

    def test_workflow_keys(self):
        _pins, rs = fixture("x86_64", 5)
        self.assertEqual(rs["sign"].name, f"cmux-rc-signed-app-x86_64-{C.source}-rc-2.0.1-123-2")
        self.assertEqual(rs["smoke"].name, f"cmux-nightly-tested-x86_64-{C.source}-2-3")
        self.assertEqual(rs["notarize"].name, f"cmux-nightly-variant-x86_64-{C.source}-2")

    def test_cross_arch_artifact_id(self):
        lanes = {a: fixture(a, 2) for a in ARCHES}
        pins, rs = lanes["x86_64"]
        pins["compile"] = replace(pins["compile"], id=lanes["arm64"][0]["compile"].id)
        rs["compile"] = replace(rs["compile"], pin=pins["compile"])
        result = select(C, "sign", lanes)
        self.assertEqual(result["universal"]["next"], "sign")
        for a in ("arm64", "x86_64"):
            self.assertEqual(result[a]["error"], a + "/compile/duplicate-id")

    def test_signer_attempt_must_bind_notary(self):
        pins, rs = fixture("x86_64", 5)
        pins["notarize"] = replace(pins["notarize"], attempt=3)
        rs["notarize"] = replace(
            rs["notarize"], pin=pins["notarize"], name=artifact_name(C, "x86_64", "notarize", pins)
        )
        self.assertEqual(
            select(C, "smoke", {"x86_64": (pins, rs)})["x86_64"]["error"], "x86_64/notarize/signer-attempt"
        )

    def test_shared_unsigned_archive_requires_preparation(self):
        pin = fixture("arm64", 1)[0]["compile"]
        lanes = {a: fixture(a, 1) for a in ARCHES}
        for pins, records in lanes.values():
            pins["compile"] = pin
            records["compile"] = replace(records["compile"], pin=pin)
        for result in select(C, "compile", lanes).values():
            self.assertEqual(result, {"next": "prepare", "reuse": ["compile"], "input": pin})
        self.assertEqual(select(C, "sign", lanes)["arm64"]["error"], "arm64/prepare/pin")

    def test_unsigned_archive_requires_exact_slices_and_build(self):
        pins, records = fixture("x86_64", 1)
        for update, field in [
            ({"slices": ("arm64",)}, "slices"),
            ({"candidate": replace(C, build="124")}, "build"),
        ]:
            changed = replace(records["compile"], **update)
            result = select(C, "prepare", {"x86_64": (pins, {"compile": changed})})
            self.assertEqual(result["x86_64"]["error"], "x86_64/compile/" + field)

    def test_bad_request(self):
        for stage, lanes in [
            ("auto", {"arm64": fixture("arm64", 1)}),
            ("publish", {}),
            ("sign", {"all": fixture("arm64", 1)}),
        ]:
            with self.assertRaises(ValueError):
                select(C, stage, lanes)


class PreparedTransfer(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name)
        self.zip = self.root / "fixture.zip"
        self.payload = b"unsigned slice"
        with zipfile.ZipFile(self.zip, "w") as archive:
            archive.writestr(transfer.MEMBER, self.payload)
        self.args = argparse.Namespace(run=77, attempt=1, job=78, artifact=79, source="a" * 40,
                                       branch="rc/v2.0.0", arch="arm64", out=self.root / "app.tar.gz",
                                       archive=None, zip_sha256=self.hash_zip(),
                                       tar_sha256=hashlib.sha256(self.payload).hexdigest())
        self.run_record = dict(id=77, run_attempt=1, workflow_id=234270400, path=".github/workflows/nightly.yml",
                               head_sha=self.args.source, head_branch=self.args.branch, status="completed",
                               conclusion="failure", event="push", repository=dict(id=1144115288),
                               head_repository=dict(id=1144115288))
        self.job = dict(id=78, run_id=77, run_attempt=1, head_sha=self.args.source, head_branch=self.args.branch,
                        name="prepare-nightly-variant-primary (arm64)", conclusion="success", status="completed",
                        started_at="2026-12-16T04:30:00Z", completed_at="2026-12-16T04:34:00Z")
        name = "cmux-rc-prepared-app-arm64-aaaaaaa"
        self.artifact = dict(id=79, name=name, expired=False, digest="sha256:" + self.args.zip_sha256,
                             created_at="2026-12-16T04:32:00Z", size_in_bytes=self.zip.stat().st_size,
                             workflow_run=dict(id=77, head_branch=self.args.branch, head_sha=self.args.source,
                                               repository_id=1144115288, head_repository_id=1144115288))
        self.notice = dict(title="nightly-prepared-app", annotation_level="notice",
                           message=f"variant=arm64 artifact={name} sha256={self.args.tar_sha256} publish=true fast=false")
        self.responses = {"actions/runs/77": self.run_record, "actions/jobs/78": self.job,
                          "check-runs/78/annotations?per_page=100": [self.notice], "actions/artifacts/79": self.artifact}
        self.fetches = []

    def hash_zip(self):
        return hashlib.sha256(self.zip.read_bytes()).hexdigest()

    def download(self, path, destination):
        self.fetches.append(path)
        destination.write_bytes(self.zip.read_bytes())

    def recover(self):
        transfer.recover(self.args, self.responses.__getitem__, self.download)

    def enable_cache(self):
        ci = Path(transfer.__file__).parent / "ci"
        with mock.patch.object(sys, "path", [str(ci), *sys.path]):
            import node_product_cache as cache
            import peer_product_source as peer
        self.cache, self.peer = cache, peer
        self.args.lan_cache = True
        self.store = cache.Store(self.root / "cache")
        env = mock.patch.dict("os.environ", RUNNER_NAME="cmux1-glaeda-1",
                              CMUX_NODE_PRODUCT_CACHE_ROOT=str(self.store.root),
                              CMUX_NODE_PRODUCT_CACHE_MAX_BYTES="536870912")
        env.start()
        self.addCleanup(env.stop)

    def test_prepared_zip_seeds_and_reuses_same_mac_before_lan(self):
        self.enable_cache()
        self.args.archive = self.zip
        self.recover()
        self.args.archive = None
        self.args.out = self.root / "second.tar.gz"
        with mock.patch.object(self.peer, "lan_helper", side_effect=AssertionError("local hit expected")):
            self.recover()
        self.assertEqual(self.fetches, [])
        self.assertEqual(self.args.out.read_bytes(), self.payload)

    def test_prepared_zip_peer_hit_and_corrupt_peer_fallback(self):
        self.enable_cache()

        def peer_fetch(identity, destination, helper, *, timeout):
            self.assertEqual((identity.producer_run_id, identity.producer_run_attempt, identity.source_revision,
                              identity.artifact_id, identity.archive_digest),
                             (77, 1, self.args.source, 79, self.args.zip_sha256))
            self.assertLessEqual(timeout, 90)
            destination.mkdir()
            (destination / self.cache.ARCHIVE_NAME).write_bytes(data)
            return {"hit": True}

        with mock.patch.object(self.peer, "lan_helper", return_value=Path("/trusted")), \
                mock.patch.object(self.peer, "lan_fetch_exact", side_effect=peer_fetch) as fetch:
            data = self.zip.read_bytes()
            self.recover()
            self.assertEqual(self.fetches, [])
            self.assertEqual(self.args.out.read_bytes(), self.payload)
            self.args.out = self.root / "again.tar.gz"
            data = b"!" * len(data)
            with mock.patch.object(self.cache, "materialize_nightly", return_value=False):
                self.recover()
            self.assertEqual(fetch.call_count, 2)
            self.assertEqual(self.fetches, ["actions/artifacts/79/zip"])
            self.assertEqual(self.args.out.read_bytes(), self.payload)

    def test_cache_follows_authorization_and_cannot_replace_the_inner_pin(self):
        self.enable_cache()
        with mock.patch.object(self.peer, "lan_helper", side_effect=AssertionError("metadata first")):
            for key, value in (("attempt", 2), ("arch", "x86_64"), ("source", "b"*40),
                               ("run", 42), ("zip_sha256", "b"*64)):
                with self.subTest(key=key), mock.patch.object(self.args, key, value), self.assertRaises(ValueError):
                    with mock.patch.dict(self.responses, {"actions/runs/42": self.run_record}):
                        self.recover()
        self.args.archive = self.zip
        self.args.tar_sha256 = "c"*64
        self.notice["message"] = self.notice["message"].replace(hashlib.sha256(self.payload).hexdigest(),
                                                               self.args.tar_sha256)
        with self.assertRaisesRegex(ValueError, "payload: SHA-256 mismatch"):
            self.recover()
        self.assertFalse(self.args.out.exists())
        self.assertFalse(list(self.store.root.glob("objects/*/*")))

    def test_signer_consumes_only_the_authorized_producer_zip(self):
        import yaml
        self.enable_cache()
        self.args.archive = self.zip
        self.recover()
        root = Path(transfer.__file__).resolve().parents[1]
        jobs = yaml.safe_load((root / ".github/workflows/nightly.yml").read_text())["jobs"]
        prepare = jobs["prepare-nightly-variant-primary"]
        step = next(s for s in prepare["steps"] if s.get("id") == "rc-pin")
        signer = jobs["build-sign-notarize-nightly"]
        download = next(s for s in signer["steps"] if s.get("id") == "prepared-app-parallel")
        self.assertIn("needs.prepare-nightly-variant-primary.outputs[matrix.variant]", download["env"]["RC_PREPARED_PIN"])
        for arch in ("arm64", "x86_64", "universal"):
            output = prepare["outputs"][arch]
            self.assertIn(f"steps.{step['id']}.outputs.{arch}", output)
        self.assertIn("upload-prepared-app-for-signing.outputs.artifact-digest", step["env"]["ZIP_DIGEST"])
        self.assertIn("upload-prepared-app-for-signing.outputs.artifact-id", step["env"]["ZIP_ID"])

        env = dict(os.environ, GITHUB_RUN_ID="77", GITHUB_RUN_ATTEMPT="1", GITHUB_SHA=self.args.source,
                   GITHUB_REPOSITORY=transfer.REPO, GITHUB_REF="refs/heads/rc/v2.0.0", GITHUB_REF_PROTECTED="true",
                   GITHUB_EVENT_NAME="push", GITHUB_JOB="build-sign-notarize-nightly", NIGHTLY_VARIANT="arm64",
                   PREPARED_APP_ARTIFACT=self.artifact["name"], TRACK="rc", NIGHTLY_FAST_BUILD="false",
                   ZIP_ID="79", ZIP_DIGEST=self.args.zip_sha256, GITHUB_OUTPUT=str(self.root / "outputs"))
        (self.root / "prepared-app-handoff").mkdir()
        (self.root / "prepared-app-handoff" / transfer.MEMBER).write_bytes(self.payload)
        control = self.root / ".nightly-signing-control" / "scripts"
        (control / "ci").mkdir(parents=True)
        for name in ("rc_fetch_prepared.py", "rc_prepared_probe.py"):
            (control / name).write_bytes((root / "scripts" / name).read_bytes())
        for name in ("node_product_cache.py", "peer_product_source.py", "ci_process_tree.py"):
            (control / "ci" / name).symlink_to(root / "scripts" / "ci" / name)
        (control / "ci" / "download-run-artifact.py").write_text("raise SystemExit(17)")
        subprocess.run(["bash", "-e", "-c", step["run"]], env=env, cwd=self.root, check=True)
        key, stamp = (self.root / "outputs").read_text().strip().split("=")
        self.assertEqual(key, "arm64")
        pin = stamp
        # The exact workflow command must fall back on a miss without reaching GitHub in this test.
        script = download["run"]
        fake = self.root / "gh"
        fake.write_text("#!/bin/sh\nexit 1\n")
        fake.chmod(0o700)
        env.update(PATH=str(self.root) + os.pathsep + env["PATH"], GITHUB_RUN_ATTEMPT="2", RC_PREPARED_PIN=pin)
        def probe(**changes):
            return subprocess.run(["bash", "-e", "-c", script], cwd=self.root, env={**env, **changes}).returncode
        self.assertEqual(probe(), 17)
        fake.write_text('#!/bin/sh\ncase "$*" in *attempts/1/jobs*) cat jobs.json;; *) cat artifact.json;; esac\n')
        (self.root / "artifact.json").write_text(json.dumps(self.artifact))
        (self.root / "jobs.json").write_text(json.dumps({"total_count": 1, "jobs": [self.job]}))
        for changes in [dict(GITHUB_RUN_ID="88"), dict(GITHUB_SHA="b"*40), dict(NIGHTLY_VARIANT="x86_64"),
                        dict(GITHUB_REF_PROTECTED="false"), dict(TRACK="nightly"), dict(GITHUB_EVENT_NAME="pull_request"),
                        dict(RC_PREPARED_PIN=pin.replace(",1,", ",3,")), dict(RC_PREPARED_PIN=""), dict(RUNNER_NAME="untrusted")]:
            with self.subTest(changes=changes):
                self.assertEqual(probe(**changes), 17)
                self.assertFalse((self.root / "prepared-app" / transfer.MEMBER).exists())
        for changes in ({"run_attempt": 2}, {"head_sha": "f"*40}, {"conclusion": "failure"}, {}):
            (self.root / "jobs.json").write_text(json.dumps({"total_count": 1, "jobs": [{**self.job, **changes}]}))
            if changes:
                self.assertEqual(probe(), 17)
        (self.root / "artifact.json").write_text(json.dumps({**self.artifact, "expired": True}))
        self.assertEqual(probe(), 17)
        (self.root / "artifact.json").write_text(json.dumps(self.artifact))
        self.assertEqual(probe(), 0)
        self.assertEqual((self.root / "prepared-app" / transfer.MEMBER).read_bytes(), self.payload)

    def test_recovers_only_pinned_archive_from_successful_producer_of_failed_run(self):
        self.recover()
        self.assertEqual(self.fetches, ["actions/artifacts/79/zip"])
        self.assertEqual(self.args.out.read_bytes(), self.payload)
        with self.assertRaises(FileExistsError):
            self.recover()
        self.assertEqual(self.args.out.read_bytes(), self.payload)

    def test_mixed_identity_or_expired_record_stops_before_download(self):
        for obj, key, value in [(self.job, "run_attempt", 2), (self.run_record, "run_attempt", 2),
                                (self.job, "conclusion", "failure"), (self.run_record, "head_sha", "b" * 40),
                                (self.artifact["workflow_run"], "head_sha", "b" * 40),
                                (self.artifact, "expired", True), (self.artifact, "id", 80),
                                (self.artifact, "created_at", "2026-12-16T04:01:00Z"),
                                (self.job, "name", "prepare-nightly-variant-primary (x86_64)"),
                                (self.notice, "message", "invalid")]:
            with self.subTest(key=key), mock.patch.dict(obj, {key: value}), self.assertRaises(ValueError):
                self.recover()
        self.assertFalse(self.fetches)

    def test_corrupt_or_extra_bytes_never_produce_a_candidate(self):
        self.args.archive = self.zip
        with zipfile.ZipFile(self.zip, "w") as archive:
            archive.writestr(transfer.MEMBER, b"modified slice")
        for mode in ("zip", "payload", "extra"):
            if mode == "extra":
                with zipfile.ZipFile(self.zip, "a") as archive:
                    archive.writestr("extra", b"unexpected")
            if mode != "zip":
                self.args.zip_sha256 = self.hash_zip()
                self.artifact.update(digest="sha256:" + self.args.zip_sha256, size_in_bytes=self.zip.stat().st_size)
            message = {"zip": "archive: SHA-256", "payload": "payload: SHA-256", "extra": "archive: expected"}
            with self.subTest(mode=mode), self.assertRaisesRegex(ValueError, message[mode]):
                self.recover()
            self.assertFalse(self.args.out.exists())
        self.assertFalse(self.fetches)

    def test_partial_transfer_leaves_no_output_and_no_temp_zip(self):
        def interrupted(path, destination):
            destination.write_bytes(b"partial")
            raise ValueError("transfer timeout")
        with self.assertRaisesRegex(ValueError, "transfer timeout"):
            transfer.recover(self.args, self.responses.__getitem__, interrupted)
        self.assertEqual(list(self.root.iterdir()), [self.zip])

    def test_new_attempt_during_transfer_discards_bytes(self):
        def fetch(path, destination):
            self.download(path, destination)
            self.run_record["run_attempt"] += 1
        with self.assertRaises(ValueError):
            transfer.recover(self.args, self.responses.__getitem__, fetch)
        self.assertFalse(self.args.out.exists())

    def test_denied_transfer_does_not_echo_provider_url_or_retry(self):
        failure = subprocess.CompletedProcess([], 1, stderr=b'Get "provider-location": Forbidden')
        with mock.patch.object(subprocess, "run", return_value=failure) as run:
            with self.assertRaisesRegex(ValueError, "^transfer actions/artifacts/79/zip: access forbidden$"):
                transfer.download("actions/artifacts/79/zip", self.root / "transfer")
            self.assertEqual(run.call_count, 1)
            self.assertEqual(run.call_args.kwargs["timeout"], 180)

    def test_lookup_quota_failure_stops_before_transfer(self):
        failure = subprocess.CompletedProcess([], 1, stderr=b"rate limit exceeded (HTTP 403)")
        with mock.patch.object(subprocess, "run", return_value=failure) as run:
            with self.assertRaisesRegex(ValueError, "lookup actions/runs/77: HTTP 403"):
                transfer.recover(self.args)
            self.assertEqual(run.call_count, 1)
            self.assertEqual(run.call_args.kwargs["timeout"], 20)
        self.assertFalse(self.args.out.exists())

    def test_transfer_timeout_is_distinct_from_lookup_failure(self):
        with mock.patch.object(subprocess, "run", side_effect=subprocess.TimeoutExpired("gh", 1)):
            for phase, dest in [("lookup", None), ("transfer", self.root / "temp")]:
                with self.assertRaisesRegex(ValueError, phase + ".*timeout"):
                    transfer.request("actions/artifacts/79", dest)


if __name__ == "__main__":
    unittest.main()
