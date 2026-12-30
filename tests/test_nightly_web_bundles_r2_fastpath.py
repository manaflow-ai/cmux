#!/usr/bin/env python3
"""Nightly and release web-bundle restores hit Cloudflare R2 (files.cmux.com) before Azure Blob,
skip cmux-nightly-web-bundles artifact download on any R2 hit, bound optional handoff downloads,
and generate-nightly-deltas fetches published DMGs from the CDN feed before Azure Blob."""
from __future__ import annotations

import hashlib
import http.server
import json
import os
import socketserver
import subprocess
import tarfile
import tempfile
import threading
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/nightly/restore-published-web-bundles.sh"
_YAML_SAFE_LOADER = getattr(yaml, "CSafeLoader", yaml.SafeLoader)
NIGHTLY = ROOT / ".github/workflows/nightly.yml"
RELEASE = ROOT / ".github/workflows/release.yml"

WEB_OUTPUTS = (
    "Packages/macOS/CmuxNext/Sources/CmuxNextAgentPane/Resources/agent-pane",
    "Packages/macOS/CmuxNext/Sources/CmuxNextPages/Resources/pages",
    "Packages/macOS/CmuxNext/Sources/CmuxNextAgentActivity/Resources/agent-activity",
    "Resources/markdown-viewer/webviews-app",
    "Native/OptChat/optchat-chief/inspector/index.html",
)


