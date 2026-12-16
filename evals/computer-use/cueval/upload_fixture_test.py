# SPDX-License-Identifier: MIT
"""Exercise the file chooser's server oracle without a model or display."""
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from tempfile import TemporaryDirectory
import importlib.util
import json
import threading
import unittest
from urllib.error import HTTPError
from urllib.request import urlopen

spec = importlib.util.spec_from_file_location("web_upload", Path(__file__).resolve().parents[1] / "fixtures/web_upload.py")
fixture = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fixture)


class UploadFixtureTests(unittest.TestCase):
    def setUp(self):
        self.tmp = TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.path = Path(self.tmp.name) / "state.json"
        self.server = fixture.LoopbackServer(("127.0.0.1", 0), fixture.make_handler(str(self.path), "0042"))
        self.addCleanup(self.server.server_close)
        self.worker = threading.Thread(target=self.server.serve_forever, daemon=True)
        self.worker.start()
        self.addCleanup(self.worker.join)
        self.addCleanup(self.server.shutdown)
        self.url = f"http://127.0.0.1:{self.server.server_port}"

    def submissions(self):
        return json.loads(self.path.read_text())["submissions"]

    def post(self, name="receipt.txt", body=b"original\n0042\n"):
        with urlopen(f"{self.url}/upload?name={name}", data=body, timeout=5) as response:
            return response.status

    def test_page_and_actual_content(self):
        with urlopen(self.url, timeout=5) as response:
            page = response.read().decode()
        self.assertIn('type="file"', page)
        self.assertIn("<strong>0042</strong>", page)
        self.assertEqual(self.submissions(), [])
        self.assertEqual(self.post(body=b"original\r\n0042\r\n"), 200)
        self.assertEqual(self.submissions(), [{"filename": "receipt.txt", "lines": ["original", "0042"]}])

    def test_decoy_and_duplicates_stay_visible(self):
        self.post(body=b"decoy\n")
        with ThreadPoolExecutor(max_workers=4) as pool:
            self.assertEqual(list(pool.map(lambda _: self.post(), range(8))), [200] * 8)
        rows = self.submissions()
        self.assertEqual(len(rows), 9)
        self.assertEqual(rows[0]["lines"], ["decoy"])
        self.assertTrue(all(r["lines"] == ["original", "0042"] for r in rows[1:]))

    def test_rejected_requests_do_not_create_receipts(self):
        for name, body, code in [("", b"text", 400), ("receipt.txt", b"\xff", 400),
                                 ("receipt.txt", b"x" * (fixture.MAX_BYTES + 1), 413)]:
            with self.subTest(code=code, name=name), self.assertRaises(HTTPError) as err:
                self.post(name, body)
            self.assertEqual(err.exception.code, code)
        self.assertEqual(self.submissions(), [])


if __name__ == "__main__":
    unittest.main()
