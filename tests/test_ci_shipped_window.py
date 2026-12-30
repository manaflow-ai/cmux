#!/usr/bin/env python3
from __future__ import annotations

import importlib.util
import pathlib
import unittest
from unittest import mock


ROOT = pathlib.Path(__file__).resolve().parents[1]
SPEC = importlib.util.spec_from_file_location("shipped_window", ROOT / "scripts/ci/shipped_window.py")
assert SPEC and SPEC.loader
MODULE = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(MODULE)


class ShippedWindowTests(unittest.TestCase):
    def test_empty_and_bounded_ledger(self) -> None:
        self.assertEqual(MODULE.parse_ledger(None), [])
        entries = [
            {"commit": f"{index:040x}", "build": str(index), "shipped_at": "2026-12-16T00:00:00Z", "source": "test"}
            for index in range(12)
        ]
        self.assertEqual(len(MODULE.parse_ledger(MODULE.encode_ledger(entries))), 10)
        with self.assertRaises(MODULE.LedgerError):
            MODULE.parse_ledger(b'{"version": 2, "builds": []}')

    def test_new_entry_is_first_and_replaces_same_commit(self) -> None:
        old = {"commit": "a" * 40, "build": "1", "shipped_at": "2026-12-15T00:00:00Z", "source": "old"}
        new = {"commit": "a" * 40, "build": "2", "shipped_at": "2026-12-16T00:00:00Z", "source": "new"}
        merged = MODULE.merge_entry([old], new)
        self.assertEqual(merged, [new])

    def test_entries_deduplicate_build_and_validate_commit(self) -> None:
        old = {"commit": "b" * 40, "build": "42", "shipped_at": "2026-12-15T00:00:00Z", "source": "old"}
        new = {"commit": "c" * 40, "build": "42", "shipped_at": "2026-12-16T00:00:00Z", "source": "new"}
        self.assertEqual(MODULE.merge_entry([old], new), [new])
        with self.assertRaises(MODULE.LedgerError):
            MODULE.parse_ledger(b'{"version": 1, "builds": [{"commit": "bad"}]}')

    def test_public_url_rejects_path_traversal(self) -> None:
        with self.assertRaises(MODULE.LedgerError):
            MODULE._public_url("https://files.cmux.com", "../secret")

    def test_fetch_uses_connection_pool_and_honors_monkeypatch(self) -> None:
        pool_calls: list[str] = []
        patched_calls: list[str] = []
        payload = b'{"version": 1, "builds": []}\n'

        with mock.patch.object(
            MODULE._HTTP_POOL, "request",
            side_effect=lambda req, timeout: (pool_calls.append(req.full_url), (200, payload, {}))[1],
        ):
            self.assertEqual(MODULE._fetch("https://files.cmux.com/shipped/macos.json"), payload)
        self.assertEqual(pool_calls, ["https://files.cmux.com/shipped/macos.json"])

        with mock.patch.object(
            MODULE.deadline_http, "request",
            side_effect=lambda req, timeout: (patched_calls.append(req.full_url), (404, b"", {}))[1],
        ):
            self.assertIsNone(MODULE._fetch("https://files.cmux.com/shipped/macos.json"))
        self.assertEqual(patched_calls, ["https://files.cmux.com/shipped/macos.json"])


if __name__ == "__main__":
    unittest.main()
