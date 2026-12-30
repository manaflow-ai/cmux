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

    def test_main_checks_edge_and_mirrors_missing_concurrently(self) -> None:
        import json  # noqa: PLC0415
        import tempfile  # noqa: PLC0415
        import threading  # noqa: PLC0415

        shas = [f"{i:064x}" for i in range(4)]
        lock_doc = {
            "tools": [
                {"url": f"https://example.invalid/file-{i}.bin", "sha256": sha, "size": 10 + i}
                for i, sha in enumerate(shas)
            ]
        }
        head_barrier = threading.Barrier(4, timeout=5)
        dl_barrier = threading.Barrier(2, timeout=5)

        def _fake_edge_has(url: str, size: int | None) -> bool:
            head_barrier.wait()
            return url.endswith(shas[0]) or url.endswith(shas[1])

        def _fake_download(entry: dict, dest: Path) -> None:
            dl_barrier.wait()
            dest.write_bytes(b"ok")

        uploaded_shas: list[str] = []
        upload_lock = threading.Lock()

        def _fake_upload(path: Path, sha: str) -> None:
            with upload_lock:
                uploaded_shas.append(sha)

        with tempfile.TemporaryDirectory() as tmp:
            lock_path = Path(tmp) / "inputs.lock.json"
            lock_path.write_text(json.dumps(lock_doc), encoding="utf-8")
            with mock.patch.object(mirror, "edge_has", side_effect=_fake_edge_has), \
                 mock.patch.object(mirror, "download", side_effect=_fake_download), \
                 mock.patch.object(mirror, "upload", side_effect=_fake_upload):
                rc = mirror.main(["--lock", str(lock_path)])
        self.assertEqual(rc, 0)
        self.assertEqual(sorted(uploaded_shas), sorted(shas[2:]))


if __name__ == "__main__":
    unittest.main()
