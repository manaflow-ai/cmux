"""The optional cache reuses only a current manifest's verified archive bytes."""
import collections
import hashlib
import http.server
import json
import os
from pathlib import Path
import subprocess
import tempfile
import threading
import unittest

ROOT = Path(__file__).resolve().parents[1]
FETCH = ROOT / "scripts/cmux-next/fetch-web-bundles.sh"
PACK = ROOT / "scripts/cmux-next/web-bundle-archive.py"


class ArchiveCacheTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.cache = self.root / "cache"
        self.routes = {}
        self.gets = collections.Counter()
        routes, gets = self.routes, self.gets

        class Handler(http.server.BaseHTTPRequestHandler):
            def log_message(self, *args):
                pass

            def do_GET(self):
                gets[self.path] += 1
                data = routes.get(self.path)
                if data is None:
                    self.send_error(404)
                    return
                self.send_response(200)
                self.send_header("Content-Length", str(len(data)))
                self.end_headers()
                self.wfile.write(data)

        server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        self.addCleanup(server.server_close)
        self.addCleanup(server.shutdown)
        self.env = dict(os.environ, CMUX_WEB_BUNDLES_BASE=f"http://127.0.0.1:{server.server_port}",
                        CMUX_WEB_BUNDLES_ARCHIVE_CACHE=str(self.cache))
        src = self.root / "src"
        src.mkdir()
        (src / "payload").write_bytes(b"first payload")
        archive = self.root / "bundle.tar.gz"
        self.sha = subprocess.check_output(["python3", str(PACK), "pack", str(src), str(archive)], text=True).strip()
        self.data = archive.read_bytes()
        self.keys = [x * 64 for x in "abc"]
        self.paths = [self.publish(key, self.data) for key in self.keys]

    def publish(self, key, data):
        sha = hashlib.sha256(data).hexdigest()
        archive = f"web-bundles-{sha}.tar.gz"
        manifest = dict(schema=1, key=key, archive=archive, sha256=sha, size=len(data))
        self.routes[f"/{key}/manifest.json"] = json.dumps(manifest).encode()
        path = f"/{key}/{archive}"
        self.routes[path] = data
        return path

    def fetch(self, index, *, env=None, ok=True):
        out = self.root / f"out-{index}"
        run = subprocess.run(["bash", str(FETCH), "--key", self.keys[index], "--out", str(out)],
                             env=self.env if env is None else env, text=True, capture_output=True)
        if ok:
            self.assertEqual(run.returncode, 0, run.stderr)
            self.assertEqual(run.stdout.strip(), str(out))
            self.assertEqual(json.loads((out / ".manifest.json").read_text())["key"], self.keys[index])
        return run, out

    def test_distinct_keys_share_exact_payload_and_fresh_manifest(self):
        _, first = self.fetch(0)
        (first / "payload").write_bytes(b"consumer mutation")
        run, second = self.fetch(1)
        self.assertIn("verified archive cache hit", run.stderr)
        self.assertEqual((second / "payload").read_bytes(), b"first payload")
        self.assertEqual(self.gets[self.paths[0]], 1)
        self.assertEqual(self.gets[self.paths[1]], 0)
        self.assertEqual(self.gets[f"/{self.keys[1]}/manifest.json"], 1)

    def test_corrupt_slot_falls_back_and_repairs(self):
        self.fetch(0)
        slot = self.cache / f"slot-{self.sha[0]}"
        slot.chmod(0o600)
        slot.write_bytes(b"corrupt")
        _, out = self.fetch(1)
        self.assertEqual(self.gets[self.paths[1]], 1)
        self.assertEqual((out / "payload").read_bytes(), b"first payload")
        self.assertEqual(hashlib.sha256(slot.read_bytes()).hexdigest(), self.sha)

    def test_manifest_miss_and_corrupt_network_preserve_output(self):
        _, out = self.fetch(0)
        del self.routes[f"/{self.keys[0]}/manifest.json"]
        run, _ = self.fetch(0, ok=False)
        self.assertEqual(run.returncode, 3)
        self.assertEqual((out / "payload").read_bytes(), b"first payload")
        self.routes[self.paths[1]] = b"bad network bytes"
        slot = self.cache / f"slot-{self.sha[0]}"
        slot.unlink()
        run, _ = self.fetch(1, ok=False)
        self.assertEqual(run.returncode, 1)
        self.assertFalse(slot.exists())

    def test_disabled_cache_and_unavailable_cache(self):
        self.fetch(0, env=dict(self.env, CMUX_WEB_BUNDLES_ARCHIVE_CACHE=""))
        self.assertFalse(self.cache.exists())
        self.cache.write_bytes(b"not a directory")
        self.fetch(1)
        self.assertEqual(self.gets[self.paths[0]], 1)
        self.assertEqual(self.gets[self.paths[1]], 1)

    def test_other_digest_downloads_even_if_slot_is_occupied(self):
        self.fetch(0)
        (self.root / "src" / "payload").write_bytes(b"changed payload")
        archive = self.root / "changed.tar.gz"
        subprocess.check_output(["python3", str(PACK), "pack", str(self.root / "src"), str(archive)])
        path = self.publish(self.keys[1], archive.read_bytes())
        # Deliberately put the old bytes in the new digest's slot.
        sha = hashlib.sha256(archive.read_bytes()).hexdigest()
        slot = self.cache / f"slot-{sha[0]}"
        if slot.exists():
            slot.unlink()
        slot.write_bytes(self.data)
        _, out = self.fetch(1)
        self.assertEqual(self.gets[path], 1)
        self.assertEqual((out / "payload").read_bytes(), b"changed payload")


if __name__ == "__main__":
    unittest.main()
