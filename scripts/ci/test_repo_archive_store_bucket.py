#!/usr/bin/env python3
"""repo-archive-store-bucket.py (and kache-store-bucket.py, which reuses it): create asks whether its token can mint
before it changes anything, so a token without that right leaves no half-created store (kache-store run 47614946532)."""
import importlib.util
import os
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent


def load():
    spec = importlib.util.spec_from_file_location("store_under_test", HERE / "repo-archive-store-bucket.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def load_kache():
    spec = importlib.util.spec_from_file_location("kache_store_under_test", HERE / "kache-store-bucket.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class CreateAsksBeforeItChanges(unittest.TestCase):
    def setUp(self):
        self.store = load()
        self.calls = []
        os.environ["SEAL_PUBKEY"] = "AAAA"
        os.environ["CLOUDFLARE_ACCOUNT_ID"] = "0" * 32

    def fake(self, forbidden):
        def api(path, method="GET", value=None):
            self.calls.append((method, path))
            if path == "tokens/permission_groups" and forbidden:
                raise self.store.CloudflareError(method, path, 403, [9109])
            if path.startswith("r2/buckets/") and method == "GET" and path.count("/") == 2:
                raise self.store.CloudflareError(method, path, 404)
            return {}
        return api

    def test_a_token_that_cannot_mint_changes_nothing(self):
        self.store.api = self.fake(forbidden=True)
        with self.assertRaises(SystemExit) as stop:
            self.store.create("/nonexistent/out")
        self.assertIn("Nothing was changed", str(stop.exception))
        self.assertEqual([c for c in self.calls if c[0] != "GET"], [])

    def test_a_token_that_can_mint_asks_first(self):
        self.store.api = self.fake(forbidden=False)
        try:
            self.store.create("/nonexistent/out")
        except Exception:
            pass  # the fake answers nothing useful past the bucket; only the order matters here
        self.assertEqual(self.calls[0], ("GET", "tokens/permission_groups"))

    def test_check_warns_when_create_could_not_mint(self):
        self.store.api = self.fake(forbidden=True)
        self.store.check()  # read-only: it still passes, and says what a dispatch would hit

    def test_check_sets_a_stale_expiry_rule_to_the_configured_days(self):
        # cmux kache-store at 8a013e1c98b0: EXPIRE_DAYS went 30 -> 1 (#3914), the bucket kept 30 days and every check
        # failed "lacks its expiry rule" until a create dispatch. A check now puts the configured rule, others kept.
        store = load_kache().store
        stale = dict(store.RULE, deleteObjectsTransition={"condition": {"type": "Age", "maxAge": 30 * 86400}})
        other = {"id": "someone-else", "enabled": True}
        puts = []

        def api(path, method="GET", value=None):
            if method != "GET":
                puts.append((method, path, value))
                return {}
            if path.endswith("/lifecycle"):
                return {"rules": [other, stale]}
            if path.endswith("/domains/managed"):
                return {"enabled": False}
            if path.endswith("/domains/custom"):
                return {"domains": []}
            return {}
        store.api = api
        store.check()
        self.assertEqual(puts, [("PUT", f"r2/buckets/{store.BUCKET}/lifecycle", {"rules": [other, store.RULE]})])
        self.assertEqual(store.RULE["deleteObjectsTransition"]["condition"]["maxAge"], store.EXPIRE_DAYS * 86400)

    def test_check_still_fails_a_public_bucket(self):
        store = load()
        store.api = lambda path, method="GET", value=None: {"enabled": True} if path.endswith("/domains/managed") else {}
        with self.assertRaises(RuntimeError):
            store.assert_private(fix=False, fix_rule=True)

    def test_kache_rotates_after_one_day(self):
        kache = load_kache()
        self.assertEqual(kache.store.EXPIRE_DAYS, 1)
        self.assertEqual(
            kache.store.RULE["deleteObjectsTransition"]["condition"]["maxAge"],
            86400,
        )


if __name__ == "__main__":
    unittest.main()
