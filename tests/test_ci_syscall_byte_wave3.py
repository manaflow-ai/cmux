#!/usr/bin/env python3
"""Unit and bit-exactness tests for Syscall & Byte-Level Performance Wave 3."""
from __future__ import annotations

import hashlib
import http.server
import importlib.util
import json
import os
import select
import socket
import subprocess
import sys
import tempfile
import threading
import unittest
import unittest.mock
import urllib.error
import urllib.request
from pathlib import Path
from unittest import mock

import http.server as _hs; _hs.HTTPServer.server_bind = lambda s: (_hs.socketserver.TCPServer.server_bind(s), setattr(s, "server_name", str(s.server_address[0])), setattr(s, "server_port", s.server_address[1])) and None  # no reverse DNS on bind (Local Network prompt): tools/test_python_http_server_no_lookup.py

ROOT = Path(__file__).resolve().parents[1]
REPO_ROOT = ROOT.parent
CI = ROOT / "scripts" / "ci"
TOOLS = REPO_ROOT / "tools"
for entry in (str(CI), str(TOOLS)):
    if entry not in sys.path:
        sys.path.insert(0, entry)

import deadline_http  # noqa: E402
import fast_linux_gate  # noqa: E402
import focused_tests  # noqa: E402
import nightly_next_live_feed_check as live_feed  # noqa: E402
import r2_cas  # noqa: E402
import receipt_signed  # noqa: E402
import swiftpm_prefetch_binary_artifacts as spm_prefetch  # noqa: E402
import ws_check_lints  # noqa: E402


def _load_hyphenated(name: str, path: Path):
    spec = importlib.util.spec_from_file_location(name, path)
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


fleet_test_products = _load_hyphenated("fleet_test_products_wave3", CI / "fleet-test-products.py")
r2_canary_cf = _load_hyphenated("r2_canary_cf_wave3", CI / "r2-canary-cloudflare.py")


