#!/usr/bin/env python3
"""RFD 0265 step 3c/3d: nightly-next R2/CDN publish with the GitHub API blocked.

Runs the real nightly-next publish steps end-to-end against a local HTTPS R2+CDN
server and a local bare git mirror, with a dead HTTPS proxy (127.0.0.1:1), a
failing `gh` shim, and no GitHub tokens:

  1. publish-prepare-release-notes.sh  (local git span, no gh release/notes calls)
  2. nightly_next_dev_ring.sh          (R2 switches.json first, Actions var fallback)
  3. publish-final-gate.sh             (R2 switches.json writer + mirror known-bad)
  4. publish-next-download.sh          (DMG + .signature.json to R2, CDN HEAD readback)
  5. publish-upload-next-appcasts.sh   (guard + atomic CAS write of appcast to R2)

Note: subsequent-build source_order() mirror-first ordering lives in a separate
change (cmux#74750), so the end-to-end test here exercises a fresh R2 feed write
while still exercising the full base..head release-notes span.
"""
from __future__ import annotations

import hashlib
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import shutil
import ssl
import stat
import subprocess
import sys
import tempfile
import threading
import unittest
import urllib.request
import xml.etree.ElementTree as ET

import yaml
import http.server as _hs; _hs.HTTPServer.server_bind = lambda s: (_hs.socketserver.TCPServer.server_bind(s), setattr(s, "server_name", str(s.server_address[0])), setattr(s, "server_port", s.server_address[1])) and None  # no reverse DNS on bind, a macOS Local Network ask: tests/test_python_http_server_no_lookup.py

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "tests"))
from nightly_workflow_text import nightly_text, write_out_step_aliases  # noqa: E402

BUCKET = "cmux-nightly-next"
PREFIX = "nightly-next/"
GITHUB_PREFIX = "https://github.com/manaflow-ai/cmux/releases/download/nightly-next/"
SPARKLE_NS = "http://www.andymatuschak.org/xml-namespaces/sparkle"
CMUX_NS = "https://cmux.com/xml-namespaces/cmux"


def _make_tls_cert(directory: Path) -> tuple[Path, Path]:
    cert = directory / "cert.pem"
    key = directory / "key.pem"
    subprocess.run(
        [
            "openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes",
            "-keyout", str(key), "-out", str(cert),
            "-days", "1", "-subj", "/CN=127.0.0.1",
            "-addext", "subjectAltName=IP:127.0.0.1",
        ],
        check=True,
        capture_output=True,
        text=True,
        timeout=30,
    )
    return cert, key


