#!/usr/bin/env python3
"""Parity and mock-safety tests for scripts/bench/ Wave 1 optimizations."""
from __future__ import annotations

import http.server
import importlib.util
import io
import json
import os
import re
import socket
import sys
import tempfile
import threading
import time
import unittest
import unittest.mock
import zipfile
from pathlib import Path

# Avoid reverse DNS lookup on HTTPServer.server_bind (test_python_http_server_no_lookup.py).
_orig_bind = http.server.HTTPServer.server_bind
http.server.HTTPServer.server_bind = lambda s: (
    http.server.socketserver.TCPServer.server_bind(s),
    setattr(s, "server_name", str(s.server_address[0])),
    setattr(s, "server_port", s.server_address[1]),
) and None

BENCH_DIR = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(BENCH_DIR))

from benchlib import baselines as bl  # noqa: E402
from benchlib import ledger as led  # noqa: E402
from benchlib import net as bnet  # noqa: E402
from benchlib import relevance as rel  # noqa: E402
from benches import bundle as bbundle  # noqa: E402


def _load_check_tracked():
    spec = importlib.util.spec_from_file_location(
        "check_tracked_paths_mapped_w1", BENCH_DIR / "check-tracked-paths-mapped.py"
    )
    mod = importlib.util.module_from_spec(spec)
    assert spec and spec.loader
    spec.loader.exec_module(mod)
    return mod


