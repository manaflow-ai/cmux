#!/usr/bin/env python3
"""Unit tests for Syscall & Byte-Level Performance Wave 5 in scripts/ci/."""

from __future__ import annotations

import gzip
import hashlib
import http.server
import importlib.util
import io
import json
import os
import subprocess
import sys
import tarfile
import tempfile
import threading
import types
import unittest
import urllib.error
import urllib.request
from pathlib import Path
from unittest import mock

import http.server as _hs; _hs.HTTPServer.server_bind = lambda s: (_hs.socketserver.TCPServer.server_bind(s), setattr(s, "server_name", str(s.server_address[0])), setattr(s, "server_port", s.server_address[1])) and None  # no reverse DNS on bind (Local Network prompt): tools/test_python_http_server_no_lookup.py

ROOT = Path(__file__).resolve().parents[1]
CI_DIR = ROOT / "scripts" / "ci"
if str(CI_DIR) not in sys.path:
    sys.path.insert(0, str(CI_DIR))


def _load_script(mod_name: str, filename: str):
    if mod_name in sys.modules:
        return sys.modules[mod_name]
    spec = importlib.util.spec_from_file_location(mod_name, CI_DIR / filename)
    assert spec and spec.loader
    module = importlib.util.module_from_spec(spec)
    sys.modules[mod_name] = module
    spec.loader.exec_module(module)
    return module


def _start_keepalive_server(handler_cls):
    stats = {"accepts": 0, "requests": 0, "lock": threading.Lock()}

    class KeepAliveServer(http.server.ThreadingHTTPServer):
        def get_request(self):
            conn, addr = super().get_request()
            with stats["lock"]:
                stats["accepts"] += 1
            return conn, addr

    server = KeepAliveServer(("127.0.0.1", 0), handler_cls)
    server.stats = stats
    thread = threading.Thread(target=server.serve_forever, kwargs={"poll_interval": 0.01}, daemon=True)
    thread.start()
    return server, f"http://127.0.0.1:{server.server_address[1]}", stats


class CargoTargetStripTests(unittest.TestCase):
    def test_scandir_remove_and_strip_exact_bytes_and_semantics(self) -> None:
        mod = _load_script("cargo_target_strip", "cargo_target_strip.py")
        with tempfile.TemporaryDirectory() as tmp:
            target = Path(tmp) / "target"
            debug = target / "debug"
            for sub in (".fingerprint", "build", "deps", "incremental", "examples"):
                (debug / sub).mkdir(parents=True)
            # Top-level file, symlink, and incremental/examples dirs
            top_file = debug / "my_app"
            top_file.write_bytes(b"a" * 123)
            ext_target = Path(tmp) / "external.bin"
            ext_target.write_bytes(b"b" * 45)
            (debug / "my_link").symlink_to(ext_target)
            (debug / "incremental" / "sub").mkdir()
            (debug / "incremental" / "sub" / "cache.bin").write_bytes(b"c" * 300)
            (debug / "examples" / "demo").write_bytes(b"d" * 77)
            # Workspace crate entries vs third-party crate entries
            (debug / ".fingerprint" / "my_crate-1234").mkdir()
            (debug / ".fingerprint" / "my_crate-1234" / "invoked.timestamp").write_bytes(b"e" * 19)
            (debug / ".fingerprint" / "serde-9999").mkdir()
            (debug / ".fingerprint" / "serde-9999" / "invoked.timestamp").write_bytes(b"f" * 21)
            # Workspace binary name colliding with third-party lib ("http")
            (debug / "deps" / "http-aaaa").write_bytes(b"g" * 50)
            (debug / "deps" / "libhttp-bbbb.rlib").write_bytes(b"h" * 60)
            (debug / "deps" / "libmy_crate-1234.rlib").write_bytes(b"i" * 80)

            removed, freed = mod.strip(target, {"my_crate"}, binaries={"http"})
            self.assertEqual(removed, 7)
            self.assertEqual(freed, 123 + 45 + 300 + 77 + 19 + 50 + 80)
            self.assertTrue(ext_target.exists(), "symlink target must not be deleted")
            self.assertTrue((debug / ".fingerprint" / "serde-9999" / "invoked.timestamp").exists())
            self.assertTrue((debug / "deps" / "libhttp-bbbb.rlib").exists())
            self.assertFalse((debug / "deps" / "http-aaaa").exists())
            self.assertFalse((debug / "deps" / "libmy_crate-1234.rlib").exists())

    def test_profile_dirs_pruning_and_parallel_strip_exact_bytes(self) -> None:
        mod = _load_script("cargo_target_strip", "cargo_target_strip.py")
        with tempfile.TemporaryDirectory() as tmp:
            target = Path(tmp) / "target"
            p1 = target / "debug"
            p2 = target / "x86_64-unknown-linux-gnu" / "release"
            p3 = target / "groups" / "0" / "aarch64-apple-darwin" / "release"
            for prof in (p1, p2, p3):
                for sub in (".fingerprint", "build", "deps", "incremental"):
                    (prof / sub).mkdir(parents=True)
            # Decoy .fingerprint inside build/ must be pruned and never treated as a profile dir.
            (p1 / "build" / "nested" / ".fingerprint").mkdir(parents=True)
            self.assertEqual(mod.profile_dirs(target), sorted([p1, p2, p3]))

            expected_bytes = 0
            for i in range(24):
                fp = p1 / ".fingerprint" / f"ws_crate_{i}-abcd"
                fp.mkdir()
                (fp / "dep-lib").write_bytes(b"x" * (10 + i))
                expected_bytes += 10 + i
                (p1 / "deps" / f"libws_crate_{i}-abcd.rlib").write_bytes(b"y" * (20 + i))
                expected_bytes += 20 + i
            (p1 / "deps" / "libserde-9999.rlib").write_bytes(b"z" * 100)
            (p2 / "incremental" / "s1" / "sub").mkdir(parents=True)
            (p2 / "incremental" / "s1" / "sub" / "u.o").write_bytes(b"w" * 512)
            expected_bytes += 512

            crates = {f"ws_crate_{i}" for i in range(24)}
            removed, freed = mod.strip(target, crates)
            # 24*2 in p1 + 3 incremental dirs (p1, p2, p3)
            self.assertEqual(removed, 24 * 2 + 3)
            self.assertEqual(freed, expected_bytes)
            self.assertTrue((p1 / "deps" / "libserde-9999.rlib").is_file())
            self.assertFalse((p2 / "incremental").exists())


class CargoAffectedAndLockTests(unittest.TestCase):
    def test_external_crates_and_references_prune_target_and_match_exact(self) -> None:
        mod = _load_script("cargo_affected", "cargo_affected.py")
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            ws = root / "cmux-tui"
            # Member crate referencing an external fixture via "../"
            member = ws / "crates" / "alpha"
            (member / "src").mkdir(parents=True)
            (member / "Cargo.toml").write_text('[package]\nname = "alpha"\nversion = "0.1.0"\n', encoding="utf-8")
            (root / "schemas").mkdir()
            (root / "schemas" / "spec.json").write_text("{}\n", encoding="utf-8")
            (member / "src" / "lib.rs").write_text(
                'const SPEC: &str = include_str!("../../../schemas/spec.json");\n', encoding="utf-8"
            )
            (member / "src" / "plain.rs").write_text("pub fn ok() -> i32 { 42 }\n", encoding="utf-8")
            # External crate (not a workspace member)
            ext = ws / "tools" / "helper"
            ext.mkdir(parents=True)
            (ext / "Cargo.toml").write_text(
                '[package]\nname = "helper"\nversion = "0.1.0"\n[dependencies]\nalpha = { path = "../../crates/alpha" }\n',
                encoding="utf-8",
            )
            # Pruned noise under target/ and node_modules/
            for skip in ("target", "node_modules", ".git"):
                noise = ws / skip / "nested" / "fake_crate"
                noise.mkdir(parents=True)
                (noise / "Cargo.toml").write_text('[package]\nname = "fake"\n', encoding="utf-8")

            externals = mod.external_crates(root, "cmux-tui", {"cmux-tui/crates/alpha"})
            self.assertEqual(externals, {"cmux-tui/tools/helper": {"cmux-tui/crates/alpha"}})

            crate = mod.Crate("alpha", "cmux-tui/crates/alpha", ["cmux-tui/crates/alpha"], set(), set())
            refs = mod.crate_references(root, [crate])
            self.assertEqual(refs, {"schemas/spec.json": {"alpha"}})

    def test_parallel_crate_references_and_lazy_plan_skip(self) -> None:
        mod = _load_script("cargo_affected", "cargo_affected.py")
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            ws = root / "cmux-tui"
            (root / "schemas").mkdir()
            (root / "schemas" / "shared.json").write_text("{}\n", encoding="utf-8")
            crates = []
            for i in range(6):
                cdir = ws / "crates" / f"c{i}"
                (cdir / "src").mkdir(parents=True)
                (cdir / "Cargo.toml").write_text(f'[package]\nname = "c{i}"\nversion = "0.1.0"\n', encoding="utf-8")
                if i % 2 == 0:
                    (cdir / "src" / "lib.rs").write_text(
                        'const S: &str = include_str!("../../../schemas/shared.json");\n', encoding="utf-8"
                    )
                else:
                    (cdir / "src" / "lib.rs").write_text("pub fn ok() {}\n", encoding="utf-8")
                crates.append(mod.Crate(f"c{i}", f"cmux-tui/crates/c{i}", [f"cmux-tui/crates/c{i}"], set(), set()))
            refs = mod.crate_references(root, crates)
            self.assertEqual(refs, {"schemas/shared.json": {"c0", "c2", "c4"}})

            meta = {
                "workspace_root": str(ws),
                "workspace_members": [f"c{i}" for i in range(6)],
                "packages": [
                    {
                        "id": f"c{i}",
                        "name": f"c{i}",
                        "manifest_path": str(ws / "crates" / f"c{i}" / "Cargo.toml"),
                        "targets": [{"kind": ["lib"], "src_path": str(ws / "crates" / f"c{i}" / "src" / "lib.rs")}],
                        "dependencies": [],
                    }
                    for i in range(6)
                ],
            }
            # Empty diff or immediate Cargo.lock escalation must not scan crate_references().
            with mock.patch.object(mod, "crate_references", side_effect=AssertionError("must not scan")):
                empty = mod.plan(root, meta, [])
                self.assertEqual(empty.crates, [])
                esc = mod.plan(root, meta, ["cmux-tui/Cargo.lock"])
                self.assertTrue(esc.workspace)

    def test_cargo_lock_local_versions_fallback_prunes_target(self) -> None:
        mod = _load_script("cargo_lock_local_versions", "cargo_lock_local_versions.py")
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "crates" / "a").mkdir(parents=True)
            (root / "crates" / "a" / "Cargo.toml").write_text('[package]\nname = "a"\nversion = "1.0.0"\n', encoding="utf-8")
            (root / "target" / "debug").mkdir(parents=True)
            (root / "target" / "debug" / "Cargo.toml").write_text('[package]\nname = "bad"\n', encoding="utf-8")
            found = mod.tracked(root, "Cargo.toml")
            self.assertEqual(found, [root / "crates" / "a" / "Cargo.toml"])


class CmuxNextRouteScandirTests(unittest.TestCase):
    def test_source_literals_and_priority_suites_bit_exact(self) -> None:
        mod = _load_script("cmux_next_route", "cmux_next_route.py")
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            tdir = root / "Packages/macOS/CmuxNext/Tests/DemoTests"
            (tdir / "Nested").mkdir(parents=True)
            (tdir / "AlphaTests.swift").write_text(
                '// "ignored-comment"\n/* "also-ignored" */\nlet path = "docs/guide.md"\n',
                encoding="utf-8",
            )
            (tdir / "Nested" / "BetaTests.swift").write_text("struct BetaTests {}\n", encoding="utf-8")

            mod.source_literals.cache_clear()
            lits = mod.source_literals(tdir)
            self.assertEqual(lits, frozenset({"docs/guide.md"}))

            # Invalid UTF-8 in a file without quotes must still return None (preserving error contract)
            bad_dir = root / "Bad"
            bad_dir.mkdir()
            (bad_dir / "Corrupt.swift").write_bytes(b"\xff\xfe\xfd")
            self.assertIsNone(mod.source_literals(bad_dir))

            graph = {
                "targets": {
                    "DemoTests": {"kind": "test", "path": "Packages/macOS/CmuxNext/Tests/DemoTests"},
                }
            }
            suites = mod.priority_suites(
                root,
                graph,
                [
                    "Packages/macOS/CmuxNext/Sources/Demo/Alpha.swift",
                    "Packages/macOS/CmuxNext/Sources/Demo/Beta.swift",
                ],
            )
            self.assertEqual(suites, {"AlphaTests", "BetaTests"})


