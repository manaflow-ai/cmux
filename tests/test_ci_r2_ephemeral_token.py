#!/usr/bin/env python3
"""scripts/ci/r2-ephemeral-token.py: the token it asks Cloudflare for is scoped to one bucket and expires."""
from __future__ import annotations

import datetime as dt
import importlib.util
import os
import subprocess
import tempfile
import threading
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/ci/r2-ephemeral-token.py"
spec = importlib.util.spec_from_file_location("r2_ephemeral_token", SCRIPT)
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)

ACCT = "0" * 32


class TokenRequestTest(unittest.TestCase):
    def test_one_bucket_and_an_expiry(self) -> None:
        now = dt.datetime(2026, 11, 29, 4, 0, 0, 123, tzinfo=dt.timezone.utc)
        body = mod.token_request(acct=ACCT, bucket="cmux-fleet-artifacts", name="n", group_ids=["w", "r"],
                                 now=now, ttl_minutes=90)
        self.assertEqual(body["expires_on"], "2026-11-29T05:30:00Z")
        (policy,) = body["policies"]
        self.assertEqual(policy["resources"], {f"com.cloudflare.edge.r2.bucket.{ACCT}_default_cmux-fleet-artifacts": "*"})
        self.assertEqual([g["id"] for g in policy["permission_groups"]], ["w", "r"])

    def test_refuses_a_long_or_unbounded_ttl_and_bad_buckets(self) -> None:
        now = dt.datetime.now(dt.timezone.utc)
        for ttl in (0, 4, 361, 100000):
            with self.assertRaises(RuntimeError):
                mod.token_request(acct=ACCT, bucket="b-ok", name="n", group_ids=["w"], now=now, ttl_minutes=ttl)
        for bucket in ("", "*", "a/b", "UPPER"):
            with self.assertRaises(RuntimeError):
                mod.token_request(acct=ACCT, bucket=bucket, name="n", group_ids=["w"], now=now, ttl_minutes=60)

    def test_s3_secret_is_sha256_of_the_value(self) -> None:
        self.assertEqual(mod.s3_secret("abc"), "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")

    def test_revoke_without_an_id_is_a_no_op(self) -> None:
        env = {k: v for k, v in os.environ.items() if not k.startswith("CLOUDFLARE_")}
        r = subprocess.run(["python3", str(SCRIPT), "revoke", "--id", ""], capture_output=True, text=True, env=env, stdin=subprocess.DEVNULL)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)

    def test_mint_refuses_outside_actions_env_without_printing_a_token(self) -> None:
        env = {k: v for k, v in os.environ.items() if not k.startswith(("CLOUDFLARE_", "GITHUB_"))}
        r = subprocess.run(["python3", str(SCRIPT), "mint", "--bucket", "b-ok", "--name", "n"],
                           capture_output=True, text=True, env=env, stdin=subprocess.DEVNULL)
        self.assertEqual(r.returncode, 1)
        self.assertIn("::error", r.stdout)


class PublishPresignedTest(unittest.TestCase):
    """vm-image-qcow2-publish.sh's presign() reads R2_PRESIGNED_URLS when set and fails on a missing entry."""

    def run_presign(self, urls: str, args: str) -> subprocess.CompletedProcess:
        src = (ROOT / "scripts/ci/vm-image-qcow2-publish.sh").read_text()
        start = src.index("presign() {")
        end = src.index("\n}\n", start) + 3
        script = src[start:end] + f'prefix=p R2_PRESIGNED_URLS={urls!r}\npresign {args}\n'
        return subprocess.run(["bash", "-c", script], capture_output=True, text=True, stdin=subprocess.DEVNULL)

    def test_lookup(self) -> None:
        r = self.run_presign('{"rootfs.tar.zst GET":"https://x/y"}', "rootfs.tar.zst GET")
        self.assertEqual((r.returncode, r.stdout.strip()), (0, "https://x/y"))
        self.assertNotEqual(self.run_presign('{"a PUT":"u"}', "b PUT").returncode, 0)


class TemporaryCredentialsTest(unittest.TestCase):
    """billing-e2e's token cannot mint API tokens (403 [9109]); the fallback asks R2 for temporary credentials."""

    def test_one_bucket_object_read_write_and_a_bounded_ttl(self) -> None:
        body = mod.temp_request(bucket="cmux-fleet-artifacts", parent="a" * 32, ttl_minutes=90)
        self.assertEqual(body, {"bucket": "cmux-fleet-artifacts", "parentAccessKeyId": "a" * 32,
                                "permission": "object-read-write", "ttlSeconds": 5400})

    def test_refuses_bad_ttl_bucket_or_parent(self) -> None:
        for kwargs in ({"ttl_minutes": 4}, {"ttl_minutes": 361}, {"bucket": "*"}, {"parent": ""}, {"parent": "x" * 32}):
            args = {"bucket": "cmux-fleet-artifacts", "parent": "a" * 32, "ttl_minutes": 60, **kwargs}
            with self.assertRaises(RuntimeError):
                mod.temp_request(**args)

    def test_mint_falls_back_only_on_403(self) -> None:
        calls = []

        def fake_api(path, method="GET", value=None, *, account_scoped=True):
            calls.append(path)
            if path == "tokens/permission_groups":
                raise mod.CloudflareError(method, path, status, [9109])
            return {}

        original_api, original_temp = mod.api, mod.mint_temporary
        mod.api, mod.mint_temporary = fake_api, lambda args, acct: calls.append("temporary")
        os.environ.setdefault("CLOUDFLARE_ACCOUNT_ID", ACCT)
        try:
            status = 403
            mod.mint(type("A", (), {"bucket": "cmux-fleet-artifacts"})())
            self.assertEqual(calls[-1], "temporary")
            status = 500
            with self.assertRaises(mod.CloudflareError):
                mod.mint(type("A", (), {"bucket": "cmux-fleet-artifacts"})())
        finally:
            mod.api, mod.mint_temporary = original_api, original_temp


