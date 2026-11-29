"""scripts/ci/vmd-snapshot-store-bucket.py: the pure parts (the sealed r2.env body cmux-vmd reads, the lifecycle rule)."""
import importlib.util
import os
import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts" / "ci" / "vmd-snapshot-store-bucket.py"
sys.path.insert(0, str(SCRIPT.parent))
spec = importlib.util.spec_from_file_location("vmd_snapshot_store_bucket", SCRIPT)
bucket = importlib.util.module_from_spec(spec)
spec.loader.exec_module(bucket)

ACCT = "0c1675e0def6de1ab3a50a4e17dc5656"


class EnvBodyTest(unittest.TestCase):
    def test_body_has_every_key_cmux_vmd_reads(self):
        body = bucket.env_body(ACCT, "abc123", "f" * 64)
        pairs = dict(line.split("=", 1) for line in body.splitlines())
        # cmux-vmd store.rs: R2_ACCOUNT_ID, R2_BUCKET, R2_ACCESS_KEY_ID, R2_SECRET_ACCESS_KEY, optional R2_PREFIX.
        self.assertEqual(pairs, {"R2_ACCOUNT_ID": ACCT, "R2_BUCKET": "cmux-vmd-snapshots", "R2_ACCESS_KEY_ID": "abc123",
                                 "R2_SECRET_ACCESS_KEY": "f" * 64, "R2_PREFIX": "vmd"})
        self.assertTrue(body.endswith("\n"))
        self.assertNotIn("S3_ENDPOINT", body)  # R2, not a stand-in

    def test_refuses_a_value_that_would_break_the_file(self):
        for bad in ("a\nR2_BUCKET=other", "a b", ""):
            with self.assertRaises(RuntimeError):
                bucket.env_body(ACCT, bad, "f" * 64)
            with self.assertRaises(RuntimeError):
                bucket.env_body(ACCT, "abc", bad)

    def test_prefix_is_a_plain_path(self):
        # store.rs refuses an R2_PREFIX that is not a plain path segment.
        self.assertRegex(bucket.PREFIX, r"^[a-z0-9-]+$")


class LifecycleTest(unittest.TestCase):
    def test_rule_expires_the_prefix_after_the_daemons_lifecycle_days(self):
        self.assertEqual(bucket.EXPIRE_DAYS, 30)  # cmux-vmd --r2-lifecycle-days default
        self.assertEqual(bucket.RULE["conditions"]["prefix"], "vmd/")
        self.assertEqual(bucket.RULE["deleteObjectsTransition"]["condition"], {"type": "Age", "maxAge": 30 * 86400})
        self.assertTrue(bucket.rule_ok(bucket.RULE))

    def test_merge_adds_ours_and_keeps_others(self):
        other = {"id": "someone-else", "enabled": True, "conditions": {"prefix": "x/"}}
        self.assertEqual(bucket.merged_rules([other]), [other, bucket.RULE])
        self.assertIsNone(bucket.merged_rules([other, dict(bucket.RULE)]))

    def test_merge_replaces_a_drifted_rule(self):
        drifted = dict(bucket.RULE, deleteObjectsTransition={"condition": {"type": "Age", "maxAge": 86400}})
        self.assertEqual(bucket.merged_rules([drifted]), [bucket.RULE])
        self.assertEqual(bucket.merged_rules([bucket.RULE, dict(bucket.RULE)]), [bucket.RULE])  # a duplicate is fixed


class SafetyTest(unittest.TestCase):
    def test_api_refuses_without_a_token(self):
        env = dict(os.environ)
        os.environ.pop("CLOUDFLARE_API_TOKEN", None)
        try:
            with self.assertRaises(RuntimeError):
                bucket.api("r2/buckets")
        finally:
            os.environ.clear()
            os.environ.update(env)

    def test_one_token_scoped_to_item_write(self):
        self.assertEqual(bucket.PERMISSION, "Workers R2 Storage Bucket Item Write")


if __name__ == "__main__":
    unittest.main()