class IosVerifyBatchObjectIdsTests(unittest.TestCase):
    def _load_ios_verify(self):
        added_stub = False
        if "select_flows" not in sys.modules:
            stub = types.ModuleType("select_flows")
            stub.__file__ = __file__
            sys.modules["select_flows"] = stub
            added_stub = True
        try:
            return _load_script("ios_verify", "ios_verify.py")
        finally:
            if added_stub:
                sys.modules.pop("select_flows", None)

    def test_stale_tooling_and_head_edited_batched_cat_file_matches_rev_parse(self) -> None:
        mod = self._load_ios_verify()
        with tempfile.TemporaryDirectory() as tmp:
            repo = Path(tmp)
            env = {
                **os.environ,
                "GIT_CONFIG_GLOBAL": os.devnull,
                "GIT_CONFIG_NOSYSTEM": "1",
                "GIT_AUTHOR_NAME": "t",
                "GIT_AUTHOR_EMAIL": "t@t",
                "GIT_COMMITTER_NAME": "t",
                "GIT_COMMITTER_EMAIL": "t@t",
            }
            def g(*args: str) -> str:
                return subprocess.run(
                    ["git", "-c", "core.hooksPath=/dev/null", "-C", str(repo), *args],
                    check=True, capture_output=True, text=True, env=env,
                ).stdout.strip()

            g("init", "-q", "-b", "base")
            (repo / "scripts/ci").mkdir(parents=True)
            files = ("scripts/ci/a.sh", "scripts/ci/b.py", "scripts/ci/c.py")
            for f in files:
                (repo / f).write_text("v1\n", encoding="utf-8")
            g("add", ".")
            g("commit", "-q", "-m", "fork")
            g("checkout", "-q", "-b", "head")
            # head edits a.sh to v2 (matches base later) and b.py to head-only
            (repo / "scripts/ci/a.sh").write_text("v2\n", encoding="utf-8")
            (repo / "scripts/ci/b.py").write_text("head-edit\n", encoding="utf-8")
            g("commit", "-q", "-am", "head edits")
            head_sha = g("rev-parse", "HEAD")

            g("checkout", "-q", "base")
            # base edits all 3: a.sh -> v2 (matches head), b.py -> base-edit (diff), c.py -> base-c (diff)
            (repo / "scripts/ci/a.sh").write_text("v2\n", encoding="utf-8")
            (repo / "scripts/ci/b.py").write_text("base-edit\n", encoding="utf-8")
            (repo / "scripts/ci/c.py").write_text("base-c\n", encoding="utf-8")
            g("commit", "-q", "-am", "base edits")

            with mock.patch.object(mod, "REPO_ROOT", repo):
                stale = mod.stale_tooling(head_sha, "base", files)
                edited = mod.head_edited(head_sha, "base", list(files))
            self.assertEqual(stale, ["scripts/ci/b.py", "scripts/ci/c.py"])
            self.assertEqual(edited, ["scripts/ci/a.sh", "scripts/ci/b.py"])


class ZstdBundleDeltaTests(unittest.TestCase):
    def test_sha256_file_and_sorted_tar_add_exact(self) -> None:
        mod = _load_script("zstd_bundle_delta", "zstd_bundle_delta.py")
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            blob = root / "sample.bin"
            payload = os.urandom(300_000)
            blob.write_bytes(payload)
            self.assertEqual(mod.sha256_file(blob), hashlib.sha256(payload).hexdigest())

            tree = root / "pkg"
            (tree / "dir").mkdir(parents=True)
            (tree / "dir" / "file.txt").write_text("hello", encoding="utf-8")
            (tree / "link").symlink_to("dir/file.txt")
            out_tar = root / "out.tar"
            with tarfile.open(out_tar, mode="w", format=tarfile.PAX_FORMAT) as archive:
                mod._sorted_tar_add(archive, root, "pkg")
            with tarfile.open(out_tar, mode="r") as archive:
                names = [m.name for m in archive.getmembers()]
                types_by_name = {m.name: (m.isdir(), m.isfile(), m.issym()) for m in archive.getmembers()}
            self.assertEqual(names, ["pkg", "pkg/dir", "pkg/dir/file.txt", "pkg/link"])
            self.assertEqual(types_by_name["pkg/dir"], (True, False, False))
            self.assertEqual(types_by_name["pkg/dir/file.txt"], (False, True, False))
            self.assertEqual(types_by_name["pkg/link"], (False, False, True))


