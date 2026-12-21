#!/usr/bin/env python3
"""Contracts & behavioral tests for RC/nightly delta fixes and rc/** dev/debug builds.

Covers:
  1. nightly.yml `build-nightly-deltas` & `nightly-next-deltas-prebuild` explicitly check out
     `/.xcode-version` alongside `/scripts/` in non-cone mode so reused self-hosted runners never
     fail `Select Xcode` with `.publish-tooling/.xcode-version is missing` (rc/v2.0.0-rc7 job 156420802452).
  2. scripts/nightly/deltas-variant-from-feed.sh falls back cleanly from a 404 CDN feed to the
     GitHub Release asset base (`CHANNEL_RELEASE_TAG`), follows distinct enclosure URLs, retries
     transient curl TLS/HTTP2 EOFs with `--http1.1`, and fails closed on size mismatch.
  3. reload-build.yml treats `refs/heads/rc/**` as a first-class release/dev-build branch
     (no mid-build cancellation, warm Bun/SPM/DerivedData caches, and `publish-mac-app` deployment).
"""
from __future__ import annotations

import http.server
import os
import stat
import subprocess
import tempfile
import threading
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
NIGHTLY_YML = ROOT / ".github" / "workflows" / "nightly.yml"
RELOAD_BUILD_YML = ROOT / ".github" / "workflows" / "reload-build.yml"
FEED_SCRIPT = ROOT / "scripts" / "nightly" / "deltas-variant-from-feed.sh"


def _load_yaml(path: Path) -> dict:
    return yaml.safe_load(path.read_text(encoding="utf-8"))