class NightlyWebBundlesR2FastpathTests(unittest.TestCase):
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
        return f"http://127.0.0.1:{httpd.server_address[1]}"

    def _make_published_bundle(self, cdn: Path, key: str, corrupt_sha: bool = False) -> None:
        src = cdn / "_src"
        for rel in WEB_OUTPUTS:
            target = src / rel
            if rel.endswith(".html"):
                target.parent.mkdir(parents=True, exist_ok=True)
                target.write_text("<html>inspector</html>\n", encoding="utf-8")
            else:
                target.mkdir(parents=True, exist_ok=True)
                (target / "index.js").write_text(f"// {rel}\n", encoding="utf-8")

        key_dir = cdn / key
        key_dir.mkdir(parents=True, exist_ok=True)
        tmp_tar = key_dir / "bundle.tar.gz"
        with tarfile.open(tmp_tar, "w:gz") as tf:
            for rel in WEB_OUTPUTS:
                tf.add(src / rel, arcname=rel)
        digest = hashlib.sha256(tmp_tar.read_bytes()).hexdigest()
        archive_name = f"web-bundles-{digest}.tar.gz"
        tmp_tar.rename(key_dir / archive_name)
        manifest_sha = ("0" * 64) if corrupt_sha else digest
        (key_dir / "manifest.json").write_text(
            json.dumps({
                "schema": 1,
                "key": key,
                "archive": archive_name,
                "sha256": manifest_sha,
            }),
            encoding="utf-8",
        )

    def _run_restore(self, key: str, out_dir: Path, base_url: str, cache_dir: Path, gh_out: Path):
        env = {
            "PATH": os.environ.get("PATH", "/usr/bin:/bin"),
            "HOME": str(cache_dir.parent),
            "CMUX_WEB_BUNDLES_BASE": base_url,
            "CMUX_WEB_BUNDLE_CACHE_DIR": str(cache_dir),
            "GITHUB_OUTPUT": str(gh_out),
        }
        return subprocess.run(
            ["bash", str(SCRIPT), key, str(out_dir)],
            cwd=str(ROOT),
            env=env,
            capture_output=True,
            text=True,
            timeout=30,
        )

    def test_restores_verified_bundle_from_r2_and_seeds_local_cache(self) -> None:
        key = "a" * 64
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            cdn = root / "cdn"
            out1 = root / "out1"
            out2 = root / "out2"
            cache = root / "cache"
            gh1 = root / "gh1.out"
            gh2 = root / "gh2.out"
            self._make_published_bundle(cdn, key)
            base_url = self._serve_dir(cdn)

            res1 = self._run_restore(key, out1, base_url, cache, gh1)
            self.assertEqual(res1.returncode, 0, res1.stdout + res1.stderr)
            self.assertIn("hit=true", gh1.read_text(encoding="utf-8"))
            self.assertTrue((out1 / "Native/OptChat/optchat-chief/inspector/index.html").is_file())
            self.assertTrue((cache / key / "Resources/markdown-viewer/webviews-app/index.js").is_file())

            # Second restore hits local host cache even when remote URL is unreachable.
            res2 = self._run_restore(key, out2, "http://127.0.0.1:1", cache, gh2)
            self.assertEqual(res2.returncode, 0, res2.stdout + res2.stderr)
            self.assertIn("hit=true", gh2.read_text(encoding="utf-8"))
            self.assertIn("hit local host cache", res2.stdout)
            self.assertTrue((out2 / "Resources/markdown-viewer/webviews-app/index.js").is_file())

    def test_fails_closed_on_sha256_mismatch_or_404(self) -> None:
        bad_key = "b" * 64
        missing_key = "c" * 64
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            cdn = root / "cdn"
            cache = root / "cache"
            self._make_published_bundle(cdn, bad_key, corrupt_sha=True)
            base_url = self._serve_dir(cdn)

            out_bad = root / "out_bad"
            gh_bad = root / "gh_bad.out"
            res_bad = self._run_restore(bad_key, out_bad, base_url, cache, gh_bad)
            self.assertEqual(res_bad.returncode, 0, res_bad.stdout + res_bad.stderr)
            self.assertIn("hit=false", gh_bad.read_text(encoding="utf-8"))
            self.assertFalse(out_bad.exists())

            out_miss = root / "out_miss"
            gh_miss = root / "gh_miss.out"
            res_miss = self._run_restore(missing_key, out_miss, base_url, cache, gh_miss)
            self.assertEqual(res_miss.returncode, 0, res_miss.stdout + res_miss.stderr)
            self.assertIn("hit=false", gh_miss.read_text(encoding="utf-8"))
            self.assertFalse(out_miss.exists())

    def test_nightly_skips_azure_blob_web_bundles_on_r2_hit_and_bounds_fallbacks(self) -> None:
        jobs = yaml.load(NIGHTLY.read_text(encoding="utf-8"), Loader=_YAML_SAFE_LOADER)["jobs"]

        # build-nightly-app: files.cmux.com R2 step before artifact download, artifact skipped on R2 hit, bounded <= 2m.
        app_steps = jobs["build-nightly-app"]["steps"]
        r2_idx = next(i for i, s in enumerate(app_steps) if s.get("id") == "app-web-r2")
        files_idx = next(i for i, s in enumerate(app_steps) if s.get("id") == "app-web-files")
        dl_idx = next(i for i, s in enumerate(app_steps) if s.get("name") == "Download the web bundles built beside the app (cmux-next)")
        build_idx = next(i for i, s in enumerate(app_steps) if s.get("name") == "Build the web bundles (cmux-next)")
        notices_dl = next(s for s in app_steps if s.get("name") == "Download the third-party notices generated beside the app (cmux-next)")

        self.assertLess(r2_idx, files_idx)
        self.assertLess(files_idx, dl_idx)
        self.assertEqual(dl_idx + 1, build_idx)
        self.assertEqual(app_steps[r2_idx]["uses"], "./.github/actions/cache-restore-r2")
        self.assertIn("restore-published-web-bundles.sh", app_steps[files_idx]["run"])
        self.assertLessEqual(int(app_steps[files_idx]["timeout-minutes"]), 3)
        dl_if = str(app_steps[dl_idx]["if"])
        self.assertIn("steps.app-web-r2.outputs.cache-hit != 'true'", dl_if)
        self.assertIn("steps.app-web-files.outputs.hit != 'true'", dl_if)
        self.assertLessEqual(int(app_steps[dl_idx]["timeout-minutes"]), 2)
        self.assertLessEqual(int(notices_dl["timeout-minutes"]), 2)
        self.assertIn("steps.app-web-files.outputs.hit == 'true'", app_steps[build_idx]["env"]["RESTORED"])

        # build-nightly-inputs + nightly-next-{one,prebuild,build,hedge} also use cache-restore-r2 + files.cmux.com.
        inp_steps = jobs["build-nightly-inputs"]["steps"]
        self.assertTrue(any(s.get("id") == "web-bundle-files" and "restore-published-web-bundles.sh" in str(s.get("run", "")) for s in inp_steps))
        for jname in ("nightly-next-one", "nightly-next-prebuild", "nightly-next-build", "nightly-next-hedge"):
            jsteps = jobs[jname]["steps"]
            self.assertTrue(any(s.get("id") == "app-web-files" for s in jsteps), jname)

        # generate-nightly-deltas fetches published variant DMG from CDN feed before Azure Blob.
        gen_steps = jobs["generate-nightly-deltas"]["steps"]
        feed_idx = next(i for i, s in enumerate(gen_steps) if s.get("id") == "variant-feed")
        var_idx = next(i for i, s in enumerate(gen_steps) if s.get("id") == "variant-download")
        retry_step = next(s for s in gen_steps if s.get("name") == "Download published variant (retry)")
        self.assertLess(feed_idx, var_idx)
        self.assertIn("deltas-variant-from-feed.sh", gen_steps[feed_idx]["run"])
        self.assertIn("steps.variant-feed.outcome != 'success'", str(gen_steps[var_idx]["if"]))
        self.assertIn("steps.variant-feed.outcome != 'success'", str(retry_step["if"]))

        # scripts-pack archives deltas-variant-from-feed.sh for generate-nightly-deltas on signer Macs.
        resolve_steps = jobs["resolve-nightly-cmux-tui-client"]["steps"]
        pack_step = next(s for s in resolve_steps if s.get("id") == "scripts-pack")
        self.assertIn("scripts/nightly/deltas-variant-from-feed.sh", pack_step["run"])

        # release.yml uses cache-restore-r2 directly.
        rel_jobs = yaml.load(RELEASE.read_text(encoding="utf-8"), Loader=_YAML_SAFE_LOADER)["jobs"]
        rel_r2 = next(s for s in rel_jobs["build-sign-notarize"]["steps"] if s.get("id") == "web-bundle-r2")
        self.assertEqual(rel_r2["uses"], "./.github/actions/cache-restore-r2")


    def test_uses_ci_shared_cache_dir_and_prunes_old_entries(self) -> None:
        k1, k2, k3 = "1" * 64, "2" * 64, "3" * 64
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            cdn = root / "cdn"
            shared = root / "ci-shared"
            for k in (k1, k2, k3):
                self._make_published_bundle(cdn, k)
            base_url = self._serve_dir(cdn)

            def run_shared(key: str, home_name: str, out_name: str, url: str = base_url):
                gh = root / f"{out_name}.out"
                env = {
                    "PATH": os.environ.get("PATH", "/usr/bin:/bin"),
                    "HOME": str(root / home_name),
                    "CI_SHARED_CACHE_DIR": str(shared),
                    "CMUX_WEB_BUNDLE_CACHE_KEEP": "2",
                    "CMUX_WEB_BUNDLES_BASE": url,
                    "GITHUB_OUTPUT": str(gh),
                }
                res = subprocess.run(
                    ["bash", str(SCRIPT), key, str(root / out_name)],
                    cwd=str(ROOT),
                    env=env,
                    capture_output=True,
                    text=True,
                    timeout=30,
                )
                self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
                self.assertIn("hit=true", gh.read_text(encoding="utf-8"))
                return res

            # Step 1 seeds $CI_SHARED_CACHE_DIR/published-web-bundles under ephemeral HOME1.
            run_shared(k1, "home1", "out1")
            cache_dir = shared / "published-web-bundles"
            self.assertTrue((cache_dir / k1 / "Resources/markdown-viewer/webviews-app/index.js").is_file())

            # Step 2 with a brand-new ephemeral HOME2 hits the shared host cache without network.
            res_hit = run_shared(k1, "home2", "out1-hit", url="http://127.0.0.1:1")
            self.assertIn("hit local host cache", res_hit.stdout)

            # Seeding k2 and k3 with keep=2 prunes the oldest entry (k1), keeping total entries <= 2.
            os.utime(cache_dir / k1, (1000, 1000))
            run_shared(k2, "home3", "out2")
            os.utime(cache_dir / k2, (2000, 2000))
            run_shared(k3, "home4", "out3")
            entries = sorted(p.name for p in cache_dir.iterdir() if not p.name.startswith("."))
            self.assertEqual(entries, sorted([k2, k3]))


if __name__ == "__main__":
    unittest.main(verbosity=1)
