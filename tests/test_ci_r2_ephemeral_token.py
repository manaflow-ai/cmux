#!/usr/bin/env python3
"""scripts/ci/r2-ephemeral-token.py: the token it asks Cloudflare for is scoped to one bucket and expires."""
from __future__ import annotations

import datetime as dt
import importlib.util
import os
import subprocess
import tempfile
import unittest
from pathlib import Path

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
        r = subprocess.run(["python3", str(SCRIPT), "revoke", "--id", ""], capture_output=True, text=True, env=env)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)

    def test_mint_refuses_outside_actions_env_without_printing_a_token(self) -> None:
        env = {k: v for k, v in os.environ.items() if not k.startswith(("CLOUDFLARE_", "GITHUB_"))}
        r = subprocess.run(["python3", str(SCRIPT), "mint", "--bucket", "b-ok", "--name", "n"],
                           capture_output=True, text=True, env=env)
        self.assertEqual(r.returncode, 1)
        self.assertIn("::error", r.stdout)


class PublishPresignedTest(unittest.TestCase):
    """vm-image-qcow2-publish.sh's presign() reads R2_PRESIGNED_URLS when set and fails on a missing entry."""

    def run_presign(self, urls: str, args: str) -> subprocess.CompletedProcess:
        src = (ROOT / "scripts/ci/vm-image-qcow2-publish.sh").read_text()
        start = src.index("presign() {")
        end = src.index("\n}\n", start) + 3
        script = src[start:end] + f'prefix=p R2_PRESIGNED_URLS={urls!r}\npresign {args}\n'
        return subprocess.run(["bash", "-c", script], capture_output=True, text=True)

    def test_lookup(self) -> None:
        r = self.run_presign('{"rootfs.tar.zst GET":"https://x/y"}', "rootfs.tar.zst GET")
        self.assertEqual((r.returncode, r.stdout.strip()), (0, "https://x/y"))
        self.assertNotEqual(self.run_presign('{"a PUT":"u"}', "b PUT").returncode, 0)


if __name__ == "__main__":
    unittest.main()