class MigratedHttpPoolTests(unittest.TestCase):
    def test_ci_health_report_and_warm_model_refit_reuse_keepalive_connection(self) -> None:
        health_mod = _load_script("ci_health_report", "ci_health_report.py")
        warm_mod = _load_script("warm_model_refit", "warm_model_refit.py")

        class Handler(http.server.BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def log_message(self, fmt, *args):
                return

            def do_GET(self):
                with self.server.stats["lock"]:
                    self.server.stats["requests"] += 1
                raw = json.dumps({"ok": True, "path": self.path}).encode("utf-8")
                if "gzip" in (self.headers.get("Accept-Encoding") or ""):
                    body = gzip.compress(raw)
                    self.send_response(200)
                    self.send_header("Content-Encoding", "gzip")
                else:
                    body = raw
                    self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

        server, base, stats = _start_keepalive_server(Handler)
        self.addCleanup(server.shutdown)
        self.addCleanup(server.server_close)

        with mock.patch.object(health_mod, "API", base), mock.patch.object(warm_mod, "API", base):
            gh = health_mod.GitHub("tok", "o/r")
            for i in range(5):
                self.assertEqual(gh.request("GET", f"/health/{i}"), {"ok": True, "path": f"/health/{i}"})
            for i in range(5):
                self.assertEqual(warm_mod.call("tok", "GET", f"/warm/{i}"), {"ok": True, "path": f"/warm/{i}"})

        self.assertEqual(stats["requests"], 10)
        self.assertEqual(stats["accepts"], 1, "10 sequential gh_http requests must reuse 1 keep-alive socket")

    def test_channel_heal_and_test_reds_and_mock_guards(self) -> None:
        heal_mod = _load_script("cmux_tui_channel_heal", "cmux_tui_channel_heal.py")
        reds_mod = _load_script("test_reds", "test_reds.py")
        poll_mod = _load_script("poll_notary_submission_wave5", "poll-notary-submission.py")
        pub_mod = _load_script("published_in_comments", "published_in_comments.py")

        class Handler(http.server.BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def log_message(self, fmt, *args):
                return

            def do_GET(self):
                with self.server.stats["lock"]:
                    self.server.stats["requests"] += 1
                if self.path.startswith("/channel"):
                    body = json.dumps({"commit": "a" * 40}).encode("utf-8")
                elif self.path.startswith("/tap"):
                    body = json.dumps({"schema": "tap-tests/v1", "entries": {}}).encode("utf-8")
                elif self.path.startswith("/feed"):
                    body = b"<rss/>"
                else:
                    body = json.dumps({"data": {"id": "sub-1", "attributes": {"status": "Accepted"}}}).encode("utf-8")
                self.send_response(200)
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

        server, base, stats = _start_keepalive_server(Handler)
        self.addCleanup(server.shutdown)
        self.addCleanup(server.server_close)

        # channel_heal reuses 1 socket across multiple channel fetches
        for _ in range(4):
            self.assertEqual(heal_mod.channel_commit(f"{base}/channel.json"), "a" * 40)
        self.assertEqual(stats["accepts"], 1)

        # test_reds live pool fetch + module-level urlopen mock compatibility
        with mock.patch.object(reds_mod, "TAP_STATE_URL", f"{base}/tap"):
            self.assertEqual(reds_mod.load_flake_state(fetch=True), {"schema": "tap-tests/v1", "entries": {}})
        fake_tap = mock.MagicMock()
        fake_tap.__enter__.return_value.read.return_value = b'{"schema":"tap-tests/v1","entries":{"m":1}}'
        with mock.patch.object(reds_mod, "urlopen", return_value=fake_tap):
            self.assertEqual(reds_mod.load_flake_state(fetch=True), {"schema": "tap-tests/v1", "entries": {"m": 1}})

        # poll-notary-submission live pool + mock compatibility
        with mock.patch.object(poll_mod, "API_BASE", base):
            code, body = poll_mod._api("tok", "sub-1")
            self.assertEqual((code, body["data"]["attributes"]["status"]), (200, "Accepted"))
        with mock.patch.object(poll_mod.urllib.request, "urlopen", side_effect=urllib.error.URLError("down")):
            code, body = poll_mod._api("tok", "sub-1")
            self.assertEqual(code, 0)

        # published_in_comments live pool + mock compatibility
        self.assertEqual(pub_mod.read_feed(f"{base}/feed"), "<rss/>")
        fake_resp = mock.MagicMock()
        fake_resp.__enter__.return_value.read.return_value = b"<mocked/>"
        with mock.patch.object(pub_mod.urllib.request, "urlopen", return_value=fake_resp):
            self.assertEqual(pub_mod.read_feed("https://example.invalid/feed.xml"), "<mocked/>")

    def test_pooled_cdn_and_download_callers_follow_redirects(self) -> None:
        heal_mod = _load_script("cmux_tui_channel_heal_redir", "cmux_tui_channel_heal.py")
        pub_mod = _load_script("published_in_comments_redir", "published_in_comments.py")
        art_mod = _load_script("nightly_next_artifact_check_redir", "nightly_next_artifact_check.py")
        reds_mod = _load_script("test_reds_redir", "test_reds.py")
        fleet_mod = _load_script("fleet_client_fetch_redir", "fleet_client_fetch.py")

        class RedirHandler(http.server.BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def log_message(self, fmt, *args):
                return

            def do_GET(self):
                if self.path.startswith("/redir/"):
                    target = self.path[len("/redir"):]
                    self.send_response(302)
                    self.send_header("Location", target)
                    self.send_header("Content-Length", "0")
                    self.end_headers()
                    return
                if self.path.startswith("/channel"):
                    body = json.dumps({"commit": "b" * 40}).encode("utf-8")
                elif self.path.startswith("/tap"):
                    body = json.dumps({"schema": "tap-tests/v1", "entries": {}}).encode("utf-8")
                elif self.path.startswith("/feed"):
                    body = b"<rss>ok</rss>"
                else:
                    body = b"payload-ok"
                self.send_response(200)
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

        server, base, _ = _start_keepalive_server(RedirHandler)
        self.addCleanup(server.shutdown)
        self.addCleanup(server.server_close)

        self.assertEqual(heal_mod.channel_commit(f"{base}/redir/channel.json"), "b" * 40)
        self.assertEqual(pub_mod.read_feed(f"{base}/redir/feed"), "<rss>ok</rss>")
        self.assertEqual(art_mod.fetch_url(f"{base}/redir/notes.json"), b"payload-ok")
        self.assertEqual(fleet_mod._get(f"{base}/redir/client.py", 10.0), b"payload-ok")
        with mock.patch.object(reds_mod, "TAP_STATE_URL", f"{base}/redir/tap"):
            self.assertEqual(reds_mod.load_flake_state(fetch=True), {"schema": "tap-tests/v1", "entries": {}})

    def test_ios_internal_builder_parallel_runs_prefixes_and_release_changes(self) -> None:
        ib = _load_script("ios_internal_builder", "ios_internal_builder.py")
        sha1, sha2, sha3 = "1" * 40, "2" * 40, "3" * 40

        # 1. _read_runs overlaps builder_runs + yolo_shas, and builder_runs overlaps archive_never_ran.
        read_barrier = threading.Barrier(2, timeout=5.0)
        no_runner_barrier = threading.Barrier(2, timeout=5.0)

        def fake_gh_json(args, **_kw):
            path = args[0]
            if "matching-refs" in path:
                read_barrier.wait()
                return [{"object": {"type": "commit", "sha": sha2}}]
            if "/workflows/" in path:
                read_barrier.wait()
                return {"workflow_runs": [
                    {"id": 10, "display_title": f"cmux-next-ios INTERNAL {sha1}", "status": "completed",
                     "conclusion": "failure", "created_at": "2026-12-01T00:00:00Z", "head_sha": sha3},
                    {"id": 11, "display_title": f"cmux-next-ios INTERNAL {sha2}", "status": "completed",
                     "conclusion": "failure", "created_at": "2026-12-01T01:00:00Z", "head_sha": sha3},
                ]}
            if "/jobs?" in path:
                no_runner_barrier.wait()
                if "/runs/10/" in path:
                    return {"jobs": [{"name": "Archive", "conclusion": "cancelled", "runner_name": None}]}
                return {"jobs": [{"name": "Archive", "conclusion": "failure", "runner_name": "mac-1"}]}
            raise AssertionError(f"unexpected path: {path}")

        with mock.patch.object(ib, "_gh_json", side_effect=fake_gh_json):
            runs = ib._read_runs(runner=None, sleep=lambda _: None)
        by_id = {r["id"]: r for r in runs}
        self.assertEqual(by_id[10]["conclusion"], "cancelled")
        self.assertTrue(by_id[10].get("no_runner"))
        self.assertEqual(by_id[11]["conclusion"], "failure")
        self.assertTrue(by_id[11]["yolo"])

        # 2. shipped_prefixes overlaps swift_packages + rust_inputs, and release_changes overlaps .rs comparisons.
        pref_barrier = threading.Barrier(2, timeout=5.0)
        rs_barrier = threading.Barrier(2, timeout=5.0)

        def fake_swift(_read):
            pref_barrier.wait()
            return ["Packages/PkgA/"]

        def fake_rust(_repo, _sha):
            pref_barrier.wait()
            return ("cmux-tui/crates/foo/",)

        def fake_git(_repo, *args):
            if args[0] == "ls-tree":
                return ""
            raise AssertionError(args)

        with mock.patch.object(ib, "swift_packages", side_effect=fake_swift), \
                mock.patch.object(ib, "rust_inputs", side_effect=fake_rust), \
                mock.patch.object(ib, "_git", side_effect=fake_git):
            prefixes = ib.shipped_prefixes(".", sha1)
        self.assertIn("Packages/PkgA/", prefixes)
        self.assertIn("cmux-tui/crates/foo/", prefixes)

        def fake_show(_repo, rev, path):
            if rev == sha1:
                rs_barrier.wait()
            if path.endswith("a.rs"):
                return "fn x() {}\n#[cfg(test)]\nmod t {\n    fn a() {}\n}\n" if rev == sha1 else "fn x() {}\n"
            return "fn y() {}\n" if rev == sha1 else "fn y() { 1 }\n"

        with mock.patch.object(ib, "_show", side_effect=fake_show):
            kept = ib.release_changes(
                ".", sha1, sha2,
                ["cmux-tui/crates/foo/a.rs", "cmux-tui/crates/foo/b.rs", "README.md"],
                prefixes,
            )
        self.assertEqual(kept, ["cmux-tui/crates/foo/b.rs", "README.md"])

    def test_cmux_next_push_attribution_parallel_runs_and_comments(self) -> None:
        attr_mod = _load_script("cmux_next_push_attribution", "cmux_next_push_attribution.py")
        events_barrier = threading.Barrier(2, timeout=5.0)
        jobs_barrier = threading.Barrier(3, timeout=5.0)
        upsert_barrier = threading.Barrier(2, timeout=5.0)
        sha_head = "a" * 40
        sha_mid = "b" * 40
        sha_good = "c" * 40
        sha_old = "d" * 40

        def fake_gh_api(path: str):
            if "/runs/100/jobs" in path:
                return {"total_count": 1, "jobs": [{"name": "build", "status": "completed", "conclusion": "failure", "steps": []}]}
            if "/workflows/cmux-next.yml/runs" in path:
                events_barrier.wait()
                if "event=push" in path:
                    return {"workflow_runs": [
                        {"id": 99, "status": "completed", "head_sha": sha_mid},
                        {"id": 98, "status": "completed", "head_sha": sha_good},
                    ]}
                return {"workflow_runs": [
                    {"id": 97, "status": "completed", "head_sha": sha_old},
                ]}
            if "/jobs?" in path:
                jobs_barrier.wait()
                if "/runs/99/" in path:
                    return {"total_count": 1, "jobs": [{"name": "build", "status": "completed", "conclusion": "failure", "steps": []}]}
                return {"total_count": 1, "jobs": [{"name": "build", "status": "completed", "conclusion": "success", "steps": []}]}
            raise AssertionError(f"unexpected gh_api: {path}")

        posted: list[int] = []
        posted_lock = threading.Lock()

        def fake_upsert(repo, number, kind, body, **kwargs):
            upsert_barrier.wait()
            with posted_lock:
                posted.append(number)

        with mock.patch.object(attr_mod, "gh_api", side_effect=fake_gh_api), \
                mock.patch.object(attr_mod, "pull_requests", return_value=[101, 102]), \
                mock.patch.object(attr_mod, "compare_commits", return_value=[]), \
                mock.patch.object(attr_mod.pr_status, "upsert", side_effect=fake_upsert), \
                mock.patch("sys.stdout", io.StringIO()):
            rc = attr_mod.attribute([
                "--repo", "o/r", "--run-id", "100", "--sha", sha_head, "--events", "push,workflow_dispatch",
            ])
        self.assertEqual(rc, 0)
        self.assertEqual(sorted(posted), [101, 102])

    def test_merged_before_compile_and_ios_kit_base_red_parallel(self) -> None:
        mbc = _load_script("merged_before_compile_w139", "merged_before_compile.py")
        kit = _load_script("ios_kit_base_red_w139", "ios_kit_base_red.py")

        # 1. merged_before_compile overlaps statuses + check_runs in gate() and compile_runs(),
        #    wave-fetches golden_verdict() statuses in parallel while keeping oldest-first order,
        #    and overlaps comments + open_prs in _page_then_revert().
        head_barrier = threading.Barrier(2, timeout=5.0)
        golden_barrier = threading.Barrier(3, timeout=5.0)
        ack_barrier = threading.Barrier(2, timeout=5.0)

        class ParallelClient:
            bot = "cmux-bot[bot]"

            def check_runs(self, sha):
                head_barrier.wait()
                return [{"name": "compile (changed cmux-tui crates)", "status": "completed",
                         "conclusion": "success", "started_at": "2026-11-30T05:30:00Z",
                         "completed_at": "2026-11-30T05:45:00Z", "id": 1}]

            def statuses(self, sha):
                if sha == "headsha":
                    head_barrier.wait()
                    return []
                golden_barrier.wait()
                if sha == "c2":
                    return [{"context": mbc.GOLDEN_STATUS, "state": "success",
                             "created_at": "2026-11-30T06:00:00Z", "id": 2, "target_url": "u2"}]
                if sha == "c3":
                    return [{"context": mbc.GOLDEN_STATUS, "state": "failure",
                             "created_at": "2026-11-30T06:01:00Z", "id": 3,
                             "description": "Packages/X/Sources/M/A.swift:1:1: error: boom", "target_url": "u3"}]
                return []

            def compare(self, base, head):
                return {"commits": [{"sha": "c2"}, {"sha": "c3"}]}

            def comments(self, number):
                if number == 99:
                    ack_barrier.wait()
                    return [{"user": {"login": "dev"}, "body": "ack", "created_at": "2026-11-30T06:20:00Z"}]
                return []

            def open_prs(self):
                ack_barrier.wait()
                return []

            def comment(self, number, body):
                return "2026-11-30T06:10:00Z"

        pr = {"number": 99, "merged": True, "merged_at": "2026-11-30T05:50:14Z",
              "merge_commit_sha": "c1", "head": {"sha": "headsha", "ref": "lane/x"},
              "user": {"login": "dev"}, "merged_by": {"login": "dev"}}
        with tempfile.TemporaryDirectory() as td:
            out_file = Path(td) / "out"
            with mock.patch("sys.stdout", io.StringIO()):
                rc = mbc.gate(pr, ParallelClient(), output=str(out_file))
            self.assertEqual(rc, 0)
            self.assertEqual(out_file.read_text(), "need=false\n")

        self.assertEqual(len(mbc.compile_runs(ParallelClient(), "headsha")), 1)
        verdict = mbc.golden_verdict(ParallelClient(), "c1", ["Packages/X/Sources/M/"])
        # c2 is older than c3 and succeeded, so oldest-first order picks c2.
        self.assertEqual((verdict["state"], verdict["sha"]), ("success", "c2"))

        ack_client = ParallelClient()
        # First comments() call is lane_of (before loop); pass number=100 for lane_of then switch via wrapper.
        calls = {"comments": 0}
        orig_comments = ack_client.comments

        def paged_comments(num):
            calls["comments"] += 1
            if calls["comments"] == 1:
                return []
            return orig_comments(num)

        ack_client.comments = paged_comments
        outcome = mbc._page_then_revert(
            pr, ack_client, {"compile (x)": "red"}, {"compile (x)": "u"},
            poll_s=1, ack_wait_s=60, now=lambda: 0.0, sleep=lambda _: None, log=lambda _: None,
        )
        self.assertEqual(outcome, "acked")

        # 2. ios_kit_base_red overlaps run + kit_job_log and prefetches existing PR comments in parallel.
        run_log_barrier = threading.Barrier(2, timeout=5.0)
        comments_barrier = threading.Barrier(2, timeout=5.0)
        fail_log = (
            '2026-12-29T00:00:00Z ✘ Test "FooTests/testBar()" recorded an issue at Foo.swift:10\n'
            '2026-12-29T00:00:01Z ✘ Test "FooTests/testBar()" failed after 0.1 seconds.\n'
        )

        def fake_get(path: str) -> str:
            if path == "repos/o/r/actions/runs/50":
                run_log_barrier.wait()
                return json.dumps({"id": 50, "created_at": "2026-12-29T01:00:00Z",
                                   "head_sha": "b" * 40, "html_url": "https://run/50"})
            if path == "repos/o/r/actions/runs/50/jobs?per_page=50":
                run_log_barrier.wait()
                return json.dumps({"jobs": [{"id": 500, "name": kit.JOB, "conclusion": "failure"}]})
            if path == "repos/o/r/actions/jobs/500/logs":
                return fail_log
            if "workflows/" in path:
                return json.dumps({"workflow_runs": [
                    {"id": 49, "created_at": "2026-12-29T00:00:00Z", "head_sha": "a" * 40, "conclusion": "success"},
                ]})
            if "/issues/" in path and "/comments?" in path:
                comments_barrier.wait()
                return "[]"
            raise AssertionError(f"unexpected get: {path}")

        def fake_git(*args: str) -> str:
            if args[0] == "log":
                return "1" * 40 + "\tfix: a (#101)\n" + "2" * 40 + "\tfix: b (#102)\n"
            if args[0] == "diff-tree":
                return "Packages/iOS/Foo.swift\n" if args[-1] == "1" * 40 else "Packages/iOS/Bar.swift\n"
            raise AssertionError(args)

        posted_kit: list[int] = []
        with mock.patch("sys.stdout", io.StringIO()):
            rc = kit.main(["--repo", "o/r", "--run", "50"], get=fake_get, run_git=fake_git,
                          post=lambda num, _body: posted_kit.append(num))
        self.assertEqual(rc, 0)
        self.assertEqual(posted_kit, [101, 102])

    def test_stable_next_and_nightly_golden_parallel(self) -> None:
        from types import SimpleNamespace

        sn = _load_script("stable_next_w141", "stable_next.py")
        ng = _load_script("nightly_golden_w141", "nightly_golden.py")

        # 1. stable_next: 3-way check_publication + 2-way crash_delta.
        pub_barrier = threading.Barrier(3, timeout=5.0)
        store = {
            "nightly-next/next/pulled.json": b"[]",
            "nightly-next/stable/pulled.json": b"[]",
            "nightly-next/next/verdicts/101.json": b'{"build":"101","verdict":"pass"}',
        }

        def fake_read_live(key: str):
            pub_barrier.wait()
            return store.get(key)

        sn.check_publication(SimpleNamespace(read_live=fake_read_live), 101)

        scan_barrier = threading.Barrier(2, timeout=5.0)

        class FakeRatchet:
            WAIVED = "waived"

            @staticmethod
            def scan_tree(root: str, _quiet: bool):
                scan_barrier.wait()
                return SimpleNamespace(counts={}, waived={}, banned_files={})

            @staticmethod
            def load_baseline(_path: str):
                return {}

            @staticmethod
            def baseline_rows(_data):
                return {}

        with mock.patch.object(sn, "_ratchet_module", return_value=FakeRatchet):
            self.assertEqual(sn.crash_delta(Path("/tmp/a"), Path("/tmp/b")), [])

        # 2. nightly_golden.alert overlaps search/issues with last_golden + suspects.
        alert_barrier = threading.Barrier(2, timeout=5.0)
        posted: list[tuple] = []

        def fake_last_golden(_repo: str) -> str:
            alert_barrier.wait()
            return "9" * 40

        def fake_gh_json(path: str):
            if path.startswith("search/issues"):
                alert_barrier.wait()
                return {"total_count": 0}
            return {"commits": [{"sha": "2" * 40, "commit": {"message": "fix (#123)"}}]}

        with mock.patch.object(ng, "last_golden", new=fake_last_golden), \
                mock.patch.object(ng, "gh_json", new=fake_gh_json), \
                mock.patch.object(ng, "gh_call", side_effect=lambda *a, **k: posted.append(a) or True), \
                mock.patch("sys.stdout", io.StringIO()):
            self.assertEqual(ng.alert("o/r", "2" * 40, "A.swift:1:1: error: x", "nightly", "https://run"), 0)
        self.assertEqual(len(posted), 1)

    def test_cmux_tui_tree_key_single_mktree_and_head_built_parallel(self) -> None:
        tk = _load_script("cmux_tui_tree_key_w143", "cmux_tui_tree_key.py")
        hb = _load_script("cmux_machine_channel_head_built_w143", "cmux_machine_channel_head_built.py")

        # 1. cmux_tui_tree_key v2 folds cmux-tui docs stripping into the single `git mktree --batch`
        #    process (no separate `git mktree -z` spawn) and produces bit-exact keys.
        with tempfile.TemporaryDirectory() as td:
            repo = Path(td)
            env = {
                **os.environ,
                "GIT_CONFIG_GLOBAL": os.devnull,
                "GIT_CONFIG_NOSYSTEM": "1",
                "GIT_AUTHOR_NAME": "t",
                "GIT_AUTHOR_EMAIL": "t@t",
                "GIT_COMMITTER_NAME": "t",
                "GIT_COMMITTER_EMAIL": "t@t",
            }
            subprocess.run(["git", "init", "-q"], cwd=repo, env=env, check=True)
            for rel, body in (
                ("foo/sub/a.txt", "sub\n"),
                ("foo-bar", "dash\n"),
                ("foo.txt", "dot\n"),
                ("cmux-tui/src/lib.rs", "fn main() {}\n"),
                ("cmux-tui/docs/readme.md", "docs\n"),
                ("cmux-tui/Cargo.toml", "[package]\n"),
            ):
                p = repo / rel
                p.parent.mkdir(parents=True, exist_ok=True)
                p.write_text(body, encoding="utf-8")
            subprocess.run(["git", "add", "."], cwd=repo, env=env, check=True)
            subprocess.run(["git", "commit", "-qm", "init"], cwd=repo, env=env, check=True)

            inputs_file = repo / "inputs.txt"
            inputs_file.write_text("tree cmux-tui\ntree foo\nblob foo-bar\nblob foo.txt\n", encoding="utf-8")
            spawned: list[list[str]] = []
            orig_run = tk.run_bounded

            def spy_run(cmd, *a, **kw):
                spawned.append(list(cmd))
                return orig_run(cmd, *a, **kw)

            with mock.patch.object(tk, "ROOT", repo), \
                    mock.patch.object(tk, "INPUTS", inputs_file), \
                    mock.patch.object(tk, "run_bounded", side_effect=spy_run):
                v2_key = tk.tree_key("HEAD", "v2")
                v2_legacy = tk.tree_key("HEAD", "v2-legacy")
            self.assertRegex(v2_key, r"^[0-9a-f]{40}$")
            self.assertNotEqual(v2_key, v2_legacy)  # v2 strips cmux-tui/docs
            self.assertFalse(any("mktree" in cmd for cmd in spawned), spawned)

            # Verify cmux-tui docs stripping matches `git mktree -z --missing` oracle bit-for-bit.
            raw_tui = subprocess.check_output(["git", "ls-tree", "-z", "HEAD:cmux-tui"], cwd=repo, env=env)
            runtime = b"".join(e + b"\0" for e in raw_tui.split(b"\0") if e and e.split(b"\t", 1)[1] != b"docs")
            tui_oid = subprocess.check_output(["git", "mktree", "-z", "--missing"], cwd=repo, env=env, input=runtime).decode().strip()
            foo_oid = subprocess.check_output(["git", "rev-parse", "HEAD:foo"], cwd=repo, env=env, text=True).strip()
            dash_oid = subprocess.check_output(["git", "rev-parse", "HEAD:foo-bar"], cwd=repo, env=env, text=True).strip()
            dot_oid = subprocess.check_output(["git", "rev-parse", "HEAD:foo.txt"], cwd=repo, env=env, text=True).strip()
            oracle = subprocess.check_output(
                ["git", "mktree", "--missing"], cwd=repo, env=env, text=True,
                input=f"040000 tree {tui_oid}\tcmux-tui\n040000 tree {foo_oid}\tfoo\n100755 blob {dash_oid}\tfoo-bar\n100755 blob {dot_oid}\tfoo.txt\n",
            ).strip()
            self.assertEqual(v2_key, oracle)

        # 2. cmux_machine_channel_head_built runs head-run and earlier-branch artifact checks in parallel.
        both = [{"name": f"machine-channel-cmux-tui-{t}", "expired": False} for t in hb.TARGETS]
        head_barrier = threading.Barrier(2, timeout=5.0)
        branch_barrier = threading.Barrier(2, timeout=5.0)

        def fake_api(path: str):
            if "head_sha=" in path:
                return {"workflow_runs": [{"id": 20}, {"id": 19}]}
            if "branch=" in path:
                return {"workflow_runs": [{"id": 15, "head_sha": "b" * 40}, {"id": 14, "head_sha": "c" * 40}]}
            if "/runs/20/" in path or "/runs/19/" in path:
                head_barrier.wait()
                return {"artifacts": []}
            if "/runs/15/" in path or "/runs/14/" in path:
                branch_barrier.wait()
                return {"artifacts": both}
            raise AssertionError(path)

        got = hb.built(
            fake_api, "a" * 40, "machine-channel-", key="d" * 40, branch="lane/x",
            key_of=lambda sha: "d" * 40 if sha == "c" * 40 else "e" * 40,
        )
        self.assertEqual(got, 14)


class RiskTierWave145Tests(unittest.TestCase):
    """Wave 145: risk_tier.py single cat-file --batch + parallel rust_sources / recent_reverts / human_ok_by."""

    @staticmethod
    def _load():
        return _load_script("risk_tier_w145", "risk_tier.py")

    def test_git_files_uses_single_cat_file_batch_and_dedups_oids(self) -> None:
        rt = self._load()
        with tempfile.TemporaryDirectory() as tmp:
            repo = Path(tmp)
            subprocess.run(["git", "-C", tmp, "init", "-q"], check=True)
            (repo / "a.rs").write_text("fn a() {}\n", encoding="utf-8")
            (repo / "b.rs").write_text("fn a() {}\n", encoding="utf-8")  # duplicate OID
            (repo / "c.rs").write_text("fn c() {}\n", encoding="utf-8")
            (repo / "bin.rs").write_bytes(b"\xff\xfe\x00\x01")
            subprocess.run(["git", "-C", tmp, "add", "."], check=True)
            subprocess.run(
                ["git", "-C", tmp, "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "-m", "init"],
                check=True,
            )
            calls: list[list[str]] = []
            real_run = rt.run_bounded

            def spy(cmd, **kw):
                calls.append(list(cmd))
                return real_run(cmd, **kw)

            with mock.patch.object(rt, "run_bounded", new=spy):
                got = rt.git_files(tmp, "HEAD", ["a.rs", "b.rs", "c.rs", "bin.rs", "missing.rs"])
            self.assertEqual(got, {"a.rs": "fn a() {}\n", "b.rs": "fn a() {}\n", "c.rs": "fn c() {}\n"})
            batch_calls = [c for c in calls if "cat-file" in c and "--batch" in c]
            blob_calls = [c for c in calls if "cat-file" in c and "blob" in c]
            self.assertEqual(len(batch_calls), 1)
            self.assertEqual(blob_calls, [])

    def test_git_files_falls_back_when_batch_truncates(self) -> None:
        rt = self._load()
        oid_a, oid_b = "1" * 40, "2" * 40
        ls_out = f"100644 blob {oid_a}\ta.rs\x00100644 blob {oid_b}\tb.rs\x00"

        def fake_run(cmd, **kw):
            if "ls-tree" in cmd:
                return subprocess.CompletedProcess(cmd, 0, ls_out, "")
            if "config" in cmd:
                return subprocess.CompletedProcess(cmd, 1, "", "")
            if "--batch" in cmd:
                body = b"fn a() {}\n"
                hdr = f"{oid_a} blob {len(body)}\n".encode()
                return subprocess.CompletedProcess(cmd, 128, hdr + body + b"\n", b"")
            if "blob" in cmd and cmd[-1] == oid_b:
                return subprocess.CompletedProcess(cmd, 0, b"fn b() {}\n", b"")
            return subprocess.CompletedProcess(cmd, 1, b"", b"")

        with mock.patch.object(rt, "run_bounded", new=fake_run):
            got = rt.git_files("/tmp/fake", "HEAD", ["a.rs", "b.rs"])
        self.assertEqual(got, {"a.rs": "fn a() {}\n", "b.rs": "fn b() {}\n"})

    def test_rust_sources_fetches_remote_paths_in_parallel_and_propagates_rate_limit(self) -> None:
        rt = self._load()
        barrier = threading.Barrier(4, timeout=5)

        def fake_gh(cmd):
            barrier.wait()
            endpoint = cmd[-1]
            if "bad.rs" in endpoint:
                raise subprocess.CalledProcessError(1, cmd)
            return f"// {endpoint}\n"

        paths = {f"k{i}": f"src/f{i}.rs" for i in range(3)}
        paths["kbad"] = "src/bad.rs"
        with mock.patch.object(rt, "gh_run", new=fake_gh):
            got = rt.rust_sources("o/r", "a" * 40, paths, repo_dir=None)
        self.assertEqual(set(got.keys()), {"k0", "k1", "k2"})

        def fake_rl(cmd):
            raise rt.RateLimited(1, cmd, endpoint="repos/o/r/contents", status=403, reset=None)

        with mock.patch.object(rt, "gh_run", new=fake_rl):
            with self.assertRaises(rt.RateLimited):
                rt.rust_sources("o/r", "a" * 40, {"a": "a.rs", "b": "b.rs"}, repo_dir=None)

    def test_recent_reverts_blames_multiple_files_concurrently_and_preserves_unread_order(self) -> None:
        rt = self._load()
        barrier = threading.Barrier(2, timeout=5)
        now = 1_800_000_000.0
        recent_ts = int(now - 3600)
        sha1, sha2 = "a" * 40, "b" * 40

        def fake_run(cmd, **kw):
            if "config" in cmd:
                return subprocess.CompletedProcess(cmd, 1, "", "")
            if "blame" in cmd:
                barrier.wait()
                path = cmd[-1]
                if path == "a.rs":
                    return subprocess.CompletedProcess(
                        cmd, 0, f"{sha1} 1 1 1\ncommitter-time {recent_ts}\nsummary fix a (#123)\n\told a\n", "",
                    )
                return subprocess.CompletedProcess(cmd, 1, "", "err")
            if "show" in cmd:
                return subprocess.CompletedProcess(cmd, 0, "+old_line_alpha();\n", "")
            return subprocess.CompletedProcess(cmd, 0, "", "")

        entries = [
            {"filename": "a.rs", "status": "modified", "patch": "@@ -1,1 +1,1 @@\n-old_line_alpha();\n+new_a();\n"},
            {"filename": "b.rs", "status": "modified", "patch": "@@ -1,1 +1,1 @@\n-old_line_beta();\n+new_b();\n"},
        ]
        unread: list[str] = []
        with mock.patch.object(rt, "run_bounded", new=fake_run):
            got = rt.recent_reverts(entries, "/tmp/fake", "c" * 40, own=999, now=now, unread=unread, budget=30)
        self.assertEqual(got, {123: ["a.rs"]})
        self.assertEqual(unread, ["b.rs"])

    def test_recent_reverts_single_file_shows_multiple_commits_concurrently(self) -> None:
        rt = self._load()
        barrier = threading.Barrier(2, timeout=5)
        now = 1_800_000_000.0
        recent_ts = int(now - 3600)
        sha1, sha2 = "a" * 40, "b" * 40

        def fake_run(cmd, **kw):
            if "config" in cmd:
                return subprocess.CompletedProcess(cmd, 1, "", "")
            if "blame" in cmd:
                out = (
                    f"{sha1} 1 1 1\ncommitter-time {recent_ts}\nsummary first (#101)\n\tone\n"
                    f"{sha2} 2 2 1\ncommitter-time {recent_ts}\nsummary second (#102)\n\ttwo\n"
                )
                return subprocess.CompletedProcess(cmd, 0, out, "")
            if "show" in cmd:
                barrier.wait()
                if sha1 in cmd:
                    return subprocess.CompletedProcess(cmd, 0, "+removed_one();\n", "")
                return subprocess.CompletedProcess(cmd, 0, "+removed_two();\n", "")
            return subprocess.CompletedProcess(cmd, 0, "", "")

        entries = [
            {"filename": "x.rs", "status": "modified",
             "patch": "@@ -1,2 +1,1 @@\n-removed_one();\n-removed_two();\n+replacement();\n"},
        ]
        with mock.patch.object(rt, "run_bounded", new=fake_run):
            got = rt.recent_reverts(entries, "/tmp/fake", "c" * 40, own=999, now=now, budget=30)
        self.assertEqual(got, {101: ["x.rs"], 102: ["x.rs"]})

    def test_human_ok_by_overlaps_comments_and_reviews(self) -> None:
        rt = self._load()
        head_sha = "d" * 40
        barrier = threading.Barrier(2, timeout=5)

        def fake_items(endpoint):
            barrier.wait()
            if "/comments" in endpoint:
                return []
            if "/reviews" in endpoint:
                return [{
                    "user": {"type": "User", "login": "alice"},
                    "author_association": "MEMBER",
                    "commit_id": head_sha,
                    "state": "APPROVED",
                    "submitted_at": "2026-12-29T00:00:00Z",
                    "body": "",
                }]
            return []

        pr = {"head": {"sha": head_sha}, "user": {"login": "bob"}, "labels": [], "body": ""}
        with mock.patch.object(rt, "gh_items", new=fake_items):
            signed, blocked = rt.human_ok_by("o/r", "7", pr)
        self.assertEqual(signed, f"@alice shipped {head_sha[:12]}")
        self.assertFalse(blocked)


class GeneratedFilesGuardWave147Tests(unittest.TestCase):
    """Wave 147: generated_files_guard.py batched rules_at, lazy base_tracked, parallel header scan & hand_edits."""

    @staticmethod
    def _load():
        return _load_script("generated_files_guard_w147", "generated_files_guard.py")

    def _init_repo(self, tmp: str) -> Path:
        repo = Path(tmp)
        subprocess.run(["git", "-C", tmp, "init", "-q", "-b", "main"], check=True)
        return repo

    def _commit(self, tmp: str, msg: str) -> str:
        subprocess.run(["git", "-C", tmp, "add", "-A"], check=True)
        subprocess.run(
            ["git", "-C", tmp, "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "-m", msg],
            check=True,
        )
        return subprocess.run(
            ["git", "-C", tmp, "rev-parse", "HEAD"], capture_output=True, text=True, check=True
        ).stdout.strip()

    def test_check_batches_rules_skips_base_ls_tree_and_single_ls_files(self) -> None:
        gfg = self._load()
        with tempfile.TemporaryDirectory() as tmp:
            repo = self._init_repo(tmp)
            (repo / "scripts/ci").mkdir(parents=True)
            manifest = {"conventions": ["**/*.generated.*"], "committed": [], "generators": []}
            (repo / "scripts/ci/generated-files.json").write_text(json.dumps(manifest), encoding="utf-8")
            (repo / "scripts/ci/generated-files-baseline.txt").write_text("legacy.rs\n", encoding="utf-8")
            (repo / "legacy.rs").write_text("// GENERATED by old.py\n", encoding="utf-8")
            # 270 regular files to exercise the parallel chunked header scanner (>= 256 threshold).
            (repo / "src").mkdir()
            for i in range(270):
                (repo / f"src/f{i:03d}.rs").write_text(f"pub fn f{i}() {{}}\n", encoding="utf-8")
            (repo / "src/link.rs").symlink_to("f000.rs")
            base = self._commit(tmp, "base")

            (repo / "src/f000.rs").write_text("pub fn f0() { let _ = 1; }\n", encoding="utf-8")
            head = self._commit(tmp, "head")

            git_cmds: list[list[str]] = []
            real_run = gfg.subprocess.run

            def spy_run(cmd, *a, **kw):
                git_cmds.append(list(cmd))
                return real_run(cmd, *a, **kw)

            with mock.patch.object(gfg.subprocess, "run", new=spy_run):
                errors, notes = gfg.check(repo, base, head)
            self.assertEqual(errors, [])
            self.assertEqual(notes, [])
            # Zero `git show` calls (rules_at used TemporaryFile-fed cat-file --batch).
            self.assertEqual([c for c in git_cmds if "show" in c], [])
            # Zero `git ls-tree -r` calls (no new baseline/exports -> lazy base_tracked skipped).
            self.assertEqual([c for c in git_cmds if "ls-tree" in c and "-r" in c], [])
            # Single `git ls-files` call (reused for uncovered_generated + stale baseline check).
            self.assertEqual(len([c for c in git_cmds if "ls-files" in c]), 1)

            # Adding an untracked baseline line DOES trigger base_tracked and rejects it.
            (repo / "scripts/ci/generated-files-baseline.txt").write_text("legacy.rs\nbrand_new.rs\n", encoding="utf-8")
            head2 = self._commit(tmp, "bad baseline")
            errors2, _notes2 = gfg.check(repo, base, head2)
            self.assertTrue(any("brand_new.rs" in e for e in errors2), errors2)

    def test_hand_edits_runs_distinct_generator_checks_in_parallel(self) -> None:
        gfg = self._load()
        with tempfile.TemporaryDirectory() as tmp:
            repo = Path(tmp)
            (repo / "g1.py").write_text("pass\n", encoding="utf-8")
            (repo / "g2.py").write_text("pass\n", encoding="utf-8")
            rules = gfg.Rules(
                generators=[
                    gfg.Generator("g1", "g1.py", ["out1.txt"], ["in1.txt"], "committed", ["--check"]),
                    gfg.Generator("g2", "g2.py", ["out2.txt"], ["in2.txt"], "committed", ["--check"]),
                ],
                conventions=[], committed=[], baseline=set(),
            )
            barrier = threading.Barrier(2, timeout=5)

            def fake_run_check(r, script, args, until=None):
                barrier.wait()
                return subprocess.CompletedProcess([str(script)], 0, "", "")

            with mock.patch.object(gfg, "run_check", new=fake_run_check):
                errors = gfg.hand_edits(rules, [("M", "out1.txt"), ("M", "out2.txt")], repo=repo)
            self.assertEqual(errors, [])


class NightlyBuildStateWave149Tests(unittest.TestCase):
    """Wave 149: nightly_build_state.py parallel toolchain_identity, input_key, structure_changed, tree_bytes."""

    @staticmethod
    def _load():
        return _load_script("nightly_build_state_w149", "nightly_build_state.py")

    def test_toolchain_identity_and_input_key_overlap_and_tree_bytes_parallel(self) -> None:
        nbs = self._load()
        barrier = threading.Barrier(2, timeout=5)

        def fake_co(cmd, **kw):
            barrier.wait()
            return "Xcode 27.2\n" if cmd[0] == "xcodebuild" else "27B52\n"

        with mock.patch.object(nbs.subprocess, "check_output", new=fake_co), \
             mock.patch.dict(os.environ, {"DEVELOPER_DIR": "/Dev"}):
            ident = nbs.toolchain_identity()
        self.assertEqual(ident, "/Dev\nXcode 27.2\n27B52\n")

        key_barrier = threading.Barrier(2, timeout=5)

        def fake_step(_ws):
            key_barrier.wait()
            return "step-body"

        def fake_git(_ws, *args):
            key_barrier.wait()
            return "100644 blob " + "a" * 40 + "\tPackage.resolved\n"

        with mock.patch.object(nbs, "build_step", new=fake_step), \
             mock.patch.object(nbs, "git", new=fake_git):
            key = nbs.input_key(Path("/tmp/ws"), "tc", env={})
        self.assertEqual(len(key), 64)

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            for i in range(4):
                d = root / f"d{i}"
                d.mkdir()
                (d / "f").write_bytes(b"z" * 120)
            self.assertEqual(nbs.tree_bytes(root), 480)
            self.assertGreater(nbs.tree_bytes(root, limit=150), 150)

    def test_structure_changed_batches_conditionals_and_parallelizes_unit_import_set(self) -> None:
        nbs = self._load()
        with tempfile.TemporaryDirectory() as tmp:
            repo = Path(tmp)
            subprocess.run(["git", "-C", tmp, "init", "-q", "-b", "main"], check=True)
            (repo / "Packages/P/Sources/ModA").mkdir(parents=True)
            (repo / "Packages/P/Sources/ModA/A.swift").write_text("import Foundation\nlet a = 1\n", encoding="utf-8")
            subprocess.run(["git", "-C", tmp, "add", "-A"], check=True)
            subprocess.run(
                ["git", "-C", tmp, "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "-m", "base"],
                check=True,
            )
            base = subprocess.run(
                ["git", "-C", tmp, "rev-parse", "HEAD"], capture_output=True, text=True, check=True
            ).stdout.strip()
            (repo / "Packages/P/Sources/ModA/A.swift").write_text(
                "import Foundation\nimport AppKit\nlet a = 1\n", encoding="utf-8"
            )
            subprocess.run(["git", "-C", tmp, "add", "-A"], check=True)
            subprocess.run(
                ["git", "-C", tmp, "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "-m", "head"],
                check=True,
            )

            barrier = threading.Barrier(2, timeout=5)
            real_unit_set = nbs.unit_import_set

            def spy_unit(ws, rev, unit):
                barrier.wait()
                return real_unit_set(ws, rev, unit)

            with mock.patch.object(nbs, "unit_import_set", new=spy_unit):
                got = nbs.structure_changed(repo, base)
            self.assertIn("the import set of Packages/P/Sources/ModA", got)

            # Conditional import detected via single cat-file --batch (0 git show calls).
            (repo / "Packages/P/Sources/ModA/A.swift").write_text(
                "#if os(macOS)\nimport AppKit\n#endif\nlet a = 1\n", encoding="utf-8"
            )
            subprocess.run(["git", "-C", tmp, "add", "-A"], check=True)
            subprocess.run(
                ["git", "-C", tmp, "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "-m", "cond"],
                check=True,
            )
            got_cond = nbs.structure_changed(repo, base)
            self.assertIn("conditional-compilation line around an import", got_cond)


class E2eWarmDerivedDataWave151Tests(unittest.TestCase):
    """Wave 151: e2e_warm_derived_data.py parallel record/replay, overlapped tracked_paths, single CLI scan."""

    @staticmethod
    def _load():
        return _load_script("e2e_warm_derived_data_w151", "e2e_warm_derived_data.py")

    def test_parallel_record_replay_and_single_tracked_paths_in_main(self) -> None:
        warm = self._load()
        with tempfile.TemporaryDirectory() as tmp:
            repo = Path(tmp) / "repo"
            repo.mkdir()
            subprocess.run(["git", "-C", str(repo), "init", "-q", "-b", "main"], check=True)
            (repo / "src").mkdir()
            # 300 files (> _PARALLEL_CHUNK=256) to exercise multi-chunk parallel record & replay.
            for i in range(300):
                (repo / f"src/f{i:03d}.swift").write_text(f"let v{i} = {i}\n", encoding="utf-8")
            subprocess.run(["git", "-C", str(repo), "add", "-A"], check=True)
            subprocess.run(
                ["git", "-C", str(repo), "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "-m", "init"],
                check=True,
            )
            (repo / ".ci-source-packages/pkg").mkdir(parents=True)
            (repo / ".ci-source-packages/pkg/Dep.swift").write_text("let dep = 1\n", encoding="utf-8")

            manifest = Path(tmp) / "manifest.json"
            tracked_calls = 0
            real_tracked = warm.tracked_paths

            def spy_tracked(ws: Path):
                nonlocal tracked_calls
                tracked_calls += 1
                return real_tracked(ws)

            with mock.patch.object(warm, "tracked_paths", new=spy_tracked):
                rc = warm.main(["e2e_warm_derived_data.py", "record", str(repo), str(manifest)])
            self.assertEqual(rc, 0)
            self.assertEqual(tracked_calls, 1)  # CLI record no longer scans tracked_paths twice
            recorded = json.loads(manifest.read_text(encoding="utf-8"))
            self.assertIn("src/f000.swift", recorded)
            self.assertIn("src/f299.swift", recorded)
            self.assertIn(".ci-source-packages/pkg/Dep.swift", recorded)

            # Mutate one file, replay should restore 300 unchanged and mark 1 changed, with 1 tracked_paths call.
            (repo / "src/f000.swift").write_text("let v0 = 999\n", encoding="utf-8")
            tracked_calls = 0
            with mock.patch.object(warm, "tracked_paths", new=spy_tracked):
                restored, changed = warm.replay(repo, recorded)
            self.assertEqual((restored, changed), (300, 1))
            self.assertEqual(tracked_calls, 1)


class ReuseReleaseProductWave153Tests(unittest.TestCase):
    """Wave 153: reuse_release_product.py streaming pigz/gzip pack & unpack, parallel product_digest, overlapped contract & restore."""

    @staticmethod
    def _load():
        return _load_script("reuse_release_product_w153", "reuse_release_product.py")

    def test_pack_and_streaming_unpack_zero_copy_both_native_and_python_fallback(self) -> None:
        import tarfile
        import zipfile

        rr = self._load()
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            derived = root / "producer"
            app = derived / Path(rr.APP_REL)
            (app / "Contents/MacOS").mkdir(parents=True)
            (app / "Contents/Resources").mkdir(parents=True)
            for idx in range(12):
                p = app / "Contents/Resources" / f"res-{idx:02d}.bin"
                p.write_bytes(f"payload-{idx}-".encode() * 512)
            (app / "Contents/MacOS/cmux").write_bytes(b"\xcf\xfa\xed\xfe" + b"x" * 2048)
            (app / "Contents/MacOS/cmux").chmod(0o755)
            (app / "Contents/CurrentLink").symlink_to("MacOS/cmux")
            receipt_path = derived / Path(rr.RECEIPT_REL)
            receipt_path.parent.mkdir(parents=True, exist_ok=True)
            digest_expected = rr.product_digest(app)
            receipt_path.write_text(json.dumps({"schema_version": 1, "product_sha256": digest_expected}), encoding="utf-8")

            # Verify parallel product_digest matches serial Path.lstat fallback bit-for-bit.
            real_lstat = Path.lstat
            with mock.patch.object(Path, "lstat", autospec=True, side_effect=real_lstat):
                self.assertEqual(rr.product_digest(app), digest_expected)

            for disable_pigz in ("0", "1"):
                with self.subTest(disable_pigz=disable_pigz):
                    env = {"CMUX_DISABLE_PIGZ": disable_pigz}
                    inner = root / f"release-{disable_pigz}.tar.gz"
                    outer = root / f"artifact-{disable_pigz}.zip"
                    staging = root / f"staging-{disable_pigz}"
                    staging.mkdir()
                    with mock.patch.dict(os.environ, env, clear=False):
                        rr.pack(derived, inner)
                        with zipfile.ZipFile(outer, "w") as zf:
                            zf.write(inner, rr.ARCHIVE_NAME)
                        art_digest = "sha256:" + rr.sha256_file(outer)
                        rr.unpack(outer, staging, art_digest)
                    # Streaming unpack must never materialize the intermediate .tar.gz on disk.
                    self.assertFalse((staging / rr.ARCHIVE_NAME).exists())
                    self.assertEqual(rr.product_digest(staging / Path(rr.APP_REL)), digest_expected)
                    self.assertTrue((staging / Path(rr.APP_REL) / "Contents/CurrentLink").is_symlink())

                    # Corrupt gzip payload must raise tarfile.ReadError in both modes.
                    bad_zip = root / f"bad-{disable_pigz}.zip"
                    with zipfile.ZipFile(bad_zip, "w") as zf:
                        zf.writestr(rr.ARCHIVE_NAME, b"not-a-valid-gzip-stream")
                    bad_digest = "sha256:" + rr.sha256_file(bad_zip)
                    bad_stage = root / f"bad-stage-{disable_pigz}"
                    bad_stage.mkdir()
                    with mock.patch.dict(os.environ, env, clear=False):
                        with self.assertRaises(tarfile.ReadError):
                            rr.unpack(bad_zip, bad_stage, bad_digest)

    def test_contract_and_restore_overlap_independent_probes(self) -> None:
        import shutil
        import zipfile

        rr = self._load()
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            # 1. contract() overlaps app_host_reuse.contract(), 2 git rev-parse calls, and sha256_file.
            pkg_rel = Path("cmux.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved")
            (root / pkg_rel).parent.mkdir(parents=True)
            (root / pkg_rel).write_text('{"version": 3}\n', encoding="utf-8")
            contract_barrier = threading.Barrier(4, timeout=5.0)
            real_sha = rr.sha256_file

            def fake_base_contract():
                contract_barrier.wait()
                return {"xcode": "Xcode 26.3", "sdk": "26C123"}

            def fake_read(*args):
                if args == ("git", "rev-parse", "HEAD^{tree}"):
                    contract_barrier.wait()
                    return "c" * 40
                if args == ("git", "-C", "ghostty", "rev-parse", "HEAD"):
                    contract_barrier.wait()
                    return "b" * 40
                raise AssertionError(f"unexpected read: {args}")

            def spy_sha(p: Path) -> str:
                contract_barrier.wait()
                return real_sha(p)

            env = {
                "CMUX_RELEASE_ARCHS": "arm64 x86_64",
                "CMUX_RELEASE_SOURCE_REVISION": "a" * 40,
                "CMUX_RELEASE_GHOSTTY_HELPER_SHA256": "e" * 64,
                "CMUX_RELEASE_GHOSTTY_HELPER_TOOLCHAIN_SHA256": "f" * 64,
                "CMUX_RELEASE_GHOSTTY_HELPER_SDK": "15.5",
                "CMUX_RELEASE_TUI_COMMIT": "1" * 40,
                "CMUX_RELEASE_TUI_MANIFEST_SHA256": "2" * 64,
            }
            old_cwd = os.getcwd()
            os.chdir(root)
            try:
                with mock.patch.dict(os.environ, env, clear=False), \
                        mock.patch.object(rr.app_host_reuse, "contract", new=fake_base_contract), \
                        mock.patch.object(rr.app_host_reuse, "read", new=fake_read), \
                        mock.patch.object(rr, "sha256_file", new=spy_sha):
                    got = rr.contract()
            finally:
                os.chdir(old_cwd)
            self.assertEqual(got["tree"], "c" * 40)
            self.assertEqual(got["ghostty_revision"], "b" * 40)

            # 2. restore() overlaps candidate producer_for checks and commit/digest/HEAD verification.
            producer = root / "prod"
            consumer = root / "cons"
            app = producer / Path(rr.APP_REL)
            (app / "Contents/MacOS").mkdir(parents=True)
            (app / "Contents/MacOS/cmux").write_bytes(b"app-bin")
            receipt = {
                "schema_version": 1,
                "contract": got,
                "revision": "a" * 40,
                "run_id": "12",
                "run_attempt": "1",
                "product_sha256": rr.product_digest(app),
            }
            rpath = producer / Path(rr.RECEIPT_REL)
            rpath.parent.mkdir(parents=True, exist_ok=True)
            rpath.write_text(json.dumps(receipt), encoding="utf-8")
            inner = root / "prod.tar.gz"
            rr.pack(producer, inner)
            outer = root / "prod.zip"
            with zipfile.ZipFile(outer, "w") as zf:
                zf.write(inner, rr.ARCHIVE_NAME)
            key = rr.app_host_reuse.key(got)
            good_art = {
                "id": 101,
                "name": rr.PREFIX + key + "-1",
                "size_in_bytes": outer.stat().st_size,
                "expired": False,
                "workflow_run": {"id": 12},
                "digest": "sha256:" + rr.sha256_file(outer),
            }
            bad_art = {
                "id": 102,
                "name": rr.PREFIX + key + "-1",
                "size_in_bytes": outer.stat().st_size,
                "expired": False,
                "workflow_run": {"id": 13},
                "digest": "sha256:" + rr.sha256_file(outer),
            }
            prod_barrier = threading.Barrier(2, timeout=5.0)
            verify_barrier = threading.Barrier(3, timeout=5.0)
            wf_path = ".git" + "hub/workflows/ci.yml"
            real_digest = rr.product_digest

            class _Api:
                repository = "manaflow-ai/cmux"

                def get(self, path: str):
                    if path.startswith("actions/runs/99/artifacts?"):
                        return {"artifacts": [good_art, bad_art]}
                    if path.startswith("actions/artifacts?"):
                        return {"artifacts": []}
                    if path == "actions/runs/12":
                        prod_barrier.wait()
                        return {
                            "id": 12, "path": wf_path, "event": "pull_request",
                            "head_repository": {"full_name": self.repository},
                            "run_attempt": 1, "head_sha": "a" * 40,
                            "html_url": "https://example.invalid/12",
                        }
                    if path == "actions/runs/13":
                        prod_barrier.wait()
                        return {
                            "id": 13, "path": wf_path, "event": "pull_request",
                            "head_repository": {"full_name": self.repository},
                            "run_attempt": 1, "head_sha": "9" * 40,
                            "html_url": "https://example.invalid/13",
                        }
                    if path.startswith("actions/runs/12/attempts/1/jobs"):
                        return {"jobs": [{"name": "release-build", "status": "completed", "conclusion": "success"}]}
                    if path == "git/commits/" + "a" * 40:
                        verify_barrier.wait()
                        return {"tree": {"sha": "c" * 40}}
                    raise AssertionError(path)

                def download(self, _aid, target: Path):
                    shutil.copyfile(outer, target)

            def spy_digest(p: Path) -> str:
                verify_barrier.wait()
                return real_digest(p)

            def spy_head(*args) -> str:
                self.assertEqual(args, ("git", "rev-parse", "HEAD"))
                verify_barrier.wait()
                return "d" * 40

            with mock.patch.object(rr, "product_digest", new=spy_digest), \
                    mock.patch.object(rr.app_host_reuse, "read", new=spy_head):
                res = rr.restore(_Api(), got, consumer, "99", 1)
            self.assertTrue(res["hit"], res)
            self.assertEqual(res["outcome"], "exact_restore")


class CargoLocksAndProductIdentityWave155Tests(unittest.TestCase):
    """Wave 155: fast_gate_cargo_locks.py overlay-aware prismd AC & lazy base_key + product_input_identity.py parallel local_identity."""

    def test_fast_gate_cargo_locks_overlay_aware_clean_and_lazy_base_key(self) -> None:
        cl = _load_script("fast_gate_cargo_locks_w155", "fast_gate_cargo_locks.py")
        with tempfile.TemporaryDirectory() as tmp:
            repo = Path(tmp) / "repo"
            (repo / "crate").mkdir(parents=True)
            (repo / "scripts/ci").mkdir(parents=True)
            (repo / "crate/Cargo.toml").write_text('[package]\nname="a"\nversion="0.1.0"\n', encoding="utf-8")
            (repo / "crate/Cargo.lock").write_text("ok\n", encoding="utf-8")
            (repo / "scripts/ci/helper.py").write_text("x = 1\n", encoding="utf-8")
            subprocess.run(["git", "-C", str(repo), "init", "-q"], check=True)
            subprocess.run(["git", "-C", str(repo), "add", "-A"], check=True)
            subprocess.run(
                ["git", "-C", str(repo), "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "-m", "base"],
                check=True,
            )
            base_sha = subprocess.run(
                ["git", "-C", str(repo), "rev-parse", "HEAD"], capture_output=True, text=True, check=True
            ).stdout.strip()
            # Overlay edit under scripts/ci/ must still be considered clean with allow_overlay=True,
            # while a non-overlay edit (crate/Cargo.toml) fails closed.
            (repo / "scripts/ci/helper.py").write_text("x = 2\n", encoding="utf-8")
            self.assertFalse(cl._prism_repo_is_clean(repo, allow_overlay=False))
            self.assertTrue(cl._prism_repo_is_clean(repo, allow_overlay=True))

            # On clean head (code == 0), base_key must NOT be built (only 1 _prism_build_lock_key call for HEAD).
            built_revs: list[str] = []
            real_build = cl._prism_build_lock_key

            def spy_build(r, rev, script, **kw):
                built_revs.append(rev)
                return real_build(r, rev, script, **kw)

            script = Path(tmp) / "fake.py"
            script.write_text("print('ok')\n", encoding="utf-8")
            with mock.patch.object(cl, "_prism_resolve_socket", return_value="/tmp/fake.sock"), \
                    mock.patch.object(cl, "_prism_build_lock_key", new=spy_build), \
                    mock.patch.object(cl, "_prism_ac_has", return_value=set()), \
                    mock.patch.object(cl, "_prism_ac_put", return_value=True), \
                    mock.patch.object(cl, "stale_locks", return_value=(0, set(), "ok\n")):
                rc = cl.main(["--repo", str(repo), "--base", base_sha, "--script", str(script)])
            self.assertEqual(rc, 0)
            self.assertEqual(built_revs, [base_sha])  # HEAD only; lazy base_key skipped on code == 0

            # Dirty non-overlay file fails closed even with allow_overlay=True.
            (repo / "crate/Cargo.toml").write_text('[package]\nname="dirty"\nversion="0.1.0"\n', encoding="utf-8")
            self.assertFalse(cl._prism_repo_is_clean(repo, allow_overlay=True))

    def test_product_input_identity_overlaps_local_identity_and_matches_source_fingerprint(self) -> None:
        pii = _load_script("product_input_identity_w155", "product_input_identity.py")
        oid_a = "a" * 40
        oid_b = "b" * 40
        oid_c = "c" * 40
        tree_text = (
            f"100644 blob {oid_a}\tSources/App.swift\n"
            f"100644 blob {oid_b}\tdocs/README.md\n"
            f"100644 blob {oid_c}\t./Packages/Core/Lib.swift\n"
        )
        req_env = "\n".join(f"      {k}: val" for k in sorted(pii.REQUIRED_PRODUCT_JOB_ENV_KEYS))
        wf_text = (
            "jobs:\n"
            f"  {pii.MACOS_ADMISSION_JOB}:\n"
            "    env:\n"
            f"{req_env}\n"
            "    steps:\n"
            "      - name: Compile\n"
            "        run: echo build\n"
        )
        barrier = threading.Barrier(2, timeout=5.0)

        def fake_check_output(cmd, **kw):
            barrier.wait()
            if "ls-tree" in cmd:
                return tree_text
            if "show" in cmd:
                return wf_text
            raise AssertionError(cmd)

        with mock.patch.object(pii.subprocess, "check_output", new=fake_check_output):
            ident = pii.local_identity("HEAD")
        expected_src = hashlib.sha256(
            f"100644 blob {oid_a}\tSources/App.swift\n100644 blob {oid_c}\tPackages/Core/Lib.swift\n".encode()
        ).hexdigest()
        self.assertEqual(ident["source"], expected_src)
        self.assertEqual(ident["algorithm"], pii.algorithm_fingerprint())


class DefaultsGuardWave157Tests(unittest.TestCase):
    """Wave 157: defaults_guard.py C-regex strip_swift_comments, single-pass freshness/defaults, and batched git ref reads."""

    @staticmethod
    def _load():
        return _load_script("defaults_guard_w157", "defaults_guard.py")

    def test_strip_swift_comments_exact_parity_across_edge_cases(self) -> None:
        dg = self._load()

        def reference_strip(text: str) -> str:
            output, i, block_depth = [], 0, 0
            while i < len(text):
                if block_depth:
                    if text.startswith("/*", i):
                        block_depth += 1
                        output.extend("  ")
                        i += 2
                    elif text.startswith("*/", i):
                        block_depth -= 1
                        output.extend("  ")
                        i += 2
                    else:
                        output.append("\n" if text[i] == "\n" else " ")
                        i += 1
                    continue
                if text.startswith("//", i):
                    output.extend("  ")
                    i += 2
                    while i < len(text) and text[i] != "\n":
                        output.append(" ")
                        i += 1
                    continue
                if text.startswith("/*", i):
                    block_depth = 1
                    output.extend("  ")
                    i += 2
                    continue
                if text[i] == '"':
                    end = i + 1
                    while end < len(text):
                        if text[end] == "\\":
                            end += 2
                        elif text[end] == '"':
                            end += 1
                            break
                        else:
                            end += 1
                    output.append(text[i:end])
                    i = end
                    continue
                output.append(text[i])
                i += 1
            return "".join(output)

        samples = [
            "let plain = 42\n",
            'let url = "https://example.invalid/a/*b*/" // trailing\nlet x = 1\n',
            'let esc = "quote \\" // still string" // comment\n',
            "/* outer /* nested \"*/\" still nested */ end */\nlet y = 2\n",
            "/* line1\n   line2\n   /* inner\n   */\n   line3 */\nlet z = 3\n",
            'let a = 1 // /* not a block\nlet b = 2\n',
            "/* unclosed\nstill comment\n",
            'let unclosed = "abc // def',
        ]
        for sample in samples:
            with self.subTest(sample=sample[:24]):
                self.assertEqual(dg.strip_swift_comments(sample), reference_strip(sample))

    def test_freshness_single_pass_and_git_ref_batches_ls_tree_and_cat_file(self) -> None:
        dg = self._load()
        with tempfile.TemporaryDirectory() as tmp:
            repo = Path(tmp)
            (repo / "plans/cmux-next").mkdir(parents=True)
            (repo / "schemas/settings/source").mkdir(parents=True)
            (repo / "schemas/settings/generator").mkdir(parents=True)
            (repo / "schemas/defaults").mkdir(parents=True)
            (repo / "scripts/cmux-next").mkdir(parents=True)
            (repo / "Packages/macOS/CmuxNext/Sources/CmuxNextSettings").mkdir(parents=True)
            (repo / "Packages/macOS/CmuxNext/Tests/CmuxNextSettingsTests").mkdir(parents=True)
            (repo / dg.ACTION_SURFACES).write_text(json.dumps({"actions": []}), encoding="utf-8")
            (repo / dg.SETTINGS_SCHEMA).write_text(json.dumps({"rows": [{"key": "a", "default": True}]}), encoding="utf-8")
            (repo / "Packages/macOS/CmuxNext/Sources/CmuxNextSettings/S.swift").write_text(
                'struct Demo {\n  static let flagEnabled = true\n  static let t = Tunable<Bool>.toggle("k", default: true)\n}\n',
                encoding="utf-8",
            )
            (repo / "schemas/settings/source/base.json").write_text("{}\n", encoding="utf-8")
            (repo / "schemas/settings/generator/gen.py").write_text("x = 1\n", encoding="utf-8")
            (repo / "schemas/settings/retired-keys.json").write_text("[]\n", encoding="utf-8")
            (repo / "scripts/cmux-next/gen-settings-sources.py").write_text("y = 2\n", encoding="utf-8")
            for p in dg.SETTINGS_EXPORTER_FILES:
                (repo / p).write_text("// test\n", encoding="utf-8")
            (repo / dg.SNAPSHOT).write_text(json.dumps({"defaults": {}}) + "\n", encoding="utf-8")

            subprocess.run(["git", "-C", str(repo), "init", "-q"], check=True)
            subprocess.run(["git", "-C", str(repo), "add", "-A"], check=True)
            subprocess.run(
                ["git", "-C", str(repo), "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "-m", "init"],
                check=True,
            )

            # 1. freshness() calls defaults() ONCE even when snapshot is stale.
            defaults_calls = 0
            real_defaults = dg.defaults

            def spy_defaults(tree):
                nonlocal defaults_calls
                defaults_calls += 1
                return real_defaults(tree)

            with mock.patch.object(dg, "defaults", new=spy_defaults):
                probs = dg.freshness(dg.Tree(None, repo))
            self.assertTrue(probs)
            self.assertEqual(defaults_calls, 1)

            # 2. defaults(Tree("HEAD", repo)) matches working tree and uses 0 `git show` calls and 1 strip per Swift file.
            strip_calls = 0
            real_strip = dg.strip_swift_comments

            def spy_strip(text):
                nonlocal strip_calls
                strip_calls += 1
                return real_strip(text)

            git_cmds: list[list[str]] = []
            real_run = dg.subprocess.run

            def spy_run(cmd, *a, **kw):
                git_cmds.append(list(cmd))
                return real_run(cmd, *a, **kw)

            wt_defaults = dg.defaults(dg.Tree(None, repo))
            with mock.patch.object(dg, "strip_swift_comments", new=spy_strip), \
                    mock.patch.object(dg.subprocess, "run", new=spy_run):
                git_defaults = dg.defaults(dg.Tree("HEAD", repo))
            self.assertEqual(git_defaults, wt_defaults)
            self.assertEqual(strip_calls, 1)  # 1 Swift file stripped once, not 3x
            self.assertEqual([c for c in git_cmds if "show" in c], [])
            self.assertEqual(len([c for c in git_cmds if "ls-tree" in c]), 1)

            # 3. settings_source_stamp(Tree("HEAD", repo)) matches working tree using 1 ls-tree (not 6).
            git_cmds.clear()
            wt_stamp = dg.settings_source_stamp(dg.Tree(None, repo))
            with mock.patch.object(dg.subprocess, "run", new=spy_run):
                git_stamp = dg.settings_source_stamp(dg.Tree("HEAD", repo))
            self.assertEqual(git_stamp, wt_stamp)
            self.assertEqual(len([c for c in git_cmds if "ls-tree" in c]), 1)


class BuildResultAndPrReceiptWave159Tests(unittest.TestCase):
    """Wave 159: build_result.py parallel pack/check/single-pass unpack + pr_receipt.py 3-way key overlap."""

    def test_build_result_parallel_pack_check_and_single_pass_unpack(self) -> None:
        br = _load_script("build_result_w159", "build_result.py")
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            src_root = root / "src"
            (src_root / "dist/bin").mkdir(parents=True)
            for idx in range(10):
                p = src_root / "dist/bin" / f"f{idx:02d}.bin"
                p.write_bytes(f"artifact-bytes-{idx}-".encode() * 256)
                if idx % 2 == 0:
                    p.chmod(0o755)
            store = root / "store"
            env = {
                "BUILD_RESULT_COMMIT": "a" * 40,
                "GITHUB_SERVER_URL": "https://github.com",
                "GITHUB_REPOSITORY": "manaflow-ai/cmux",
                "GITHUB_RUN_ID": "99",
                "GITHUB_RUN_ATTEMPT": "1",
            }
            result_key = "b" * 64
            manifest = br.pack(store, result_key, ["dist"], src_root, env)
            self.assertEqual(len(manifest["files"]), 10)

            dst_root = root / "dst"
            dst_root.mkdir()
            # Verify unpack calls _sha256 only during check() (10 times, NOT 20 times).
            sha_calls = 0
            sha_lock = threading.Lock()
            real_sha = br._sha256

            def spy_sha(p: Path) -> str:
                nonlocal sha_calls
                with sha_lock:
                    sha_calls += 1
                return real_sha(p)

            with mock.patch.object(br, "_sha256", new=spy_sha):
                hit, _line, commit = br.unpack(store, result_key, dst_root)
            self.assertTrue(hit)
            self.assertEqual(commit, "a" * 40)
            self.assertEqual(sha_calls, 10)
            self.assertEqual((dst_root / "dist/bin/f00.bin").read_bytes(), (src_root / "dist/bin/f00.bin").read_bytes())
            self.assertTrue(os.access(dst_root / "dist/bin/f00.bin", os.X_OK))

    def test_pr_receipt_key_overlaps_matcher_and_two_trees_with_exact_digest(self) -> None:
        pr = _load_script("pr_receipt_w159", "pr_receipt.py")
        barrier = threading.Barrier(3, timeout=5.0)
        after_tree = {
            "webviews/a.ts": ("100644", "1" * 40),
            "webviews/b.ts": ("100644", "2" * 40),
            "docs/readme.md": ("100644", "3" * 40),
        }
        before_tree = {
            "webviews/a.ts": ("100644", "1" * 40),
            "webviews/old.ts": ("100644", "4" * 40),
            "docs/readme.md": ("100644", "5" * 40),
        }

        def fake_matcher(_root: Path):
            barrier.wait()
            return lambda p: p.startswith("webviews/")

        def fake_tree(_root: Path, rev: str):
            barrier.wait()
            return after_tree if rev == "HEAD" else before_tree

        with mock.patch.dict(pr.MATCHERS, {"web-browser": fake_matcher}), \
                mock.patch.object(pr, "tree", new=fake_tree):
            got = pr.key("web-browser", Path("/tmp"), "HEAD", "HEAD^1", variant="v", env={"RUNNER_OS": "Linux", "RUNNER_ARCH": "X64"})
        expected_doc = {
            "v": pr.KEY_VERSION,
            "check": "web-browser",
            "variant": "v",
            "machine": {"RUNNER_OS": "Linux", "RUNNER_ARCH": "X64"},
            "definitions": {p: ["", ""] for p in pr.DEFINITIONS["web-browser"]},
            "files": [["webviews/a.ts", "100644", "1" * 40], ["webviews/b.ts", "100644", "2" * 40]],
            "changed": [
                ["webviews/b.ts", "", "", "100644", "2" * 40],
                ["webviews/old.ts", "100644", "4" * 40, "", ""],
            ],
        }
        expected = hashlib.sha256(json.dumps(expected_doc, sort_keys=True, separators=(",", ":")).encode()).hexdigest()
        self.assertEqual(got, expected)


class FastGatesAndFastCheckRouteWave161Tests(unittest.TestCase):
    """Wave 161: cmux_next_fast_gates.py batched rev/cat-file/overlap + fast_check_route.py cached globs & AST memo."""

    def test_fast_gates_batched_revs_cat_file_and_parallel_prepare_and_node_modules(self) -> None:
        import argparse  # noqa: PLC0415
        fg = _load_script("cmux_next_fast_gates_w161", "cmux_next_fast_gates.py")
        with tempfile.TemporaryDirectory() as tmp:
            repo = Path(tmp) / "repo"
            repo.mkdir()
            env = {**os.environ, "GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1"}
            subprocess.run(["git", "-C", str(repo), "init", "-q", "-b", "main"], env=env, check=True)
            (repo / "Packages").mkdir()
            (repo / "Packages/A.swift").write_text("struct A {}\n", encoding="utf-8")
            (repo / "scripts/cmux-next").mkdir(parents=True)
            (repo / "scripts/cmux-next/x.py").write_text("pass\n", encoding="utf-8")
            subprocess.run(["git", "-C", str(repo), "add", "-A"], env=env, check=True)
            subprocess.run(
                ["git", "-C", str(repo), "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "-m", "base"],
                env=env, check=True,
            )
            base = subprocess.run(
                ["git", "-C", str(repo), "rev-parse", "HEAD"], capture_output=True, text=True, env=env, check=True
            ).stdout.strip()
            subprocess.run(["git", "-C", str(repo), "checkout", "-q", "-b", "pr"], env=env, check=True)
            (repo / "Packages/B.swift").write_text("struct B {}\n", encoding="utf-8")
            subprocess.run(["git", "-C", str(repo), "add", "-A"], env=env, check=True)
            subprocess.run(
                ["git", "-C", str(repo), "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "-m", "pr"],
                env=env, check=True,
            )
            head = subprocess.run(
                ["git", "-C", str(repo), "rev-parse", "HEAD"], capture_output=True, text=True, env=env, check=True
            ).stdout.strip()
            subprocess.run(["git", "-C", str(repo), "checkout", "-q", "main"], env=env, check=True)
            subprocess.run(
                ["git", "-C", str(repo), "-c", "user.name=t", "-c", "user.email=t@t",
                 "merge", "--no-ff", "--no-edit", "-q", "pr"],
                env=env, check=True,
            )
            merge = subprocess.run(
                ["git", "-C", str(repo), "rev-parse", "HEAD"], capture_output=True, text=True, env=env, check=True
            ).stdout.strip()

            # 1. _revs resolves 3 commits in 1 git rev-parse subprocess.
            cmds: list[list[str]] = []
            real_run = fg.subprocess.run

            def spy_run(cmd, *a, **kw):
                cmds.append(list(cmd))
                return real_run(cmd, *a, **kw)

            with mock.patch.object(fg.subprocess, "run", new=spy_run):
                got_revs = fg._revs(repo, ("HEAD", "HEAD^1", "HEAD^2"))
            self.assertEqual(got_revs, [merge, base, head])
            self.assertEqual(len([c for c in cmds if "rev-parse" in c]), 1)

            # 2. export_tree checks all paths in 1 git cat-file --batch-check subprocess.
            cmds.clear()
            out_dir = Path(tmp) / "export"
            out_dir.mkdir()
            with mock.patch.object(fg.subprocess, "run", new=spy_run):
                fg.export_tree(repo, "HEAD", out_dir, paths=("Packages", "cmux-tui/crates", "scripts/cmux-next"))
            batch_checks = [c for c in cmds if "cat-file" in c and any("--batch-check" in a for a in c)]
            self.assertEqual(len(batch_checks), 1)
            self.assertTrue((out_dir / "Packages/A.swift").is_file())
            self.assertTrue((out_dir / "scripts/cmux-next/x.py").is_file())
            self.assertFalse((out_dir / "cmux-tui").exists())

            # 3. prepare() overlaps web_needed and checks_needed via Barrier(2).
            prep_barrier = threading.Barrier(2, timeout=5.0)

            def fake_web(_r, _b, _m):
                prep_barrier.wait()
                return True

            def fake_checks(_r, _ev, _b, _m):
                prep_barrier.wait()
                return False

            out_file = Path(tmp) / "gh-out"
            args = argparse.Namespace(
                event="pull_request", pr=None, head=head, base=base,
                remote="origin", output=out_file, repo=repo, tier="full",
            )
            with mock.patch.object(fg, "web_needed", new=fake_web), \
                    mock.patch.object(fg, "checks_needed", new=fake_checks), \
                    mock.patch("sys.stdout", io.StringIO()):
                rc = fg.prepare(args)
            self.assertEqual(rc, 0)
            self.assertIn("web=true\n", out_file.read_text(encoding="utf-8"))
            self.assertIn("checks=false\n", out_file.read_text(encoding="utf-8"))

            # 4. _share_base_node_modules overlaps _workspace_shares_deps across workspaces via Barrier(2).
            wt = Path(tmp) / "wt"
            for name in ("mux", "backend"):
                d = fg.TS_WORKSPACES[name][0]
                (repo / d / "node_modules").mkdir(parents=True)
                (wt / d).mkdir(parents=True)
                (wt / d / "package.json").write_text("{}", encoding="utf-8")
            share_barrier = threading.Barrier(2, timeout=5.0)

            def fake_shares(_r, _b, _d):
                share_barrier.wait()
                return True

            with mock.patch.object(fg, "_workspace_shares_deps", new=fake_shares):
                reused = fg._share_base_node_modules(repo, wt, base, ["mux", "backend"])
            self.assertEqual(reused, {"mux", "backend"})
            self.assertTrue((wt / "mux/node_modules").is_symlink())
            self.assertTrue((wt / "backend/node_modules").is_symlink())

            # 5. _rmtree_parallel removes multi-subdir scratch trees completely.
            scratch = Path(tmp) / "scratch"
            for sub in ("a", "b", "c"):
                (scratch / sub).mkdir(parents=True)
                (scratch / sub / "f.txt").write_text("x", encoding="utf-8")
            fg._rmtree_parallel([scratch])
            self.assertFalse(scratch.exists())

    def test_fast_check_route_cached_globs_single_pass_ast_and_memoized_check(self) -> None:
        fcr = _load_script("fast_check_route_w161", "fast_check_route.py")
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            wf_dir = root / (".git" + "hub/workflows")
            wf_dir.mkdir(parents=True)
            (root / "scripts/ci").mkdir(parents=True)
            (root / "docs").mkdir()
            (root / "docs/info.md").write_text("info\n", encoding="utf-8")
            # Shared helper imported by both scripts, with a docstring naming a tracked path that must be ignored.
            (root / "scripts/ci/shared_mod.py").write_text(
                '"""docs/info.md in docstring must be ignored."""\n'
                'DATA = "scripts/ci/data.txt"\n',
                encoding="utf-8",
            )
            (root / "scripts/ci/data.txt").write_text("ok\n", encoding="utf-8")
            (root / "scripts/ci/job_a.py").write_text("import shared_mod\n", encoding="utf-8")
            (root / "scripts/ci/job_b.py").write_text("import shared_mod\n", encoding="utf-8")

            wf_rel = ".git" + "hub/workflows/sample.yml"
            wf_body = (
                "name: sample\n"
                "on:\n"
                "  push:\n"
                "    branches:\n"
                "      - feat-cmux-next\n"
                "jobs:\n"
                "  fast-check-route:\n"
                f"    runs-on: {fcr.ROUTE_RUNS_ON}\n"
                "    outputs:\n"
                "      job_a: ${{ steps.route.outputs.job_a }}\n"
                "      job_b: ${{ steps.route.outputs.job_b }}\n"
                "    steps:\n"
                f"      - run: python3 scripts/ci/fast_check_route.py route --workflow {wf_rel}\n"
                "  job-a:\n"
                "    needs: fast-check-route\n"
                "    if: needs.fast-check-route.outputs.job_a != 'false'\n"
                "    steps:\n"
                "      - run: python3 scripts/ci/job_a.py\n"
                "  job-b:\n"
                "    needs: fast-check-route\n"
                "    if: needs.fast-check-route.outputs.job_b != 'false'\n"
                "    steps:\n"
                "      - run: python3 scripts/ci/job_b.py\n"
            )
            (root / wf_rel).write_text(wf_body, encoding="utf-8")
            (root / fcr.MAP).write_text(
                json.dumps({
                    "workflows": {
                        wf_rel: {
                            "job-a": {"inputs": ["scripts/ci/*.py", "scripts/ci/data.txt"]},
                            "job-b": {"inputs": ["scripts/ci/*.py", "scripts/ci/data.txt"]},
                        }
                    }
                }),
                encoding="utf-8",
            )
            files = [
                wf_rel,
                fcr.MAP,
                "scripts/ci/shared_mod.py",
                "scripts/ci/data.txt",
                "scripts/ci/job_a.py",
                "scripts/ci/job_b.py",
                "docs/info.md",
            ]
            tree = fcr.Tree(files)
            self.assertEqual(tree.dirs, {".git" + "hub", ".git" + "hub/workflows", "scripts", "scripts/ci", "docs"})
            self.assertTrue(tree.any_match("scripts/ci/*.py"))
            self.assertFalse(tree.any_match("missing/dir/*.py"))
            self.assertTrue(fcr.glob_matches("**/shared_mod.py", "scripts/ci/shared_mod.py"))

            # check() memoizes python_reads across jobs: shared_mod.py is AST-parsed ONCE, not twice!
            parsed_rels: list[str] = []
            real_py_reads = fcr.python_reads

            def spy_py_reads(path, rel, t):
                parsed_rels.append(rel)
                return real_py_reads(path, rel, t)

            with mock.patch.object(fcr, "python_reads", new=spy_py_reads):
                problems = fcr.check(root, files=files)
            self.assertEqual(problems, [])
            self.assertEqual(parsed_rels.count("scripts/ci/shared_mod.py"), 1)


_GIT_ENV_PATCH = mock.patch.dict(os.environ, {"GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1"})
_GIT_ENV_ON = False


def setUpModule() -> None:
    global _GIT_ENV_ON
    if _GIT_ENV_ON:
        return
    _GIT_ENV_PATCH.start()
    _GIT_ENV_ON = True


def tearDownModule() -> None:
    global _GIT_ENV_ON
    if not _GIT_ENV_ON:
        return
    _GIT_ENV_ON = False
    _GIT_ENV_PATCH.stop()


if __name__ == "__main__":
    unittest.main()