class KeepAliveServer:
    """Minimal HTTP/1.1 keep-alive test server that counts accepted TCP connections."""

    def __init__(self, routes: dict[str, tuple[int, bytes, dict[str, str]]]):
        self.routes = routes
        self.connections = 0
        self.requests = 0
        parent = self

        class Handler(http.server.BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def setup(self):
                parent.connections += 1
                super().setup()

            def _serve(self, head_only: bool):
                parent.requests += 1
                entry = parent.routes.get(self.path)
                if entry is None:
                    body = b"not found"
                    self.send_response(404)
                    self.send_header("Content-Length", str(len(body)))
                    self.end_headers()
                    if not head_only:
                        self.wfile.write(body)
                    return
                code, body, extra = entry
                rng = self.headers.get("Range")
                if rng and rng.startswith("bytes=") and code == 200:
                    lo_s, hi_s = rng[6:].split("-", 1)
                    lo, hi = int(lo_s), int(hi_s)
                    chunk = body[lo:hi + 1]
                    self.send_response(206)
                    self.send_header("Content-Length", str(len(chunk)))
                    self.send_header("Content-Range", f"bytes {lo}-{hi}/{len(body)}")
                    self.end_headers()
                    if not head_only:
                        self.wfile.write(chunk)
                    return
                self.send_response(code)
                for k, v in extra.items():
                    self.send_header(k, v)
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                if not head_only:
                    self.wfile.write(body)

            def do_GET(self):  # noqa: N802
                self._serve(False)

            def do_HEAD(self):  # noqa: N802
                self._serve(True)

            def log_message(self, *args):
                pass

        class Server(http.server.ThreadingHTTPServer):
            daemon_threads = True
            request_queue_size = 64

        self.server = Server(("127.0.0.1", 0), Handler)
        self.url = f"http://127.0.0.1:{self.server.server_address[1]}"
        self.thread = threading.Thread(target=self.server.serve_forever, kwargs={"poll_interval": 0.005}, daemon=True)
        self.thread.start()

    def close(self):
        self.server.shutdown()
        self.server.server_close()


class RelevanceWave1Tests(unittest.TestCase):
    def test_fast_matchers_agree_with_regex_including_newlines(self):
        globs = [
            "a/b/**",
            "a/b/*",
            "**/*.rs",
            "**/*.py",
            "**/*",
            "a/b",
            "x/**",
            "x/*",
        ]
        paths = [
            "a/b",
            "a/b/",
            "a/b/c.rs",
            "a/b/c/d.rs",
            "a/bc",
            "c.rs",
            "a/b/c\nd.rs",
            "a\nb/c.rs",
            "a/b/c\nd",
            "x/y",
            "x/y/z",
            "foo.py",
        ]
        for g in globs:
            rx = re.compile(rel.pattern_of(g))
            m = rel.matcher(g)
            suf = rel.literal_suffix(g)
            for p in paths:
                want = bool(rx.match(p))
                got = bool((not suf or p.endswith(suf)) and m.match(p))
                self.assertEqual(got, want, f"glob={g!r} path={p!r}")

    def test_plan_unmapped_and_template_dedup_match(self):
        rules = rel.parse(
            """
[[area]]
name = "A"
paths = ["a/**"]
situations = ["S"]

[[situation]]
name = "S"
paths = ["**/*.py"]
template = "t.md"
"""
        )
        idx = rel.Index(rules)
        out = rel.plan(idx, ["a/one.py", "a/two.py", "unmapped/x.txt", "root_unmapped.txt"])
        self.assertEqual(out["unmapped"], ["unmapped/x.txt", "root_unmapped.txt"])
        self.assertEqual(out["defaults"], ["default:(root)", "default:unmapped"])
        self.assertEqual(out["templates"][0]["paths"], ["a/one.py", "a/two.py"])

    def test_generate_units_and_cargo_workspace_cached_parity(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "ws/Cargo.toml").parent.mkdir(parents=True)
            (root / "ws/Cargo.toml").write_text('[workspace]\nmembers = ["crates/*"]\nexclude = ["crates/excl"]\n')
            for name, deps in (("alpha", ""), ("beta", 'alpha = { path = "../alpha" }\n'), ("excl", "")):
                p = root / "ws/crates" / name
                p.mkdir(parents=True)
                (p / "Cargo.toml").write_text(f'[package]\nname = "{name}"\nversion = "0.1.0"\n[dependencies]\n{deps}')
                (p / "src").mkdir()
                (p / "src/lib.rs").write_text("")
            (root / "scripts").mkdir()
            (root / "scripts/top.py").write_text("")
            (root / "README.md").write_text("")
            files = [
                "README.md",
                "scripts/top.py",
                "ws/Cargo.toml",
                "ws/crates/alpha/Cargo.toml",
                "ws/crates/alpha/src/lib.rs",
                "ws/crates/beta/Cargo.toml",
                "ws/crates/beta/src/lib.rs",
                "ws/crates/excl/Cargo.toml",
                "ws/crates/excl/src/lib.rs",
            ]
            units = {u["name"]: u for u in rel._generate_units(root, files)}
            self.assertEqual(units["rust:alpha"]["dependents"], ["beta"])
            self.assertEqual(
                units["rust:alpha"]["tests"],
                [
                    "cargo test --manifest-path ws/Cargo.toml -p alpha",
                    "cargo test --manifest-path ws/Cargo.toml -p beta",
                ],
            )
            self.assertEqual(
                units["rust:excl"]["tests"],
                ["cargo test --manifest-path ws/crates/excl/Cargo.toml -p excl"],
            )
            self.assertIn("scripts:(top level)", units)
            self.assertIn("(repo root)", units)


class BaselinesAndNetWave1Tests(unittest.TestCase):
    def test_age_hours_fast_path_and_invalid_dates(self):
        now = 1764300000.0
        self.assertAlmostEqual(bl.age_hours("2025-11-28T03:20:00Z", now=now), 0.0, places=5)
        self.assertIsNone(bl.age_hours("2025-02-30T00:00:00Z", now=now))
        self.assertIsNone(bl.age_hours("not-a-date", now=now))
        self.assertIsNone(bl.age_hours(None, now=now))

    def test_baselines_fetch_reuses_keep_alive_and_respects_mock(self):
        now_str = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())
        routes = {}
        areas = [f"Area {i}" for i in range(24)]
        for a in areas:
            obj = {
                "schema": bl.SCHEMA,
                "area": a,
                "machine_class": "cls",
                "sha": "abc1234",
                "recorded_at": now_str,
                "benches": {},
            }
            routes["/" + bl.object_path(a, "cls")] = (200, json.dumps(obj).encode(), {})
        srv = KeepAliveServer(routes)
        try:
            docs, missing, _ = bl.fetch(areas, "cls", srv.url)
            self.assertEqual(len(docs), len(areas))
            self.assertEqual(missing, {})
            self.assertEqual(srv.requests, len(areas))
            self.assertLess(srv.connections, len(areas))
        finally:
            srv.close()

        # Mock-safety: patching urllib.request.urlopen bypasses the HTTP/1.1 pool.
        called = []

        class _FakeResp:
            def __enter__(self):
                return self

            def __exit__(self, *a):
                pass

            def read(self, _n=-1):
                return json.dumps({
                    "schema": bl.SCHEMA,
                    "area": "MockArea",
                    "machine_class": "cls",
                    "sha": "abc",
                    "recorded_at": now_str,
                    "benches": {},
                }).encode()

        def fake_urlopen(req, timeout=None):
            called.append(req.full_url)
            return _FakeResp()

        with unittest.mock.patch.object(bl.urllib.request, "urlopen", side_effect=fake_urlopen):
            docs, missing, _ = bl.fetch(["MockArea"], "cls", "http://example.invalid")
        self.assertEqual(list(docs), ["MockArea"])
        self.assertEqual(missing, {})
        self.assertEqual(len(called), 1)

    def test_bundle_zip_listing_reuses_single_keep_alive_connection(self):
        buf = io.BytesIO()
        with zipfile.ZipFile(buf, "w") as zf:
            zf.writestr("Demo.app/Contents/MacOS/Demo", b"A" * 4096)
            zf.writestr("Demo.app/Contents/Resources/a.txt", b"B" * 128)
        raw = buf.getvalue()
        srv = KeepAliveServer({"/demo.zip": (200, raw, {})})
        try:
            files, size = bbundle.zip_listing(f"{srv.url}/demo.zip")
            self.assertEqual(size, len(raw))
            self.assertEqual(dict(files), {
                "Demo.app/Contents/MacOS/Demo": 4096,
                "Demo.app/Contents/Resources/a.txt": 128,
            })
            self.assertEqual(srv.requests, 2)  # HEAD + Range GET
            self.assertEqual(srv.connections, 1)  # single persistent TCP socket
        finally:
            srv.close()


