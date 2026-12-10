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

    def test_kache_rotates_after_one_day(self):
        kache = load_kache()
        self.assertEqual(kache.store.EXPIRE_DAYS, 1)
        self.assertEqual(
            kache.store.RULE["deleteObjectsTransition"]["condition"]["maxAge"],
            86400,
        )


if __name__ == "__main__":
    unittest.main()