class _KeepAliveServer:
    """Local HTTP/1.1 keep-alive test server with TCP_NODELAY and accept/request counters."""

    def __init__(self, handler_fn):
        self.stats = {"accepts": 0, "requests": 0, "lock": threading.Lock()}
        stats = self.stats

        class Server(http.server.ThreadingHTTPServer):
            def get_request(self):
                conn, addr = super().get_request()
                try:
                    conn.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
                except OSError:
                    pass
                with stats["lock"]:
                    stats["accepts"] += 1
                return conn, addr

        class Handler(http.server.BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def log_message(self, fmt, *args):
                return

            def _handle(self):
                with stats["lock"]:
                    stats["requests"] += 1
                clen = int(self.headers.get("Content-Length", "0") or 0)
                req_body = self.rfile.read(clen) if clen > 0 else b""
                status, headers, body = handler_fn(self.command, self.path, dict(self.headers), req_body)
                self.send_response(status)
                has_cl = any(k.lower() == "content-length" for k in headers)
                for k, v in headers.items():
                    self.send_header(k, v)
                if not has_cl:
                    self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                if self.command != "HEAD" and body:
                    self.wfile.write(body)

            do_GET = _handle
            do_HEAD = _handle
            do_POST = _handle
            do_PUT = _handle
            do_DELETE = _handle

        self.server = Server(("127.0.0.1", 0), Handler)
        self.thread = threading.Thread(target=self.server.serve_forever, kwargs={"poll_interval": 0.01}, daemon=True)
        self.thread.start()
        self.url = f"http://127.0.0.1:{self.server.server_address[1]}"

    def stop(self):
        self.server.shutdown()
        self.server.server_close()


class ConnectionPoolRedirectTests(unittest.TestCase):
    def test_follow_redirects_reuses_pool_and_strips_unredirected_auth(self):
        seen_target_headers: list[dict[str, str]] = []

        def target_fn(method, path, headers, body):
            seen_target_headers.append({k.lower(): v for k, v in headers.items()})
            return 200, {"Content-Type": "application/json"}, b'{"ok":true}'

        target = _KeepAliveServer(target_fn)
        self.addCleanup(target.stop)

        def origin_fn(method, path, headers, body):
            if path == "/hop":
                return 302, {"Location": f"{target.url}/dest"}, b""
            return 200, {"Content-Type": "text/plain"}, b"direct"

        origin = _KeepAliveServer(origin_fn)
        self.addCleanup(origin.stop)

        pool = deadline_http.ConnectionPool(max_per_host=4)
        self.addCleanup(pool.close)

        for _ in range(4):
            req = urllib.request.Request(f"{origin.url}/hop")
            req.add_unredirected_header("Authorization", "Bearer secret-token")
            status, body, _ = pool.request(req, 5.0, follow_redirects=True)
            self.assertEqual((status, body), (200, b'{"ok":true}'))

        self.assertEqual(origin.stats["accepts"], 1)
        self.assertEqual(target.stats["accepts"], 1)
        self.assertEqual(len(seen_target_headers), 4)
        for hdrs in seen_target_headers:
            self.assertNotIn("authorization", hdrs)

    def test_stream_follow_redirects_headers_only_drops_body(self):
        def target_fn(method, path, headers, body):
            return 200, {"Content-Length": "123456"}, b"x" * 16

        target = _KeepAliveServer(target_fn)
        self.addCleanup(target.stop)

        def origin_fn(method, path, headers, body):
            return 302, {"Location": f"{target.url}/dmg"}, b""

        origin = _KeepAliveServer(origin_fn)
        self.addCleanup(origin.stop)

        pool = deadline_http.ConnectionPool(max_per_host=4)
        self.addCleanup(pool.close)
        with pool.stream(f"{origin.url}/latest", 5.0, follow_redirects=True) as resp:
            self.assertEqual(resp.status, 200)
            self.assertEqual(resp.headers.get("Content-Length"), "123456")

    def test_post_on_reused_socket_closing_after_consuming_body_is_never_replayed(self):
        """Regression: a POST consumed by the server before socket close must never be auto-replayed; GET recovers."""
        received: list[tuple[str, str, bytes]] = []
        done = threading.Event()
        listener = socket.socket()
        listener.bind(("127.0.0.1", 0))
        listener.listen()
        listener.settimeout(0.05)
        port = listener.getsockname()[1]

        def read_http_req(conn: socket.socket) -> tuple[str, str, bytes] | None:
            buf = b""
            while b"\r\n\r\n" not in buf:
                chunk = conn.recv(65536)
                if not chunk:
                    return None
                buf += chunk
            head, _, body = buf.partition(b"\r\n\r\n")
            first_line = head.split(b"\r\n", 1)[0].decode("latin1")
            method, path, _ = first_line.split(" ", 2)
            clen = 0
            for line in head.split(b"\r\n")[1:]:
                k, _, v = line.partition(b":")
                if k.strip().lower() == b"content-length":
                    clen = int(v.strip() or 0)
            while len(body) < clen:
                chunk = conn.recv(65536)
                if not chunk:
                    break
                body += chunk
            return method, path, body

        def serve():
            while not done.is_set():
                try:
                    conn, _ = listener.accept()
                except OSError:
                    continue
                def handle(sock: socket.socket):
                    with sock:
                        sock.settimeout(2.0)
                        while not done.is_set():
                            try:
                                parsed = read_http_req(sock)
                            except OSError:
                                return
                            if parsed is None:
                                return
                            method, path, body = parsed
                            received.append((method, path, body))
                            if path == "/prime":
                                sock.sendall(b"HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok")
                            elif path == "/drop-post":
                                # Consumed the POST body; close without sending any response.
                                return
                            elif path == "/drop-get-once":
                                # Drop first attempt on reused socket; succeed on retry.
                                if sum(1 for _, p, _ in received if p == "/drop-get-once") == 1:
                                    return
                                sock.sendall(b"HTTP/1.1 200 OK\r\nContent-Length: 9\r\n\r\nrecovered")
                            else:
                                sock.sendall(b"HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\n\r\n")
                threading.Thread(target=handle, args=(conn,), daemon=True).start()

        t = threading.Thread(target=serve, daemon=True)
        t.start()
        def stop():
            done.set()
            t.join(2)
            listener.close()
        self.addCleanup(stop)

        base = f"http://127.0.0.1:{port}"
        pool = deadline_http.ConnectionPool(max_per_host=4)
        self.addCleanup(pool.close)

        # 1. Prime pool with a GET so the next POST reuses the pooled socket.
        self.assertEqual(pool.request(f"{base}/prime", 5.0)[:2], (200, b"ok"))
        post_req = urllib.request.Request(f"{base}/drop-post", data=b'{"op":"record"}', method="POST")
        with self.assertRaises(OSError):
            pool.request(post_req, 5.0, follow_redirects=True, raise_errors=True)
        post_hits = [r for r in received if r[1] == "/drop-post"]
        self.assertEqual(len(post_hits), 1, f"POST must not be replayed after server consumed it: {post_hits!r}")

        # Same guarantee for ConnectionPool.stream() on POST:
        received.clear()
        self.assertEqual(pool.request(f"{base}/prime", 5.0)[:2], (200, b"ok"))
        with self.assertRaises(OSError):
            with pool.stream(post_req, 5.0, follow_redirects=True, raise_errors=True):
                pass
        self.assertEqual(len([r for r in received if r[1] == "/drop-post"]), 1)

        # 2. Control: GET on a dropped reused socket transparently recovers on a fresh socket.
        received.clear()
        self.assertEqual(pool.request(f"{base}/prime", 5.0)[:2], (200, b"ok"))
        self.assertEqual(pool.request(f"{base}/drop-get-once", 5.0)[:2], (200, b"recovered"))
        self.assertEqual(len([r for r in received if r[1] == "/drop-get-once"]), 2)

    def test_connection_pool_evicts_server_closed_idle_socket_before_post(self):
        """A server that answers HTTP/1.1 204 without Connection: close and immediately closes the socket
        must not cause a subsequent POST on the pooled client to fail with BrokenPipeError."""
        listener = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        listener.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        listener.bind(("127.0.0.1", 0))
        port = listener.getsockname()[1]
        listener.listen(8)
        accepts = 0
        done = threading.Event()
        closed = threading.Event()

        def serve():
            nonlocal accepts
            listener.settimeout(0.2)
            while not done.is_set():
                try:
                    conn, _ = listener.accept()
                except socket.timeout:
                    continue
                except OSError:
                    break
                accepts += 1
                with conn:
                    conn.settimeout(2.0)
                    buf = b""
                    while b"\r\n\r\n" not in buf:
                        chunk = conn.recv(4096)
                        if not chunk:
                            break
                        buf += chunk
                    # HTTP/1.1 204 without Connection: close, then immediately close the socket.
                    conn.sendall(b"HTTP/1.1 204 No Content\r\nContent-Length: 0\r\n\r\n")
                closed.set()

        t = threading.Thread(target=serve, daemon=True)
        t.start()

        def stop():
            done.set()
            t.join(2)
            listener.close()

        self.addCleanup(stop)
        base = f"http://127.0.0.1:{port}"
        pool = deadline_http.ConnectionPool(max_per_host=4)
        self.addCleanup(pool.close)

        req1 = urllib.request.Request(f"{base}/dispatch", data=b"{}", method="POST")
        self.assertEqual(pool.request(req1, 5.0)[0], 204)
        self.assertTrue(closed.wait(2.0))
        # Wait until the peer FIN reaches our idle socket so poll(0) sees POLLIN deterministically.
        with pool._lock:
            idle = list(pool._idle.values())
        if idle and idle[0]:
            sock = idle[0][0][0].sock
            if sock is not None:
                poller = select.poll()
                poller.register(sock.fileno(), select.POLLIN)
                poller.poll(2000)

        req2 = urllib.request.Request(f"{base}/dispatch", data=b"{}", method="POST")
        self.assertEqual(pool.request(req2, 5.0)[0], 204)
        self.assertEqual(accepts, 2)
        self.assertEqual(pool.stats()["reused"], 0)

    def test_cmux_next_tree_notify_follows_artifact_redirect_without_token(self):
        import cmux_next_tree_notify as notify

        blob_auths: list[str | None] = []

        def blob_fn(method, path, headers, body):
            lowered = {k.lower(): v for k, v in headers.items()}
            blob_auths.append(lowered.get("authorization"))
            return 200, {}, b"zip-payload"

        blob_srv = _KeepAliveServer(blob_fn)
        self.addCleanup(blob_srv.stop)

        def api_fn(method, path, headers, body):
            if path == "/artifact/zip":
                return 302, {"Location": f"{blob_srv.url}/signed-blob"}, b""
            return 404, {}, b""

        api_srv = _KeepAliveServer(api_fn)
        self.addCleanup(api_srv.stop)

        gh = notify.GitHub("secret-tok", api_srv.url)
        self.assertEqual(gh.download(f"{api_srv.url}/artifact/zip"), b"zip-payload")
        self.assertEqual(blob_auths, [None])

    def test_post_307_308_not_replayed_head_303_preserved_and_redirect_limit_consistent(self):
        target_hits: list[tuple[str, str, bytes]] = []

        def target_fn(method, path, headers, body):
            target_hits.append((method, path, body))
            return 200, {"Content-Type": "text/plain"}, b"target"

        target = _KeepAliveServer(target_fn)
        self.addCleanup(target.stop)

        def origin_fn(method, path, headers, body):
            if path == "/p307":
                return 307, {"Location": f"{target.url}/cross"}, b"redir307"
            if path == "/p308":
                return 308, {"Location": f"{origin.url}/same"}, b"redir308"
            if path == "/head303":
                return 303, {"Location": f"{target.url}/after303"}, b""
            if path == "/loop":
                return 302, {"Location": f"{origin.url}/loop"}, b"looping"
            return 200, {}, b"ok"

        origin = _KeepAliveServer(origin_fn)
        self.addCleanup(origin.stop)

        pool = deadline_http.ConnectionPool(max_per_host=4)
        self.addCleanup(pool.close)

        # POST 307 (cross-origin) and POST 308 (same-origin) must NEVER be replayed:
        for path, code in (("/p307", 307), ("/p308", 308)):
            req = urllib.request.Request(f"{origin.url}{path}", data=b'{"secret":1}', method="POST")
            status, body, _ = pool.request(req, 5.0, follow_redirects=True, raise_errors=False)
            self.assertEqual(status, code)
            with self.assertRaises(urllib.error.HTTPError) as ctx:
                pool.request(req, 5.0, follow_redirects=True, raise_errors=True)
            self.assertEqual(ctx.exception.code, code)
            with self.assertRaises(urllib.error.HTTPError) as sctx:
                with pool.stream(req, 5.0, follow_redirects=True, raise_errors=True):
                    pass
            self.assertEqual(sctx.exception.code, code)
        self.assertEqual(target_hits, [], "POST 307/308 must never forward body to redirect target")

        # HEAD on 303 must preserve HEAD (not convert to GET):
        head_req = urllib.request.Request(f"{origin.url}/head303", method="HEAD")
        status, body, _ = pool.request(head_req, 5.0, follow_redirects=True)
        self.assertEqual((status, body), (200, b""))
        self.assertEqual(target_hits, [("HEAD", "/after303", b"")])

        # Redirect limit exceeded is consistent across request() and stream():
        status, _, _ = pool.request(f"{origin.url}/loop", 5.0, follow_redirects=True, raise_errors=False)
        self.assertEqual(status, 302)
        with pool.stream(f"{origin.url}/loop", 5.0, follow_redirects=True, raise_errors=False) as resp:
            self.assertEqual(resp.status, 302)
        with self.assertRaises(urllib.error.HTTPError) as rctx:
            pool.request(f"{origin.url}/loop", 5.0, follow_redirects=True, raise_errors=True)
        self.assertEqual(rctx.exception.code, 302)
        with self.assertRaises(urllib.error.HTTPError) as sctx:
            with pool.stream(f"{origin.url}/loop", 5.0, follow_redirects=True, raise_errors=True):
                pass
        self.assertEqual(sctx.exception.code, 302)


class MigratedKeepAliveScriptTests(unittest.TestCase):
    def test_nightly_live_feed_check_reuses_socket_and_honors_urlopen_patch(self):
        xml_body = (
            '<?xml version="1.0"?><rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">'
            "<channel><item><sparkle:version>42</sparkle:version>"
            '<enclosure url="URL_PLACEHOLDER" length="987654321"/></item></channel></rss>'
        )

        def handler(method, path, headers, body):
            if path.startswith("/appcast.xml"):
                return 200, {"Content-Type": "application/xml"}, xml_body.encode("utf-8")
            if path == "/enclosure.dmg" and method == "HEAD":
                return 200, {"Content-Length": "987654321"}, b""
            if path == "/nohead.dmg" and method == "HEAD":
                return 405, {}, b""
            if path == "/nohead.dmg" and method == "GET":
                return 200, {"Content-Length": "55555"}, b"a" * 32
            return 404, {}, b""

        srv = _KeepAliveServer(handler)
        self.addCleanup(srv.stop)
        live_feed._HTTP_POOL.close()
        self.addCleanup(live_feed._HTTP_POOL.close)

        text = live_feed.fetch(f"{srv.url}/appcast.xml")
        self.assertIn("<sparkle:version>42</sparkle:version>", text)
        self.assertEqual(live_feed.probe_once(f"{srv.url}/enclosure.dmg"), (200, 987654321))
        # Both fetch() and HEAD probe_once() share the single pooled keep-alive socket!
        self.assertEqual(srv.stats["accepts"], 1)
        # Fallback to headers-only GET when HEAD returns 405:
        self.assertEqual(live_feed.probe_once(f"{srv.url}/nohead.dmg"), (200, 55555))

        # Cross-repo test compatibility: patching live_feed.urllib.request.urlopen still works.
        class FakeResp:
            status = 200
            headers = {"Content-Length": "777"}

            def __enter__(self):
                return self

            def __exit__(self, *a):
                return False

            def read(self):
                return b"patched-xml"

        with mock.patch.object(live_feed.urllib.request, "urlopen", return_value=FakeResp()):
            self.assertEqual(live_feed.fetch("https://example.invalid/feed.xml"), "patched-xml")
            self.assertEqual(live_feed.probe_once("https://example.invalid/app.dmg"), (200, 777))

    def test_fleet_test_products_fetch_client_reuses_socket_and_relocate_matches(self):
        client_py = b"#!/usr/bin/env python3\nprint('ok')\n"
        helper_py = b"VALUE = 1\n"
        manifest = {
            "files": {
                "ci-client.py": hashlib.sha256(client_py).hexdigest(),
                "helper.py": hashlib.sha256(helper_py).hexdigest(),
            }
        }

        def handler(method, path, headers, body):
            if path == "/v1/client/manifest":
                return 200, {"Content-Type": "application/json"}, json.dumps(manifest).encode("utf-8")
            if path == "/v1/client/files/ci-client.py":
                return 200, {}, client_py
            if path == "/v1/client/files/helper.py":
                return 200, {}, helper_py
            return 404, {}, b""

        srv = _KeepAliveServer(handler)
        self.addCleanup(srv.stop)
        fleet_test_products._HTTP_POOL.close()
        self.addCleanup(fleet_test_products._HTTP_POOL.close)

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp) / "client"
            got = fleet_test_products.fetch_client(srv.url, root)
            self.assertEqual(got, root / "ci-client.py")
            self.assertEqual((root / "ci-client.py").read_bytes(), client_py)
            self.assertEqual((root / "helper.py").read_bytes(), helper_py)
            self.assertEqual(srv.stats["requests"], 3)
            self.assertLessEqual(srv.stats["accepts"], 2)

            stage = Path(tmp) / "stage"
            (stage / "sub").mkdir(parents=True)
            (stage / "plain.txt").write_bytes(b"hello /old/root/path world")
            (stage / "unchanged.txt").write_bytes(b"nothing to change")
            ro = stage / "sub" / "bin"
            ro.write_bytes(b"\xcf\xfa\xed\xfe/old/root/path\x00")
            os.chmod(ro, 0o444)
            os.symlink(stage / "plain.txt", stage / "link.txt")
            edited, machos = fleet_test_products.relocate(stage, b"/old/root/path", b"/new/root/path")
            self.assertEqual(edited, 2)
            self.assertEqual(machos, [ro])
            self.assertEqual((stage / "plain.txt").read_bytes(), b"hello /new/root/path world")
            self.assertEqual(ro.read_bytes(), b"\xcf\xfa\xed\xfe/new/root/path\x00")
            self.assertEqual(ro.stat().st_mode & 0o777, 0o444)

    def test_receipt_signed_and_fast_linux_gate_reuse_keepalive_socket(self):
        def handler(method, path, headers, body):
            if path.startswith("/oidc"):
                return 200, {"Content-Type": "application/json"}, b'{"value":"tok-123"}'
            if path == "/receipt" and method == "POST":
                return 200, {"Content-Type": "application/json"}, b'{"hit":true,"input_key":"k1"}'
            if path == "/receipt-err" and method == "POST":
                return 403, {"Content-Type": "application/json"}, b'{"reason":"forbidden-custom"}'
            if path == "/jobs?page=1":
                return (
                    200,
                    {"Content-Type": "application/json", "Link": f'<{srv.url}/jobs?page=2>; rel="next"'},
                    b'{"jobs":[{"name":"a"}]}',
                )
            if path == "/jobs?page=2":
                return 200, {"Content-Type": "application/json"}, b'{"jobs":[{"name":"b"}]}'
            return 404, {}, b""

        srv = _KeepAliveServer(handler)
        self.addCleanup(srv.stop)
        receipt_signed._HTTP_POOL.close()
        fast_linux_gate._HTTP_POOL.close()
        self.addCleanup(receipt_signed._HTTP_POOL.close)
        self.addCleanup(fast_linux_gate._HTTP_POOL.close)

        tok = receipt_signed.oidc_token(
            {"ACTIONS_ID_TOKEN_REQUEST_URL": f"{srv.url}/oidc?x=1", "ACTIONS_ID_TOKEN_REQUEST_TOKEN": "t"}
        )
        self.assertEqual(tok, "tok-123")
        ans = receipt_signed.ask("lookup", "lint", tok, endpoint=f"{srv.url}/receipt")
        self.assertEqual(ans, {"hit": True, "input_key": "k1"})
        err = receipt_signed.ask("lookup", "lint", tok, endpoint=f"{srv.url}/receipt-err")
        self.assertEqual(err, {"reason": "forbidden-custom", "hit": False})
        self.assertEqual(srv.stats["accepts"], 1)

        jobs = fast_linux_gate._read_jobs(urllib.request.Request(f"{srv.url}/jobs?page=1"))
        self.assertEqual(jobs, [{"name": "a"}, {"name": "b"}])
        self.assertEqual(srv.stats["accepts"], 2)  # 1 socket for receipt_signed pool + 1 socket for fast_linux_gate pool


