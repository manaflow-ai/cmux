#!/usr/bin/env python3
"""build-nightly-deltas reads the published variant DMG + appcast from the CDN feed before Azure Blob,
and passes the full RC-suffixed artifact name to the parallel artifact downloader fallback."""
from __future__ import annotations

import http.server
import os
import socketserver
import subprocess
import tempfile
import threading
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/nightly/deltas-variant-from-feed.sh"
_YAML_SAFE_LOADER = getattr(yaml, "CSafeLoader", yaml.SafeLoader)
WORKFLOW = ROOT / ".github/workflows/nightly.yml"


class DeltasVariantFromFeedTests(unittest.TestCase):
    def _serve_dir(self, directory: Path):
        class QuietHandler(http.server.SimpleHTTPRequestHandler):
            def __init__(self, *args, **kwargs):
                super().__init__(*args, directory=str(directory), **kwargs)

            def address_string(self):
                return self.client_address[0]

            def log_message(self, format, *args):
                pass

        httpd = socketserver.TCPServer(("127.0.0.1", 0), QuietHandler)
        thread = threading.Thread(target=httpd.serve_forever, kwargs={"poll_interval": 0.05}, daemon=True)
        thread.start()
        self.addCleanup(httpd.shutdown)
        self.addCleanup(httpd.server_close)
        port = httpd.server_address[1]
        return f"http://127.0.0.1:{port}"

    def _run_script(self, env_overrides: dict[str, str]) -> subprocess.CompletedProcess:
        env = {
            "PATH": os.environ.get("PATH", "/usr/bin:/bin"),
            "CHANNEL_DMG_PREFIX": "cmux-nightly-rc",
            "NIGHTLY_VARIANT": "arm64",
            "NIGHTLY_BUILD": "4977137414401",
            **env_overrides,
        }
        return subprocess.run(["bash", str(SCRIPT)], env=env, capture_output=True, text=True, timeout=30)

    def test_fetches_appcast_and_dmg_matching_enclosure_length(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            cdn = root / "cdn"
            out = root / "out"
            cdn.mkdir()
            dmg_name = "cmux-nightly-rc-arm64-4977137414401.dmg"
            payload = b"DMG-PAYLOAD-" * 1024
            (cdn / dmg_name).write_bytes(payload)
            base_url = self._serve_dir(cdn)
            (cdn / "appcast-arm64.xml").write_text(
                f"""<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
  <channel>
    <item>
      <enclosure url="{base_url}/{dmg_name}" length="{len(payload)}" type="application/octet-stream" />
    </item>
  </channel>
</rss>
""",
                encoding="utf-8",
            )
            res = self._run_script({"CHANNEL_FEED_BASE": base_url, "DELTA_INPUT_DIR": str(out)})
            self.assertEqual(res.returncode, 0, f"stdout={res.stdout}\nstderr={res.stderr}")
            self.assertEqual((out / dmg_name).read_bytes(), payload)
            self.assertIn(dmg_name, (out / "appcast-arm64.xml").read_text(encoding="utf-8"))

    def test_fails_and_cleans_up_when_feed_lacks_build_or_size_mismatches(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            cdn = root / "cdn"
            out = root / "out"
            cdn.mkdir()
            dmg_name = "cmux-nightly-rc-arm64-4977137414401.dmg"
            (cdn / dmg_name).write_bytes(b"short")
            base_url = self._serve_dir(cdn)
            (cdn / "appcast-arm64.xml").write_text(
                f"""<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0"><channel><item>
  <enclosure url="{base_url}/{dmg_name}" length="999999" type="application/octet-stream" />
</item></channel></rss>
""",
                encoding="utf-8",
            )
            res = self._run_script({"CHANNEL_FEED_BASE": base_url, "DELTA_INPUT_DIR": str(out)})
            self.assertNotEqual(res.returncode, 0)
            self.assertFalse((out / dmg_name).exists())
            self.assertFalse((out / "appcast-arm64.xml").exists())

    def test_build_nightly_deltas_tries_feed_first_and_fixes_rc_variant_artifact_name(self) -> None:
        jobs = yaml.load(WORKFLOW.read_text(encoding="utf-8"), Loader=_YAML_SAFE_LOADER)["jobs"]
        steps = jobs["build-nightly-deltas"]["steps"]
        parallel = next(s for s in steps if s.get("id") == "variant-parallel")
        fallback = next(s for s in steps if s.get("name") == "Download published variant")
        env = parallel.get("env") or {}
        run = str(parallel.get("run") or "")
        self.assertEqual(env.get("CHANNEL_FEED_BASE"), "${{ needs.published-build.outputs.feed_base }}")
        self.assertEqual(env.get("VARIANT_ARTIFACT_NAME"), fallback["with"]["name"])
        self.assertIn("rc_prepare", str(env.get("VARIANT_ARTIFACT_NAME")))
        self.assertIn("deltas-variant-from-feed.sh", run)
        self.assertIn("--name \"$VARIANT_ARTIFACT_NAME\"", run)
        self.assertNotIn("--name \"cmux-nightly-variant-$NIGHTLY_VARIANT\"", run)


if __name__ == "__main__":
    unittest.main(verbosity=1)