class _LocalR2AndCDN:
    """In-memory HTTPS S3/R2 endpoint (/<bucket>/<key>) and CDN (/cdn/<key>)."""

    def __init__(self, cert: Path, key: Path) -> None:
        self.objects: dict[str, tuple[bytes, str, str]] = {}
        self.lock = threading.Lock()
        store = self

        class Handler(BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def log_message(self, format: str, *args) -> None:  # noqa: A002
                pass

            def _key_for_path(self) -> tuple[str | None, bool]:
                path = self.path.split("?", 1)[0]
                if path.startswith(f"/{BUCKET}/"):
                    return path[len(f"/{BUCKET}/"):], False
                if path.startswith("/cdn/"):
                    return path[len("/cdn/"):], True
                return None, False

            def _send(self, code: int, body: bytes = b"", headers: dict[str, str] | None = None,
                      *, head_only: bool = False) -> None:
                self.send_response(code)
                for k, v in (headers or {}).items():
                    self.send_header(k, v)
                self.send_header("Content-Length", str(len(body)))
                self.send_header("Connection", "close")
                self.end_headers()
                if not head_only and body:
                    self.wfile.write(body)

            def do_HEAD(self) -> None:  # noqa: N802
                key, _ = self._key_for_path()
                if key is None:
                    self._send(404, head_only=True)
                    return
                with store.lock:
                    entry = store.objects.get(key)
                if entry is None:
                    self._send(404, head_only=True)
                    return
                data, etag, ctype = entry
                self._send(200, data, {"ETag": etag, "Content-Type": ctype}, head_only=True)

            def do_GET(self) -> None:  # noqa: N802
                key, _ = self._key_for_path()
                if key is None:
                    self._send(404)
                    return
                with store.lock:
                    entry = store.objects.get(key)
                if entry is None:
                    self._send(404)
                    return
                data, etag, ctype = entry
                self._send(200, data, {"ETag": etag, "Content-Type": ctype})

            def do_PUT(self) -> None:  # noqa: N802
                key, is_cdn = self._key_for_path()
                if key is None or is_cdn:
                    self._send(403)
                    return
                length = int(self.headers.get("Content-Length", "0"))
                body = self.rfile.read(length) if length else b""
                ctype = self.headers.get("Content-Type", "application/octet-stream")
                if_none = self.headers.get("If-None-Match")
                if_match = self.headers.get("If-Match")
                with store.lock:
                    existing = store.objects.get(key)
                    if if_none == "*" and existing is not None:
                        self._send(412)
                        return
                    if if_match is not None and (existing is None or existing[1] != if_match):
                        self._send(412)
                        return
                    etag = f'"{hashlib.md5(body).hexdigest()}"'  # noqa: S324
                    store.objects[key] = (body, etag, ctype)
                self._send(200, b"", {"ETag": etag})

        self.server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        ctx.load_cert_chain(certfile=str(cert), keyfile=str(key))
        self.server.socket = ctx.wrap_socket(self.server.socket, server_side=True)
        self.port = self.server.server_address[1]
        self.thread = threading.Thread(target=self.server.serve_forever, daemon=True)
        self.thread.start()

    @property
    def r2_endpoint(self) -> str:
        return f"https://127.0.0.1:{self.port}"

    @property
    def feed_base(self) -> str:
        return f"https://127.0.0.1:{self.port}/cdn/nightly-next"

    def put(self, key: str, body: bytes, ctype: str = "application/json") -> None:
        etag = f'"{hashlib.md5(body).hexdigest()}"'  # noqa: S324
        with self.lock:
            self.objects[key] = (body, etag, ctype)

    def delete(self, key: str) -> None:
        with self.lock:
            self.objects.pop(key, None)

    def close(self) -> None:
        self.server.shutdown()
        self.server.server_close()


def _git(repo: Path, *args: str) -> str:
    env = {**os.environ, "GIT_AUTHOR_NAME": "Test", "GIT_AUTHOR_EMAIL": "t@example.invalid",
           "GIT_COMMITTER_NAME": "Test", "GIT_COMMITTER_EMAIL": "t@example.invalid"}
    return subprocess.run(["git", "-C", str(repo), *args], check=True, env=env,
                          capture_output=True, text=True, timeout=30).stdout.strip()


def _parse_kv(path: Path) -> dict[str, str]:
    out: dict[str, str] = {}
    if not path.exists():
        return out
    for line in path.read_text(encoding="utf-8").splitlines():
        if "=" in line and "<<" not in line:
            k, v = line.split("=", 1)
            out[k] = v
    return out


class GitHubBlockedPublishTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp_dir = tempfile.TemporaryDirectory(prefix="cmux-gz-publish-")
        self.addCleanup(self.tmp_dir.cleanup)
        self.tmp = Path(self.tmp_dir.name)
        self.cert, self.key = _make_tls_cert(self.tmp)
        self.r2 = _LocalR2AndCDN(self.cert, self.key)
        self.addCleanup(self.r2.close)

        # Build a local bare mirror + workspace with unreachable GitHub origin.
        self.seed = self.tmp / "seed"
        self.seed.mkdir()
        _git(self.seed, "init", "-q", "-b", "feat-cmux-next")
        (self.seed / ".github").mkdir()
        (self.seed / ".github" / "nightly-known-bad.json").write_text('{"pairs": []}\n', encoding="utf-8")
        (self.seed / "Sources").mkdir()
        (self.seed / "Sources" / "App.swift").write_text("let v = 1\n", encoding="utf-8")
        _git(self.seed, "add", ".")
        _git(self.seed, "commit", "-q", "-m", "chore: initial base")
        self.base_sha = _git(self.seed, "rev-parse", "HEAD")

        (self.seed / "Sources" / "App.swift").write_text("let v = 2\n", encoding="utf-8")
        _git(self.seed, "add", ".")
        _git(self.seed, "commit", "-q", "-m", "feat: add faster tab switching (#99999)")
        self.head_sha = _git(self.seed, "rev-parse", "HEAD")

        self.mirror = self.tmp / "mirror.git"
        subprocess.run(["git", "clone", "-q", "--bare", str(self.seed), str(self.mirror)],
                       check=True, capture_output=True, timeout=30)
        _git(self.mirror, "config", "remote.origin.url", "https://github.com/manaflow-ai/cmux.git")

        self.work = self.tmp / "work"
        subprocess.run(["git", "clone", "-q", str(self.mirror), str(self.work)],
                       check=True, capture_output=True, timeout=30)
        _git(self.work, "remote", "set-url", "origin", "https://github.com/manaflow-ai/cmux.git")
        shutil.copytree(ROOT / "scripts" / "ci", self.work / "scripts" / "ci")
        for rel in ("scripts/cmux-next/fetch-release-notes-span.sh",
                    "scripts/cmux-next/lib/origin-net.sh",
                    "scripts/cmux-next/release-notes.py",
                    "scripts/whats-new/validate.py",
                    "scripts/whats-new/digest.py",
                    "scripts/whats-new/community.py"):
            dst = self.work / rel
            dst.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(ROOT / rel, dst)
        (self.work / ".github").mkdir(exist_ok=True)
        (self.work / ".github" / "release-thanks.json").write_text(
            '{"maintainers": [], "bots": [], "exclude_companies": []}\n', encoding="utf-8")

        # Failing gh shim that records every invocation.
        self.bin_dir = self.tmp / "bin"
        self.bin_dir.mkdir()
        self.gh_log = self.tmp / "gh.calls"
        self.gh_log.write_text("", encoding="utf-8")
        self._install_gh("#!/usr/bin/env bash\necho \"$*\" >> \"$FAKE_GH_LOG\"\necho 'gh blocked by GitHub Zero test' >&2\nexit 1\n")

    def _install_gh(self, body: str) -> None:
        gh = self.bin_dir / "gh"
        gh.write_text(body, encoding="utf-8")
        gh.chmod(gh.stat().st_mode | stat.S_IXUSR)

    def _base_env(self, *, gh_output: Path) -> dict[str, str]:
        env = {k: v for k, v in os.environ.items()
               if k not in ("GH_TOKEN", "GITHUB_TOKEN", "WRITER_TOKEN", "RING_TOKEN", "GITHUB_WORKFLOW_REF")}
        env.update({
            "PATH": f"{self.bin_dir}:{os.environ['PATH']}",
            "FAKE_GH_LOG": str(self.gh_log),
            "HTTPS_PROXY": "http://127.0.0.1:1",
            "HTTP_PROXY": "http://127.0.0.1:1",
            "NO_PROXY": "127.0.0.1,localhost",
            "no_proxy": "127.0.0.1,localhost",
            "SSL_CERT_FILE": str(self.cert),
            "R2_ENDPOINT": self.r2.r2_endpoint,
            "NIGHTLY_NEXT_R2_BUCKET": BUCKET,
            "NIGHTLY_NEXT_R2_PREFIX": PREFIX,
            "NIGHTLY_NEXT_FEED_BASE": self.r2.feed_base,
            "AWS_ACCESS_KEY_ID": "test-access-key",
            "AWS_SECRET_ACCESS_KEY": "test-secret-key",
            "AWS_DEFAULT_REGION": "auto",
            "NIGHTLY_NEXT_SWITCHES_BACKOFF_SECONDS": "0",
            "CMUX_NOTES_GIT_MIRRORS": str(self.mirror),
            "NIGHTLY_KNOWN_BAD_GIT_DIRS": str(self.mirror),
            "NIGHTLY_KNOWN_BAD_GIT_URL": "",
            "GITHUB_REPOSITORY": "manaflow-ai/cmux",
            "GITHUB_WORKSPACE": str(self.work),
            "GITHUB_OUTPUT": str(gh_output),
            "GITHUB_STEP_SUMMARY": str(self.tmp / "summary.md"),
            "RUNNER_TEMP": str(self.tmp / "runner-temp"),
            "PUBLISH_TOOLING": str(self.work / "scripts"),
            "TRACK": "nightly-next",
            "NIGHTLY_TRACK": "nightly-next",
            "CHANNEL": "nightly-next",
            "CHANNEL_RELEASE_TAG": "nightly-next",
            "CHANNEL_DMG_PREFIX": "cmux-nightly-next-macos",
            "NIGHTLY_FEEDS": "appcast-arm64.xml",
            "NIGHTLY_BUILD": "9000101",
            "NOTES_HEAD": self.head_sha,
            "NOTES_BRANCH": "feat-cmux-next",
            "NOTES_APP_NAME": "cmux NIGHTLY",
            "NOTES_BUNDLE_ID": "com.cmuxterm.app.nightly",
            "PUBLISHED_SHA": self.base_sha,
            "SOURCE": "own",
            "BUILD_SHA": self.head_sha,
            "SOURCE_SHA": self.head_sha,
            "WEBVIEW_CHECK": "success",
            "WEBVIEW_CHECK_SHA": self.head_sha,
            "WRITER_TOKEN": "",
            "RING_TOKEN": "",
            "WRITER_READ_BACKOFF_SECONDS": "0",
            "DEV_RING_READ_BACKOFF_SECONDS": "0",
            "RELEASE_POKE_URL": "",
        })
        (self.tmp / "runner-temp").mkdir(exist_ok=True)
        return env

    def _run_step(self, script: str, args: list[str], env: dict[str, str]) -> subprocess.CompletedProcess:
        return subprocess.run(["bash", str(self.work / script), *args],
                              cwd=self.work, env=env, capture_output=True, text=True, timeout=60)

    def test_end_to_end_r2_cdn_publish_with_github_blocked(self) -> None:
        self.r2.put(f"{PREFIX}config/switches.json", json.dumps({"writer": "mac", "dev_ring": "off"}).encode())

        # Stage the signed DMG and generate_appcast output.
        out_dir = self.work / "nightly-out"
        out_dir.mkdir()
        dmg_name = "cmux-nightly-next-macos-arm64-9000101.dmg"
        dmg_bytes = b"fake-signed-notarized-dmg-payload-for-rfd-0265"
        (out_dir / dmg_name).write_bytes(dmg_bytes)
        (out_dir / "appcast-arm64.xml").write_text(
            '<?xml version="1.0" encoding="utf-8"?>\n'
            f'<rss version="2.0" xmlns:sparkle="{SPARKLE_NS}">\n'
            "  <channel>\n"
            "    <title>cmux NIGHTLY</title>\n"
            "    <item>\n"
            "      <title>1.0.0-nightly.9000101</title>\n"
            "      <pubDate>Fri, 05 Dec 2026 02:00:00 +0000</pubDate>\n"
            "      <sparkle:version>9000101</sparkle:version>\n"
            "      <sparkle:channel>cmux-next</sparkle:channel>\n"
            "      <description><![CDATA[Initial]]></description>\n"
            f'      <enclosure url="{GITHUB_PREFIX}{dmg_name}" sparkle:version="9000101" '
            f'sparkle:edSignature="testSig==" length="{len(dmg_bytes)}" type="application/octet-stream" />\n'
            "    </item>\n"
            "  </channel>\n"
            "</rss>\n",
            encoding="utf-8",
        )

        # Step 1: Prepare release notes (local git span; must not call gh release view or nightly_release_notes.py).
        notes_out = self.tmp / "notes.out"
        notes_out.touch()
        res = self._run_step("scripts/ci/nightly-steps/publish-prepare-release-notes.sh", [], self._base_env(gh_output=notes_out))
        self.assertEqual(res.returncode, 0, f"stdout:\n{res.stdout}\nstderr:\n{res.stderr}")
        self.assertEqual(_parse_kv(notes_out).get("published_sha"), self.base_sha)
        notes_calls = self.gh_log.read_text(encoding="utf-8").splitlines()
        for call in notes_calls:
            self.assertNotIn("release view", call)
            self.assertNotIn("/compare/", call)

        # Reset gh log: steps 2..5 must make literally ZERO gh calls.
        self.gh_log.write_text("", encoding="utf-8")

        # Step 2: Live Dev ring switch from R2.
        ring_out = self.tmp / "ring.out"
        ring_out.touch()
        res = self._run_step("scripts/ci/nightly_next_dev_ring.sh", ["--github-output", str(ring_out)],
                             self._base_env(gh_output=ring_out))
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertEqual(_parse_kv(ring_out).get("mode"), "off")

        # Step 3: Final publication gate (R2 writer=mac + local webview verdict + mirror known-bad).
        gate_out = self.tmp / "gate.out"
        gate_out.touch()
        res = self._run_step("scripts/ci/nightly-steps/publish-final-gate.sh", [], self._base_env(gh_output=gate_out))
        self.assertEqual(res.returncode, 0, f"stdout:\n{res.stdout}\nstderr:\n{res.stderr}")
        self.assertNotIn("refused", _parse_kv(gate_out), res.stdout)

        # Step 4: Upload DMG + .signature.json to R2, verify SHA-256 readback + CDN HEAD, rewrite enclosure.
        dl_out = self.tmp / "dl.out"
        dl_out.touch()
        res = self._run_step("scripts/ci/nightly-steps/publish-next-download.sh", [], self._base_env(gh_output=dl_out))
        self.assertEqual(res.returncode, 0, f"stdout:\n{res.stdout}\nstderr:\n{res.stderr}")

        # Step 5: Guard + CAS-write appcast to R2.
        up_out = self.tmp / "up.out"
        up_out.touch()
        res = self._run_step("scripts/ci/nightly-steps/publish-upload-next-appcasts.sh", [], self._base_env(gh_output=up_out))
        self.assertEqual(res.returncode, 0, f"stdout:\n{res.stdout}\nstderr:\n{res.stderr}")
        self.assertEqual(_parse_kv(up_out), {
            "feed_written": "true",
            "feed_current": "true",
            "publication_refused": "false",
        })

        # Steps 2..5 made zero gh calls.
        self.assertEqual(self.gh_log.read_text(encoding="utf-8"), "")

        # Verify served DMG, signature, and appcast directly from our local HTTPS CDN.
        ctx = ssl.create_default_context(cafile=str(self.cert))
        opener = urllib.request.build_opener(urllib.request.ProxyHandler({}), urllib.request.HTTPSHandler(context=ctx))
        with opener.open(f"{self.r2.feed_base}/{dmg_name}", timeout=10) as resp:
            self.assertEqual(resp.read(), dmg_bytes)
        with opener.open(f"{self.r2.feed_base}/{dmg_name}.signature.json", timeout=10) as resp:
            sig = json.loads(resp.read().decode("utf-8"))
            self.assertEqual(sig, {"name": dmg_name, "edSignature": "testSig==", "length": len(dmg_bytes)})
        with opener.open(f"{self.r2.feed_base}/appcast-arm64.xml", timeout=10) as resp:
            feed_xml = resp.read()
        root = ET.fromstring(feed_xml)
        item = root.find("channel/item")
        self.assertIsNotNone(item)
        enclosure_url = item.find("enclosure").attrib["url"]
        self.assertEqual(enclosure_url, f"{self.r2.feed_base}/{dmg_name}")
        self.assertNotIn("github.com", enclosure_url)
        self.assertEqual(item.findtext(f"{{{CMUX_NS}}}sourceCommit"), self.head_sha)
        self.assertEqual(item.findtext(f"{{{CMUX_NS}}}sinceCommit"), self.base_sha)
        self.assertEqual(item.findtext(f"{{{CMUX_NS}}}pullRequests"), "99999")
        self.assertEqual(item.findtext(f"{{{SPARKLE_NS}}}channel"), "cmux-next")

    def test_r2_switches_stand_down_and_dev_ring_on_with_github_blocked(self) -> None:
        self.r2.put(f"{PREFIX}config/switches.json", json.dumps({"writer": "linux", "dev_ring": "on"}).encode())

        ring_out = self.tmp / "ring.out"
        ring_out.touch()
        res = self._run_step("scripts/ci/nightly_next_dev_ring.sh", ["--github-output", str(ring_out)],
                             self._base_env(gh_output=ring_out))
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertEqual(_parse_kv(ring_out).get("mode"), "on")

        gate_out = self.tmp / "gate.out"
        gate_out.touch()
        res = self._run_step("scripts/ci/nightly-steps/publish-final-gate.sh", [], self._base_env(gh_output=gate_out))
        self.assertEqual(res.returncode, 0, res.stderr)
        kv = _parse_kv(gate_out)
        self.assertEqual(kv.get("refused"), "true")
        self.assertNotIn("refusal_reason", kv)
        self.assertIn("Publication stood down", res.stdout)
        self.assertEqual(self.gh_log.read_text(encoding="utf-8"), "")

    def test_known_bad_list_from_mirror_holds_build_with_github_blocked(self) -> None:
        self.r2.put(f"{PREFIX}config/switches.json", json.dumps({"writer": "mac", "dev_ring": "off"}).encode())
        # Commit a real fix after head_sha, then list (head_sha, fix_sha) in the mirror's feat-cmux-next branch.
        (self.seed / "Sources" / "App.swift").write_text("let v = 3\n", encoding="utf-8")
        _git(self.seed, "add", "Sources/App.swift")
        _git(self.seed, "commit", "-q", "-m", "fix: repair regression after head_sha")
        fix_sha = _git(self.seed, "rev-parse", "HEAD")
        (self.seed / ".github" / "nightly-known-bad.json").write_text(
            json.dumps({"pairs": [{"bad": self.head_sha, "fix": fix_sha, "note": "mirror-test"}]}),
            encoding="utf-8",
        )
        _git(self.seed, "add", ".github/nightly-known-bad.json")
        _git(self.seed, "commit", "-q", "-m", "ci: list known-bad commit")
        subprocess.run(["git", "-C", str(self.seed), "push", "-q", str(self.mirror), "feat-cmux-next:feat-cmux-next"],
                       check=True, capture_output=True, timeout=30)

        gate_out = self.tmp / "gate.out"
        gate_out.touch()
        res = self._run_step("scripts/ci/nightly-steps/publish-final-gate.sh", [], self._base_env(gh_output=gate_out))
        self.assertEqual(res.returncode, 0, res.stderr)
        kv = _parse_kv(gate_out)
        self.assertEqual(kv.get("refused"), "true", res.stdout)
        self.assertNotIn("refusal_reason", kv)
        self.assertIn("mirror-test", res.stdout)
        self.assertEqual(self.gh_log.read_text(encoding="utf-8"), "")

    def test_r2_switches_404_falls_back_to_github_actions_variables(self) -> None:
        self.r2.delete(f"{PREFIX}config/switches.json")
        self._install_gh(
            "#!/usr/bin/env bash\n"
            "echo \"$*\" >> \"$FAKE_GH_LOG\"\n"
            "case \"$*\" in\n"
            "  *NIGHTLY_NEXT_DEV_RING*) echo on ;;\n"
            "  *NIGHTLY_NEXT_WRITER*) echo mac ;;\n"
            "  *) exit 1 ;;\n"
            "esac\n"
        )
        ring_out = self.tmp / "ring.out"
        ring_out.touch()
        env = self._base_env(gh_output=ring_out)
        env["RING_TOKEN"] = "app-token"
        res = self._run_step("scripts/ci/nightly_next_dev_ring.sh", ["--github-output", str(ring_out)], env)
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertEqual(_parse_kv(ring_out).get("mode"), "on")

        gate_out = self.tmp / "gate.out"
        gate_out.touch()
        env = self._base_env(gh_output=gate_out)
        env["WRITER_TOKEN"] = "app-token"
        res = self._run_step("scripts/ci/nightly-steps/publish-final-gate.sh", [], env)
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertNotIn("refused", _parse_kv(gate_out), res.stdout)

        calls = self.gh_log.read_text(encoding="utf-8")
        self.assertIn("NIGHTLY_NEXT_DEV_RING", calls)
        self.assertIn("NIGHTLY_NEXT_WRITER", calls)


class WorkflowWiringTests(unittest.TestCase):
    def test_workflow_wires_r2_switches_and_optional_github_mirror(self) -> None:
        jobs = yaml.safe_load(write_out_step_aliases(nightly_text()))["jobs"]
        gh_mirror_if = str(jobs["publish-nightly-next-github"]["if"])
        self.assertIn("vars.NIGHTLY_NEXT_GITHUB_MIRROR != 'off'", gh_mirror_if)

        for job_name in ("publish-nightly", "nightly-next-one", "republish-nightly-deltas"):
            step = next(s for s in jobs[job_name]["steps"] if s.get("name") == "Read the Dev ring switch live")
            self.assertIn("R2_ENDPOINT", step.get("env", {}), job_name)
            self.assertIn("AWS_ACCESS_KEY_ID", step.get("env", {}), job_name)

        for job_name in ("publish-nightly", "nightly-next-one"):
            step = next(s for s in jobs[job_name]["steps"] if s.get("name") == "Final publication gate")
            self.assertIn("R2_ENDPOINT", step.get("env", {}), job_name)
            self.assertIn("AWS_ACCESS_KEY_ID", step.get("env", {}), job_name)


if __name__ == "__main__":
    unittest.main(verbosity=2)