class SyscallBatchAndScandirTests(unittest.TestCase):
    def setUp(self):
        env_p = unittest.mock.patch.dict(os.environ, {"GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1"})
        env_p.start()
        self.addCleanup(env_p.stop)

    def test_ws_check_lints_batched_added_lines_matches_per_file_git_diff(self):
        with tempfile.TemporaryDirectory() as tmp:
            repo = Path(tmp)
            def git(*args):
                return subprocess.run(["git", "-c", "core.hooksPath=/dev/null", "-C", str(repo), *args], check=True, text=True, capture_output=True)

            git("init", "-q")
            git("config", "user.email", "test@example.com")
            git("config", "user.name", "Test")
            (repo / "a.py").write_text("x = 1\n", encoding="utf-8")
            (repo / "b.py").write_text("y = 1\nz = 2\n", encoding="utf-8")
            (repo / "sub").mkdir()
            (repo / "sub" / "space name.py").write_text("s = 1\n", encoding="utf-8")
            git("add", ".")
            git("commit", "-q", "-m", "base")
            base = git("rev-parse", "HEAD").stdout.strip()

            (repo / "a.py").write_text("x = 1\nx = 2\n", encoding="utf-8")
            (repo / "b.py").write_text("y = 99\nz = 2\nw = 3\n", encoding="utf-8")
            (repo / "sub" / "space name.py").write_text("s = 1\nt = 2\n", encoding="utf-8")
            (repo / "new_untracked.py").write_text("line1\nline2\n", encoding="utf-8")

            files = ["a.py", "b.py", "sub/space name.py", "new_untracked.py", "missing.py"]
            got = ws_check_lints.added_lines(repo, base, files)
            # Compare against legacy per-file git diff returning {path: set[int]}
            untracked = set(git("ls-files", "--others", "--exclude-standard").stdout.split("\n"))
            expected = {}
            for path in files:
                if path in untracked:
                    n = len((repo / path).read_text(encoding="utf-8", errors="replace").splitlines())
                    expected[path] = set(range(1, n + 2))
                    continue
                hunks = git("diff", "-U0", base, "--", path).stdout
                lines: set[int] = set()
                for m in ws_check_lints._HUNK_RE.finditer(hunks):
                    s_line, count = int(m.group(1)), int(m.group(2) or 1)
                    lines |= set(range(s_line, s_line + count))
                if lines:
                    expected[path] = lines
            self.assertEqual(got, expected)

    def test_r2_cas_runner_worker_pid_matches_ancestor_walk(self):
        # Verify current process walk returns None or a valid int without crashing, and mock /proc vs ps fallback.
        got = r2_cas.runner_worker_pid(os.getpid())
        self.assertTrue(got is None or isinstance(got, int))

        # Verify monkeypatched run_bounded fallback still works identically (test compatibility).
        table = {
            "100": "50 python3 child.py",
            "50": "10 /opt/runner/Runner.Worker run",
        }
        def fake_run(cmd, timeout=5.0, **kwargs):
            pid = cmd[-1]
            return subprocess.CompletedProcess(cmd, 0, stdout=table[pid] + "\n", stderr="")

        with mock.patch.object(r2_cas, "run_bounded", fake_run):
            self.assertEqual(r2_cas.runner_worker_pid(100), 50)

    def test_swiftpm_prefetch_cat_file_batch_sha256_graph_digest_and_link_into_cache(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            # Test sha256 + link_into_cache
            payload = os.urandom(512 * 1024 + 13)
            digest = hashlib.sha256(payload).hexdigest()
            src = root / f"{digest}.zip"
            src.write_bytes(payload)
            self.assertEqual(spm_prefetch.sha256(src), digest)

            cache_dir = root / "cache"
            url = "https://example.invalid/releases/download/v1/demo.zip"
            entry = spm_prefetch.link_into_cache(src, cache_dir, url)
            self.assertTrue(entry.is_file())
            self.assertEqual(os.stat(src).st_ino, os.stat(entry).st_ino)
            # Second call is a no-op fast path (same inode & size)
            entry2 = spm_prefetch.link_into_cache(src, cache_dir, url)
            self.assertEqual(entry2, entry)
            self.assertEqual(os.stat(src).st_ino, os.stat(entry2).st_ino)

            # Test graph_digest + pin_manifest_blobs in a real git repo
            repo = root / "repo"
            repo.mkdir()
            def git(*args):
                return subprocess.run(["git", "-c", "core.hooksPath=/dev/null", "-C", str(repo), *args], check=True, text=True, capture_output=True)

            git("init", "-q")
            git("config", "user.email", "t@example.com")
            git("config", "user.name", "T")
            (repo / "Package.swift").write_text("// default manifest\n", encoding="utf-8")
            (repo / "Package@swift-5.9.swift").write_text("// swift 5.9 manifest\n", encoding="utf-8")
            (repo / "Package@swift-6.0.swift").write_text("// swift 6.0 manifest\n", encoding="utf-8")
            (repo / "Package.resolved").write_text('{"pins":[]}\n', encoding="utf-8")
            git("add", ".")
            git("commit", "-q", "-m", "init")
            sha = git("rev-parse", "HEAD").stdout.strip()

            batched = spm_prefetch.pin_manifest_blobs(["git", "-C", str(repo)], sha, dict(os.environ))
            self.assertEqual(
                batched,
                {
                    "Package.swift": b"// default manifest\n",
                    "Package@swift-5.9.swift": b"// swift 5.9 manifest\n",
                    "Package@swift-6.0.swift": b"// swift 6.0 manifest\n",
                },
            )
            gd1 = spm_prefetch.graph_digest([repo], dict(os.environ))
            self.assertEqual(len(gd1), 64)

    def test_focused_tests_scandir_swift_imports_and_web_browser_cache(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            pkg = root / "Packages" / "Demo"
            (pkg / "Tests" / "DemoTests" / "Sub").mkdir(parents=True)
            (pkg / "Tests" / "DemoTests" / "A.swift").write_text("import Foundation\n@testable import CoreMod\n", encoding="utf-8")
            (pkg / "Tests" / "DemoTests" / "Sub" / "B.swift").write_text("let x = 1\n", encoding="utf-8")
            (pkg / "Package.swift").write_text(
                'let p = Package(targets: [.testTarget(name: "DemoTests", dependencies: ["CoreMod"])])\n',
                encoding="utf-8",
            )
            sw = focused_tests.SwiftTests(root)
            self.assertEqual(sw.imports("Packages/Demo"), {"DemoTests": {"Foundation", "CoreMod"}})

            (root / "tests").mkdir()
            (root / "tests" / "test_alpha.py").write_text("print(1)\n", encoding="utf-8")
            (root / "tests" / "helper.py").write_text("print(2)\n", encoding="utf-8")
            self.assertEqual(focused_tests.python_tests(root), {"tests/test_alpha.py": "print(1)\n"})


class Wave154AdoptShadowAndReceiptParallelTests(unittest.TestCase):
    @staticmethod
    def _load(mod_name: str, filename: str):
        import importlib.util as _iu

        spec = _iu.spec_from_file_location(mod_name, ROOT / "scripts" / "ci" / filename)
        assert spec and spec.loader
        mod = _iu.module_from_spec(spec)
        sys.modules[mod_name] = mod
        spec.loader.exec_module(mod)
        return mod

    def test_adopt_cmux_tui_commit_overlaps_metadata_and_downloads_binaries_concurrently(self):
        adopt_mod = self._load("wave154_adopt_cmux_tui", "adopt_cmux_tui_commit.py")
        sha = "a" * 40
        tree_key = "b" * 40
        pub = "c" * 40
        bin1 = b"binary-one-bytes"
        bin2 = b"binary-two-bytes"
        d1 = hashlib.sha256(bin1).hexdigest()
        d2 = hashlib.sha256(bin2).hexdigest()
        base = adopt_mod.BASE
        tree = f"{base}/tree/{tree_key}"

        meta_barrier = threading.Barrier(2)
        manifest_barrier = threading.Barrier(2)
        bin_barrier = threading.Barrier(2)

        objects = {
            f"{tree}/completion.json": json.dumps({"key": tree_key}).encode(),
            f"{tree}/source.json": json.dumps({"key": tree_key, "commit": pub}).encode(),
            f"{base}/{pub}/manifest.json": json.dumps({
                "commit": pub,
                "sourceCommit": pub,
                "binaries": {"cmux-tui-a": d1, "cmux-tui-b": d2},
            }).encode(),
            f"{base}/{pub}/cmux-tui-a": bin1,
            f"{base}/{pub}/cmux-tui-b": bin2,
        }

        def fake_fetch(url: str) -> bytes:
            if url in (f"{tree}/completion.json", f"{tree}/source.json"):
                meta_barrier.wait(timeout=5.0)
            elif url in (f"{base}/{pub}/manifest.json", f"{tree}/completion-linux-aarch64.json"):
                manifest_barrier.wait(timeout=5.0)
                if url.endswith("completion-linux-aarch64.json"):
                    raise adopt_mod.NotPublished("404")
            elif url in (f"{base}/{pub}/cmux-tui-a", f"{base}/{pub}/cmux-tui-b"):
                bin_barrier.wait(timeout=5.0)
            return objects[url]

        with tempfile.TemporaryDirectory() as tmp:
            out = Path(tmp) / "adopted"
            manifest = adopt_mod.adopt(
                sha,
                tree_key,
                out,
                commit_time="2026-12-30T00:00:00+00:00",
                run_url="https://github.com/manaflow-ai/cmux/actions/runs/1",
                fetch=fake_fetch,
            )
            self.assertEqual(manifest["commit"], sha)
            self.assertEqual((out / "cmux-tui-a").read_bytes(), bin1)
            self.assertEqual((out / "cmux-tui-b").read_bytes(), bin2)

    def test_cmux_tui_tree_linux_streams_and_hashes_binaries_concurrently(self):
        import types

        ttl = self._load("wave154_cmux_tui_tree_linux", "cmux_tui_tree_linux.py")
        b1, b2 = b"arm64-main-bin" * 2048, b"arm64-host-bin" * 2048
        fake_pub = types.SimpleNamespace(
            companion_names=lambda _arch: ("cmux-tui-app-host-aarch64-unknown-linux-musl",),
            ACPMUX_NAMES=(),
            RELEASE_NAMES=("cmux-tui-aarch64-unknown-linux-musl",),
        )
        barrier = threading.Barrier(2)
        real_hash = ttl._sha256_file

        def synced_hash(path: Path) -> str:
            barrier.wait(timeout=5.0)
            return real_hash(path)

        with tempfile.TemporaryDirectory() as tmp:
            assets = Path(tmp)
            (assets / "cmux-tui-aarch64-unknown-linux-musl").write_bytes(b1)
            (assets / "cmux-tui-app-host-aarch64-unknown-linux-musl").write_bytes(b2)
            with mock.patch.object(ttl, "_publisher", return_value=fake_pub), \
                    mock.patch.object(ttl, "_sha256_file", side_effect=synced_hash):
                manifest = ttl.addon_manifest(assets, "a" * 40)
        self.assertEqual(
            manifest["binaries"],
            {
                "cmux-tui-aarch64-unknown-linux-musl": hashlib.sha256(b1).hexdigest(),
                "cmux-tui-app-host-aarch64-unknown-linux-musl": hashlib.sha256(b2).hexdigest(),
            },
        )

    def test_pr_context_shadow_overlaps_runs_and_checks_and_parallelizes_shas(self):
        pcs = self._load("wave154_pr_context_shadow", "pr_context_shadow.py")
        inner_barrier = threading.Barrier(2)

        def fake_gh_json(args: list[str]):
            inner_barrier.wait(timeout=5.0)
            if "/actions/runs?" in args[0]:
                return {"workflow_runs": [{"check_suite_id": 1, "path": "w.yml"}]}
            return {"check_runs": [{"name": "a", "conclusion": "success", "check_suite": {"id": 1}}]}

        with mock.patch.object(pcs, "gh_json", side_effect=fake_gh_json):
            row = pcs.head("o/r", "1" * 40)
        self.assertEqual(row["ran"], 1)

        sha_barrier = threading.Barrier(2)

        def fake_head(_repo: str, sha: str) -> dict:
            sha_barrier.wait(timeout=5.0)
            return {
                "sha": sha, "created": 1, "skipped": 0, "ran": 1,
                "whole_run_skipped": 0, "whole_runs": 0, "inner_skipped": 0,
                "other_skipped": 0, "would_create": 1, "skipped_by_workflow": {},
            }

        with mock.patch.object(pcs, "head", side_effect=fake_head), mock.patch("builtins.print") as mp:
            rc = pcs.main(["heads", "--repo", "o/r", "1" * 40, "2" * 40])
        self.assertEqual(rc, 0)
        self.assertEqual(json.loads(mp.call_args_list[0][0][0])["sha"], "1" * 40)
        self.assertEqual(json.loads(mp.call_args_list[1][0][0])["sha"], "2" * 40)

    def test_receipt_shadow_rate_reuses_pool_and_fetches_verdicts_concurrently(self):
        rsr = self._load("wave154_receipt_shadow_rate", "receipt_shadow_rate.py")

        def feed_handler(method, path, headers, body):
            if "since=100" in path:
                payload = {"records": [{"id": 1, "attempt": 1, "workflow": rsr.WORKFLOW, "job": rsr.JOB, "at": "2026-12-30T00:02:00Z", "seconds": 60}], "more": True}
            else:
                payload = {"records": [{"id": 2, "attempt": 1, "workflow": rsr.WORKFLOW, "job": rsr.JOB, "at": "2026-12-30T00:03:00Z", "seconds": 120}], "more": False}
            return 200, {"Content-Type": "application/json"}, json.dumps(payload).encode()

        srv = _KeepAliveServer(feed_handler)
        self.addCleanup(srv.stop)
        rsr._HTTP_POOL.close()
        self.addCleanup(rsr._HTTP_POOL.close)

        with mock.patch.object(rsr, "FEED", f"{srv.url}/records"):
            got = rsr.jobs("o/r", 100)
        self.assertEqual(len(got), 2)
        self.assertEqual(srv.stats["accepts"], 1)

        verdict_barrier = threading.Barrier(2)

        def fake_verdict(_repo: str, job_id: int) -> str:
            verdict_barrier.wait(timeout=5.0)
            return "true" if job_id == 1 else "false"

        with mock.patch.object(rsr, "jobs", return_value=got), \
                mock.patch.object(rsr, "verdict", side_effect=fake_verdict), \
                mock.patch("builtins.print") as mp:
            rc = rsr.main(["--since", "2026-12-30T00:00:00Z", "--repo", "o/r"])
        self.assertEqual(rc, 0)
        summary = json.loads(mp.call_args[0][0])
        self.assertEqual((summary["eligible"], summary["would_skip"]), (2, 1))

    def test_next_closes_issues_reads_multiple_issues_concurrently(self):
        nci = self._load("wave154_next_closes_issues", "next_closes_issues.py")
        barrier = threading.Barrier(2)
        closed_order = []

        class FakeGH:
            def issue(self, number: int):
                barrier.wait(timeout=5.0)
                return {"number": number, "state": "open"}

            def close(self, number: int, _comment: str):
                closed_order.append(number)

        plan = nci.Plan(pull=10, sha="a" * 40, issues=[101, 202])
        with mock.patch("builtins.print"):
            got = nci.run(plan, FakeGH(), dry_run=False)
        self.assertEqual(got, [101, 202])
        self.assertEqual(closed_order, [101, 202])



def _run_pool_case(item):
    cls_name, method_name = item
    cls = globals()[cls_name]
    result = unittest.TestResult()
    cls(method_name).run(result)
    return (
        cls_name,
        method_name,
        result.testsRun,
        [(str(t), tb) for t, tb in result.failures],
        [(str(t), tb) for t, tb in result.errors],
        [(str(t), r) for t, r in result.skipped],
    )


def _maybe_run_parallel():
    import multiprocessing as mp  # noqa: PLC0415
    import os as _os  # noqa: PLC0415
    import sys as _sys  # noqa: PLC0415
    import time as _time  # noqa: PLC0415
    if (
        len(_sys.argv) > 1
        or _os.environ.get("TEST_CI_SYSCALL_BYTE_WAVE3_SERIAL") == "1"
        or _sys.platform == "win32"
    ):
        return
    loader = unittest.defaultTestLoader
    items = []
    for name, obj in sorted(globals().items()):
        if isinstance(obj, type) and issubclass(obj, unittest.TestCase) and obj is not unittest.TestCase:
            if (
                obj.setUpClass.__func__ is not unittest.TestCase.setUpClass.__func__
                or obj.tearDownClass.__func__ is not unittest.TestCase.tearDownClass.__func__
            ):
                return
            for m in loader.getTestCaseNames(obj):
                items.append((name, m))
    workers = min(8, _os.cpu_count() or 1, len(items))
    if workers <= 1:
        return
    t0 = _time.monotonic()
    ctx = mp.get_context("fork")
    with ctx.Pool(processes=workers) as pool:
        rows = list(pool.imap_unordered(_run_pool_case, items, chunksize=1))
    dt = _time.monotonic() - t0
    total = sum(r[2] for r in rows)
    fails = [f for r in rows for f in r[3]]
    errs = [e for r in rows for e in r[4]]
    skips = [s for r in rows for s in r[5]]
    for label, tb in fails + errs:
        _sys.stderr.write(f"FAIL/ERROR: {label}\n{tb}\n")
    _sys.stderr.write(f"Ran {total} tests in {dt:.3f}s\n\n")
    if fails or errs:
        _sys.stderr.write(f"FAILED (failures={len(fails)}, errors={len(errs)})\n")
        _sys.exit(1)
    suffix = f" (skipped={len(skips)})" if skips else ""
    _sys.stderr.write(f"OK{suffix}\n")
    _sys.exit(0)


if __name__ == "__main__":
    _maybe_run_parallel()
    unittest.main()