class LedgerBundleTrackedWave1Tests(unittest.TestCase):
    def test_ledger_rows_and_adopt_pending_parity(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp) / "led"
            pending = Path(tmp) / "pending"
            ledger = led.Ledger(root=root, remote=None)
            ledger.pending = pending
            r1 = {
                "schema": "cmux-bench/v1",
                "run_id": "20261225T000001000Z-alpha-11111111",
                "bench": "alpha",
                "metric": "m",
                "value": 1.0,
                "unit": "ms",
                "better": "lower",
                "p50": None,
                "p95": None,
                "n": None,
                "labels": {},
                "build": {"channel": "local", "version": None, "sha": None},
                "host": {"name": "h", "role": "anywhere", "os": "Linux", "chip": "x86_64"},
                "harness": {"name": "h", "version": "1"},
                "timestamp": "2026-12-25T00:00:01Z",
            }
            r2 = {**r1, "run_id": "20261225T000002000Z-beta-22222222", "bench": "beta", "timestamp": "2026-12-25T00:00:02Z"}
            ledger.append([r1], push=False)
            ledger.append([r2], push=False)
            self.assertEqual([r["bench"] for r in ledger.rows()], ["alpha", "beta"])
            self.assertEqual([r["bench"] for r in ledger.rows("beta")], ["beta"])

            pending.mkdir(parents=True)
            pfile = pending / "20261225T000003000Z-alpha-33333333.jsonl"
            r3 = {**r1, "run_id": "20261225T000003000Z-alpha-33333333", "timestamp": "2026-12-25T00:00:03Z"}
            pfile.write_text(json.dumps(r3) + "\n" + json.dumps(r3) + "\n", encoding="utf-8")
            ledger._adopt_pending()
            self.assertFalse(pfile.exists())
            self.assertEqual(len(list(ledger.rows("alpha"))), 3)

    def test_bundle_tree_listing_and_components_parity(self):
        with tempfile.TemporaryDirectory() as tmp:
            app = Path(tmp) / "Demo.app"
            (app / "Contents/MacOS").mkdir(parents=True)
            (app / "Contents/Resources/sub").mkdir(parents=True)
            (app / "Contents/MacOS/Demo").write_bytes(b"x" * 100)
            (app / "Contents/Resources/sub/f.txt").write_bytes(b"y" * 25)
            os.symlink("Demo", app / "Contents/MacOS/Link")

            got = sorted(bbundle.tree_listing(app))
            self.assertEqual(
                got,
                [
                    ("Demo.app/Contents/MacOS/Demo", 100),
                    ("Demo.app/Contents/Resources/sub/f.txt", 25),
                ],
            )
            self.assertEqual(
                bbundle.components(got),
                {"Contents/MacOS/Demo": 100, "Contents/Resources/sub": 25},
            )
            # Edge case paths with leading/double slashes match PurePosixPath.
            self.assertEqual(
                bbundle.components([("/top//Demo.app/Contents/MacOS/Demo", 7), ("loose/file.bin", 3)]),
                {"Contents/MacOS/Demo": 7, "loose": 3},
            )

    def test_check_tracked_paths_non_git_parity(self):
        mod = _load_check_tracked()
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / ".git").mkdir()
            (root / ".git/ignored").write_text("x")
            # Remove .git so non-git tree walk runs, and place a nested .git dir to test pruning.
            (root / ".git/ignored").unlink()
            (root / ".git").rmdir()
            (root / "a/b").mkdir(parents=True)
            (root / "a/b/file.py").write_text("1")
            (root / "a/.git").mkdir()
            (root / "a/.git/config").write_text("2")
            (root / "top.txt").write_text("3")
            self.assertEqual(sorted(mod.tracked(root)), ["a/b/file.py", "top.txt"])


if __name__ == "__main__":
    unittest.main()