class RcNightlyDeltasAndDevBuildsTest(unittest.TestCase):
    def test_nightly_delta_jobs_checkout_xcode_version_explicitly(self) -> None:
        wf = _load_yaml(NIGHTLY_YML)
        jobs = wf["jobs"]

        # 1. build-nightly-deltas checks out .publish-tooling with /.xcode-version + /scripts/ in non-cone mode.
        bld_steps = jobs["build-nightly-deltas"]["steps"]
        delta_co = next(s for s in bld_steps if s.get("id") == "delta-tools")
        self.assertIs(delta_co["with"].get("sparse-checkout-cone-mode"), False)
        patterns = [p.strip() for p in str(delta_co["with"]["sparse-checkout"]).splitlines() if p.strip()]
        self.assertIn("/scripts/", patterns)
        self.assertIn("/.xcode-version", patterns)

        # 2. nightly-next-deltas-prebuild checks out .nightly-next-deltas with /.xcode-version + /scripts/ in non-cone mode.
        pre_steps = jobs["nightly-next-deltas-prebuild"]["steps"]
        pre_co = next(s for s in pre_steps if s.get("name") == "Checkout the build ref's scripts")
        self.assertIs(pre_co["with"].get("sparse-checkout-cone-mode"), False)
        pre_patterns = [p.strip() for p in str(pre_co["with"]["sparse-checkout"]).splitlines() if p.strip()]
        self.assertIn("/scripts/", pre_patterns)
        self.assertIn("/.xcode-version", pre_patterns)

        # 3. build-nightly-app rust-cache save-if includes rc/** and nightly-next so helper builds warm the cache.
        app_steps = jobs["build-nightly-app"]["steps"]
        rust_cache = next(
            s for s in app_steps if s.get("name") == "Restore the acpmux and OptChat Chief dependency builds (cmux-next)"
        )
        save_if = str(rust_cache["with"].get("save-if", ""))
        self.assertIn("startsWith(github.ref, 'refs/heads/rc/')", save_if)
        self.assertIn("refs/heads/nightly-next", save_if)

    def test_reload_build_supports_rc_branches_for_warm_caches_and_no_cancel(self) -> None:
        wf = _load_yaml(RELOAD_BUILD_YML)
        cancel_expr = str(wf["concurrency"]["cancel-in-progress"])
        self.assertIn("startsWith(github.ref, 'refs/heads/rc/')", cancel_expr)

        build_steps = wf["jobs"]["build"]["steps"]
        for name in (
            "Save SPM SourcePackages cache",
            "Start DerivedData cache save timer",
            "Save DerivedData cache",
        ):
            step = next(s for s in build_steps if s.get("name") == name)
            self.assertIn(
                "startsWith(github.ref, 'refs/heads/rc/')",
                str(step.get("if", "")),
                f"{name} must allow warm cache saves on rc/** branches",
            )

        bun_step = next(s for s in build_steps if str(s.get("uses", "")).startswith("oven-sh/setup-bun"))
        self.assertIn(
            "startsWith(github.ref, 'refs/heads/rc/')",
            str(bun_step["with"].get("no-cache", "")),
        )

        pub_env = wf["jobs"]["publish-mac-app"]["environment"]
        self.assertIn(
            "startsWith(github.ref, 'refs/heads/rc/')",
            str(pub_env.get("deployment", "")),
        )

    def test_deltas_variant_from_feed_falls_back_to_release_on_404_and_verifies_length(self) -> None:
        dmg_bytes = b"CMUX-RC7-DMG-PAYLOAD-" * 64
        dmg_name = "cmux-rc-arm64-700.dmg"
        appcast_xml = (
            '<?xml version="1.0" encoding="utf-8"?>'
            '<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">'
            "<channel><item>"
            f'<enclosure url="https://example.invalid/downloads/{dmg_name}" length="{len(dmg_bytes)}" type="application/octet-stream"/>'
            "</item></channel></rss>"
        ).encode("utf-8")

        routes: dict[str, tuple[int, bytes]] = {}
        seen_paths: list[str] = []

        class _Handler(http.server.BaseHTTPRequestHandler):
            def do_GET(self) -> None:
                seen_paths.append(self.path)
                status, body = routes.get(self.path, (404, b"not found"))
                self.send_response(status)
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

            def log_message(self, format: str, *args: object) -> None:
                return

        srv = http.server.HTTPServer(("127.0.0.1", 0), _Handler)
        port = srv.server_address[1]
        t = threading.Thread(target=srv.serve_forever, daemon=True)
        t.start()
        self.addCleanup(srv.shutdown)
        self.addCleanup(srv.server_close)

        base = f"http://127.0.0.1:{port}"
        # 1. CDN feed returns 404 -> falls back cleanly to release base and downloads both appcast & DMG.
        routes["/rc-release/appcast-arm64.xml"] = (200, appcast_xml)
        routes[f"/rc-release/{dmg_name}"] = (200, dmg_bytes)

        with tempfile.TemporaryDirectory() as td:
            out_dir = Path(td) / "input"
            env = {
                **os.environ,
                "CHANNEL_FEED_BASE": f"{base}/cdn-missing",
                "DELTA_RELEASE_DOWNLOAD_BASE": f"{base}/rc-release",
                "CHANNEL_RELEASE_TAG": "rc",
                "CHANNEL_DMG_PREFIX": "cmux-rc",
                "NIGHTLY_VARIANT": "arm64",
                "NIGHTLY_BUILD": "700",
                "DELTA_INPUT_DIR": str(out_dir),
            }
            p = subprocess.run(
                ["bash", str(FEED_SCRIPT)],
                env=env,
                capture_output=True,
                text=True,
                timeout=30,
                check=False,
            )
            self.assertEqual(p.returncode, 0, p.stderr)
            self.assertEqual((out_dir / dmg_name).read_bytes(), dmg_bytes)
            self.assertEqual((out_dir / "appcast-arm64.xml").read_bytes(), appcast_xml)
            self.assertIn("/cdn-missing/appcast-arm64.xml", seen_paths)
            self.assertIn("/rc-release/appcast-arm64.xml", seen_paths)
            self.assertIn(f"/rc-release/{dmg_name}", seen_paths)

        # 2. Enclosure URL fallback: when base/dmg 404s, script fetches distinct enclosure URL from XML.
        alt_xml = (
            '<?xml version="1.0" encoding="utf-8"?>'
            "<rss version=\"2.0\"><channel><item>"
            f'<enclosure url="{base}/alt-cdn/{dmg_name}" length="{len(dmg_bytes)}"/>'
            "</item></channel></rss>"
        ).encode("utf-8")
        routes.clear()
        routes["/only-feed/appcast-arm64.xml"] = (200, alt_xml)
        routes[f"/alt-cdn/{dmg_name}"] = (200, dmg_bytes)

        with tempfile.TemporaryDirectory() as td:
            out_dir = Path(td) / "input"
            env = {
                **os.environ,
                "CHANNEL_FEED_BASE": "",
                "DELTA_RELEASE_DOWNLOAD_BASE": f"{base}/only-feed",
                "CHANNEL_RELEASE_TAG": "rc",
                "CHANNEL_DMG_PREFIX": "cmux-rc",
                "NIGHTLY_VARIANT": "arm64",
                "NIGHTLY_BUILD": "700",
                "DELTA_INPUT_DIR": str(out_dir),
            }
            p = subprocess.run(
                ["bash", str(FEED_SCRIPT)],
                env=env,
                capture_output=True,
                text=True,
                timeout=30,
                check=False,
            )
            self.assertEqual(p.returncode, 0, p.stderr)
            self.assertEqual((out_dir / dmg_name).read_bytes(), dmg_bytes)

        # 3. Size mismatch fails closed and cleans up partial/corrupt files.
        routes[f"/only-feed/{dmg_name}"] = (200, b"truncated")
        with tempfile.TemporaryDirectory() as td:
            out_dir = Path(td) / "input"
            env = {
                **os.environ,
                "CHANNEL_FEED_BASE": f"{base}/only-feed",
                "DELTA_RELEASE_DOWNLOAD_BASE": "",
                "CHANNEL_RELEASE_TAG": "",
                "CHANNEL_DMG_PREFIX": "cmux-rc",
                "NIGHTLY_VARIANT": "arm64",
                "NIGHTLY_BUILD": "700",
                "DELTA_INPUT_DIR": str(out_dir),
            }
            p = subprocess.run(
                ["bash", str(FEED_SCRIPT)],
                env=env,
                capture_output=True,
                text=True,
                timeout=30,
                check=False,
            )
            self.assertNotEqual(p.returncode, 0)
            self.assertFalse((out_dir / dmg_name).exists())
            self.assertFalse((out_dir / "appcast-arm64.xml").exists())

    def test_deltas_variant_from_feed_retries_http11_on_transient_tls_eof(self) -> None:
        dmg_bytes = b"OK-AFTER-HTTP11-RETRY"
        dmg_name = "cmux-rc-x86_64-701.dmg"
        appcast = (
            f'<rss><channel><item><enclosure url="https://files.cmux.com/rc/{dmg_name}" '
            f'length="{len(dmg_bytes)}"/></item></channel></rss>'
        )

        with tempfile.TemporaryDirectory() as td:
            td_path = Path(td)
            fake_bin = td_path / "bin"
            fake_bin.mkdir()
            calls_log = td_path / "curl-calls.log"
            curl_shim = fake_bin / "curl"
            curl_shim.write_text(
                f"""#!/usr/bin/env bash
set -euo pipefail
echo "$*" >> "{calls_log}"
out=""
has_http11=0
url=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    -o) out="$2"; shift 2 ;;
    --http1.1) has_http11=1; shift ;;
    http://*|https://*) url="$1"; shift ;;
    *) shift ;;
  esac
done
if [[ "$url" == *appcast-x86_64.xml ]]; then
  if [[ "$has_http11" != 1 ]]; then
    exit 35
  fi
  printf '%s' '{appcast}' > "$out"
  exit 0
fi
if [[ "$url" == *{dmg_name} ]]; then
  printf '%s' '{dmg_bytes.decode("ascii")}' > "$out"
  exit 0
fi
exit 22
""",
                encoding="utf-8",
            )
            curl_shim.chmod(curl_shim.stat().st_mode | stat.S_IXUSR)

            out_dir = td_path / "out"
            env = {
                **os.environ,
                "PATH": f"{fake_bin}:{os.environ.get('PATH', '')}",
                "CHANNEL_FEED_BASE": "https://files.cmux.com/rc",
                "CHANNEL_RELEASE_TAG": "rc",
                "CHANNEL_DMG_PREFIX": "cmux-rc",
                "NIGHTLY_VARIANT": "x86_64",
                "NIGHTLY_BUILD": "701",
                "DELTA_INPUT_DIR": str(out_dir),
            }
            p = subprocess.run(
                ["bash", str(FEED_SCRIPT)],
                env=env,
                capture_output=True,
                text=True,
                timeout=30,
                check=False,
            )
            self.assertEqual(p.returncode, 0, p.stderr)
            self.assertEqual((out_dir / dmg_name).read_bytes(), dmg_bytes)
            log_text = calls_log.read_text(encoding="utf-8")
            self.assertIn("--http1.1", log_text)


if __name__ == "__main__":
    unittest.main()
