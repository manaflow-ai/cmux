"""pinned_files_mirror.edge_has retries a dropped connection instead of failing the mirror job on one connect."""
from __future__ import annotations

import sys
import unittest
import urllib.error
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts/ci"))
import pinned_files_mirror as mirror  # noqa: E402


class _Response:
    status = 200
    headers = {"content-length": "3"}

    def __enter__(self):
        return self

    def __exit__(self, *exc):
        return False


class EdgeHasRetries(unittest.TestCase):
    def test_one_unreachable_connect_is_retried(self) -> None:
        calls = [urllib.error.URLError(OSError(101, "Network is unreachable")), _Response()]

        def urlopen(*_a, **_k):
            item = calls.pop(0)
            if isinstance(item, Exception):
                raise item
            return item

        with mock.patch.object(mirror.urllib.request, "urlopen", urlopen):
            self.assertTrue(mirror.edge_has("https://edge.invalid/x", 3, sleep=lambda _s: None))

    def test_a_404_is_final_and_a_dead_edge_still_raises(self) -> None:
        def not_found(*_a, **_k):
            raise urllib.error.HTTPError("u", 404, "nf", {}, None)

        with mock.patch.object(mirror.urllib.request, "urlopen", not_found):
            self.assertFalse(mirror.edge_has("https://edge.invalid/x", 3, sleep=lambda _s: None))

        def down(*_a, **_k):
            raise urllib.error.URLError(OSError(101, "Network is unreachable"))

        with mock.patch.object(mirror.urllib.request, "urlopen", down):
            with self.assertRaises(urllib.error.URLError):
                mirror.edge_has("https://edge.invalid/x", 3, sleep=lambda _s: None)


if __name__ == "__main__":
    unittest.main()