class PresignSessionTokenTest(unittest.TestCase):
    def run_presign(self, session: str | None) -> str:
        env = dict(os.environ, AWS_ACCESS_KEY_ID="ak", AWS_SECRET_ACCESS_KEY="sk",
                   CMUX_R2_PRESIGN_AMZ_DATE="20261129T100000Z")
        env.pop("AWS_SESSION_TOKEN", None)
        if session is not None:
            env["AWS_SESSION_TOKEN"] = session
        return subprocess.run(["python3", str(ROOT / "scripts/ci/r2-presign.py"), "--endpoint-url",
                               "https://acct.r2.cloudflarestorage.com", "--bucket", "b-ok", "--key", "k"],
                              env=env, check=True, capture_output=True, text=True, stdin=subprocess.DEVNULL).stdout.strip()

    def test_session_token_is_signed_into_the_url_only_when_set(self) -> None:
        self.assertNotIn("X-Amz-Security-Token", self.run_presign(None))
        with_token = self.run_presign("sess/tok+en")
        self.assertIn("X-Amz-Security-Token=sess%2Ftok%2Ben", with_token)
        self.assertNotEqual(with_token.split("X-Amz-Signature=")[1], self.run_presign(None).split("X-Amz-Signature=")[1])


class Wave158R2EphemeralPerfTest(unittest.TestCase):
    def test_api_uses_keepalive_pool_and_respects_monkeypatch(self) -> None:
        env = {"CLOUDFLARE_API_TOKEN": "tok", "CLOUDFLARE_ACCOUNT_ID": ACCT}
        with mock.patch.dict(os.environ, env), \
                mock.patch.object(mod._HTTP_POOL, "request", return_value=(200, b'{"success":true,"result":{"ok":1}}', {})) as pooled:
            self.assertEqual(mod.api("r2/buckets/b-ok"), {"ok": 1})
        pooled.assert_called_once()

        with mock.patch.dict(os.environ, env), \
                mock.patch.object(mod.deadline_http, "request", return_value=(200, b'{"success":true,"result":{"ok":2}}', {})) as patched, \
                mock.patch.object(mod._HTTP_POOL, "request", side_effect=AssertionError("should honor monkeypatch")):
            self.assertEqual(mod.api("r2/buckets/b-ok"), {"ok": 2})
        patched.assert_called_once()

    def test_mint_overlaps_bucket_and_permission_groups_concurrently(self) -> None:
        barrier = threading.Barrier(2, timeout=5)
        called: list[str] = []
        lock = threading.Lock()

        def fake_api(path, method="GET", value=None, *, account_scoped=True):
            with lock:
                called.append(path)
            if path in ("r2/buckets/cmux-fleet-artifacts", "tokens/permission_groups"):
                barrier.wait()
                if path == "tokens/permission_groups":
                    raise mod.CloudflareError(method, path, 403, [9109])
            return {}

        with mock.patch.dict(os.environ, {"CLOUDFLARE_ACCOUNT_ID": ACCT}), \
                mock.patch.object(mod, "api", side_effect=fake_api), \
                mock.patch.object(mod, "mint_temporary") as temp_fn:
            mod.mint(type("A", (), {"bucket": "cmux-fleet-artifacts"})())
        self.assertEqual(sorted(called), ["r2/buckets/cmux-fleet-artifacts", "tokens/permission_groups"])
        temp_fn.assert_called_once()

    def test_probe_presigns_once_across_retries(self) -> None:
        calls: list[list[str]] = []
        curl_codes = iter(["403", "403", "200"])

        def fake_run(argv, **_kwargs):
            calls.append(list(argv))
            if argv[0] == "curl":
                return subprocess.CompletedProcess(argv, 0, stdout=next(curl_codes), stderr="")
            return subprocess.CompletedProcess(argv, 0, stdout="https://r2.example.invalid/signed\n", stderr="")

        with mock.patch.object(mod.subprocess, "run", side_effect=fake_run), \
                mock.patch("builtins.print"):
            mod.probe("https://acct.r2.cloudflarestorage.com", "b-ok", "k", "ak", "sk", deadline_s=90,
                      sleep=lambda _s: None)
        presign_calls = [c for c in calls if any("r2-presign.py" in a for a in c)]
        curl_calls = [c for c in calls if c[0] == "curl"]
        self.assertEqual(len(presign_calls), 1)
        self.assertEqual(len(curl_calls), 3)


if __name__ == "__main__":
    unittest.main()
