#!/usr/bin/env python3
"""Exercise concurrent pack publication and the blocking public readback."""

from dataclasses import replace
import hashlib
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import threading
import unittest
from unittest.mock import patch


PUBLISHER = Path(__file__).resolve().parents[1] / "scripts/cmux-next/publish_language_packs.py"
sys.path.insert(0, str(PUBLISHER.parent))
import publish_language_packs as publisher


def pack(filename: Path, contents: bytes) -> publisher.Pack:
    digest = hashlib.sha256(contents).hexdigest()
    key = f"language-packs/{digest}/{filename.name}"
    return publisher.Pack(filename, key, f"https://files-next.cmux.com/{key}", digest, len(contents))


class PublishLanguagePacksTest(unittest.TestCase):
    def test_tool_pack_uploads_share_the_language_pack_queue(self):
        language = pack(Path("en.tar.zst"), b"language")
        tool = pack(Path("cmux-mobile-host.tar.zst"), b"tool")
        events = []

        with tempfile.TemporaryDirectory() as directory:
            tools = Path(directory) / "tools"
            tools.mkdir()
            (tools / "tool-packs.json").touch()
            with (
                patch.object(sys, "argv", [str(PUBLISHER), directory]),
                patch.dict(publisher.os.environ, {"CMUX_LANGUAGE_PACKS_BUCKET": "bucket", "R2_ENDPOINT": "endpoint"}),
                patch.object(publisher, "read_pin", side_effect=[[language], [tool]]),
                patch.object(publisher, "upload", side_effect=lambda item, *_: events.append(("upload", item))),
                patch.object(publisher, "verify", side_effect=lambda item, *, deadline: events.append(("verify", item))),
            ):
                self.assertEqual(publisher.main(), 0)

        self.assertCountEqual(events[:2], [("upload", language), ("upload", tool)])
        self.assertCountEqual(events[2:], [("verify", language), ("verify", tool)])

    def test_slow_pack_does_not_block_the_queue_and_all_uploads_precede_readbacks(self):
        packs = [pack(Path(f"pack-{i}.tar.zst"), b"pack") for i in range(publisher.WORKERS + 6)]
        first_wave = threading.Barrier(publisher.WORKERS)
        next_wave = threading.Event()
        lock = threading.Lock()
        uploaded = set()
        active = peak = 0

        def upload(item, _bucket, _endpoint):
            nonlocal active, peak
            index = packs.index(item)
            with lock:
                active += 1
                peak = max(active, peak)
            if index < publisher.WORKERS:
                first_wave.wait(timeout=5)
            if index == 0:
                self.assertTrue(next_wave.wait(timeout=5), "the slow pack blocked the queue")
            elif index == publisher.WORKERS:
                next_wave.set()
            with lock:
                active -= 1
                uploaded.add(item)

        def verify(_item, *, deadline):
            self.assertEqual(uploaded, set(packs))

        with patch.object(publisher, "upload", side_effect=upload), patch.object(publisher, "verify", side_effect=verify) as readbacks:
            publisher.publish(packs, "bucket", "endpoint")
        self.assertEqual(peak, publisher.WORKERS)
        self.assertCountEqual([call.args[0] for call in readbacks.call_args_list], packs)

    def test_failed_upload_drains_inflight_work_and_blocks_readbacks(self):
        slow, bad = [pack(Path(f"{name}.tar.zst"), b"pack") for name in ("slow", "bad")]
        slow_started = threading.Event()
        failed = threading.Event()
        slow_finished = threading.Event()

        def upload(item, _bucket, _endpoint):
            if item == slow:
                slow_started.set()
                self.assertTrue(failed.wait(timeout=5))
                slow_finished.set()
                return
            self.assertTrue(slow_started.wait(timeout=5))
            failed.set()
            raise RuntimeError("upload failed")

        with patch.object(publisher, "upload", side_effect=upload), patch.object(publisher, "verify") as readbacks:
            with self.assertRaisesRegex(RuntimeError, "upload failed"):
                publisher.publish([slow, bad], "bucket", "endpoint")
        self.assertTrue(slow_finished.is_set())
        readbacks.assert_not_called()

    def test_public_readback_rejects_other_bytes_of_the_same_size(self):
        item = pack(Path("en.tar.zst"), b"correct")

        def download(command, *, timeout):
            Path(command[command.index("-o") + 1]).write_bytes(b"changed")
            return subprocess.CompletedProcess(command, 0)

        with patch.object(publisher.subprocess, "run", side_effect=download):
            with self.assertRaisesRegex(ValueError, "has sha256"):
                publisher.verify(item)

    def test_public_readback_waits_out_a_cached_404(self):
        item = pack(Path("en.tar.zst"), b"correct")
        reads = []

        def download(command, *, timeout):
            reads.append(command)
            if len(reads) < 3:
                return subprocess.CompletedProcess(command, 56)
            Path(command[command.index("-o") + 1]).write_bytes(b"correct")
            return subprocess.CompletedProcess(command, 0)

        with patch.object(publisher.subprocess, "run", side_effect=download), \
                patch.object(publisher.time, "sleep") as pause, \
                patch.object(publisher, "READBACK_SECONDS", 300.0):
            publisher.verify(item)
        self.assertEqual(len(reads), 3)
        self.assertEqual(pause.call_count, 2)

    def test_slow_reads_spend_the_same_deadline_as_the_retry_pause(self):
        item = pack(Path("en.tar.zst"), b"correct")
        clock = [0.0]

        def download(command, **kwargs):
            clock[0] += 9.0
            return subprocess.CompletedProcess(command, 56)

        def pause(seconds):
            clock[0] += seconds

        with patch.object(publisher.subprocess, "run", side_effect=download) as run, \
                patch.object(publisher.time, "sleep", side_effect=pause), \
                patch.object(publisher.time, "monotonic", side_effect=lambda: clock[0]), \
                patch.object(publisher, "READBACK_SECONDS", 40.0):
            with self.assertRaisesRegex(RuntimeError, "readback failed"):
                publisher.verify(item)
        self.assertEqual([attempt.kwargs.get("timeout") for attempt in run.call_args_list], [40.0, 16.0])
        for attempt in run.call_args_list:
            self.assertNotIn("--retry", attempt.args[0])

    @unittest.skipUnless(shutil.which("curl"), "curl is required for the pack readback")
    def test_stalled_cdn_response_retries_within_the_same_deadline(self):
        payload = b"verified pack"
        attempts = []
        finish_stall = threading.Event()

        class ServerHandler(BaseHTTPRequestHandler):
            def do_GET(self):
                attempts.append(self.path)
                self.send_response(200)
                self.send_header("Content-Length", str(len(payload)))
                self.end_headers()
                if len(attempts) == 1:
                    finish_stall.wait(timeout=10)
                else:
                    self.wfile.write(payload)

            def log_message(self, format, *args):
                pass

        with ThreadingHTTPServer(("127.0.0.1", 0), ServerHandler) as server:
            worker = threading.Thread(target=server.serve_forever)
            worker.start()
            try:
                item = pack(Path("en.tar.zst"), payload)
                item = replace(item, url=f"http://127.0.0.1:{server.server_port}/pack")
                with patch.dict(publisher.os.environ, {"no_proxy": "127.0.0.1"}), \
                        patch.object(publisher, "READBACK_SECONDS", 5.0), \
                        patch.object(publisher, "READBACK_PAUSE_SECONDS", 0.0), \
                        patch.object(publisher, "READBACK_STALL_SECONDS", 1, create=True):
                    publisher.verify(item)
            finally:
                finish_stall.set()
                server.shutdown()
                worker.join(timeout=5)

        self.assertEqual(attempts, ["/pack", "/pack"])

    def test_public_readback_gives_up_after_its_window(self):
        item = pack(Path("en.tar.zst"), b"correct")
        clock = [0.0]

        def pause(seconds):
            clock[0] += seconds

        with patch.object(publisher.subprocess, "run",
                          side_effect=lambda command, *, timeout: subprocess.CompletedProcess(command, 56)) as run, \
                patch.object(publisher.time, "sleep", side_effect=pause), \
                patch.object(publisher.time, "monotonic", side_effect=lambda: clock[0]), \
                patch.object(publisher, "READBACK_SECONDS", 60.0):
            with self.assertRaisesRegex(RuntimeError, "readback failed .* within the 60 s budget"):
                publisher.verify(item)
        self.assertEqual(run.call_count, 4)  # reads at 0, 15, 30 and 45 s

    def test_a_timed_out_readback_fails_without_retrying(self):
        item = pack(Path("en.tar.zst"), b"correct")
        with patch.object(publisher.subprocess, "run",
                          side_effect=subprocess.TimeoutExpired("curl", 2)) as run:
            with self.assertRaisesRegex(RuntimeError, "exceeded the remaining readback time"):
                publisher.verify(item)
        run.assert_called_once()

    def test_parallel_readbacks_share_the_phase_deadline(self):
        items = [pack(Path("en.tar.zst"), b"one"), pack(Path("ja.tar.zst"), b"two")]
        with patch.object(publisher, "upload"), patch.object(publisher, "verify") as verify, \
                patch.object(publisher.time, "monotonic", return_value=20.0), \
                patch.object(publisher, "READBACK_SECONDS", 40.0):
            publisher.publish(items, "bucket", "https://r2.invalid")
        self.assertEqual({attempt.args[0] for attempt in verify.call_args_list}, set(items))
        self.assertEqual([attempt.kwargs["deadline"] for attempt in verify.call_args_list], [60.0, 60.0])

    def test_upload_uses_the_pinned_key_and_requires_write_once(self):
        with tempfile.TemporaryDirectory() as directory:
            asset = Path(directory) / "en.tar.zst"
            item = pack(asset, b"payload")
            asset.write_bytes(b"payload")
            with patch.object(publisher.subprocess, "run", return_value=subprocess.CompletedProcess([], 0)) as run:
                publisher.upload(item, "bucket", "endpoint")
                command = run.call_args.args[0]
                self.assertEqual(command[command.index("--key") + 1], item.object_key)
                self.assertIn("--write-once", command)
                asset.write_bytes(b"changed")
                with self.assertRaisesRegex(ValueError, "has sha256"):
                    publisher.upload(item, "bucket", "endpoint")
                run.assert_called_once()

    def test_publish_schedules_largest_packs_first_stably(self):
        small1 = pack(Path("a.tar.zst"), b"x")
        small2 = pack(Path("b.tar.zst"), b"y")
        big = pack(Path("tool.tar.zst"), b"0" * 4096)
        submitted = []

        def fake_complete(pool, work, items):
            submitted.append(list(items))

        with patch.object(publisher, "complete_phase", side_effect=fake_complete):
            publisher.publish([small1, small2, big], "bucket", "https://r2.invalid")
        self.assertEqual(submitted, [[big, small1, small2], [big, small1, small2]])

    def test_in_process_upload_reuses_keepalive_and_enforces_write_once(self):
        with tempfile.TemporaryDirectory() as directory:
            a1 = Path(directory) / "en.tar.zst"
            a1.write_bytes(b"payload-one")
            p1 = pack(a1, b"payload-one")
            a2 = Path(directory) / "fr.tar.zst"
            a2.write_bytes(b"payload-two")
            p2 = pack(a2, b"payload-two")

            store = {f"/bucket/{p2.object_key}": b"payload-two"}
            calls = []

            def fake_send(request, *, body, timeout, chunk_size=1 << 20):
                parsed = publisher.urllib.parse.urlsplit(request.full_url)
                method = request.get_method()
                calls.append((method, parsed.path, request.get_header("If-none-match")))
                if method == "HEAD":
                    return (200, "OK", b"") if parsed.path in store else (404, "Not Found", b"")
                if method == "GET":
                    return (200, "OK", store[parsed.path]) if parsed.path in store else (404, "Not Found", b"")
                if method == "PUT":
                    if request.get_header("If-none-match") == "*" and parsed.path in store:
                        return (412, "Precondition Failed", b"")
                    store[parsed.path] = body or b""
                    return (200, "OK", b"")
                raise AssertionError(method)

            env = {
                "AWS_ACCESS_KEY_ID": "test-key",
                "AWS_SECRET_ACCESS_KEY": "test-secret",
                "AWS_DEFAULT_REGION": "auto",
            }
            with patch.dict(publisher.os.environ, env),                     patch.object(publisher, "_send_keepalive_request", side_effect=fake_send):
                publisher._upload_in_process(p1, "bucket", "https://r2.example.com")
                publisher._upload_in_process(p2, "bucket", "https://r2.example.com")
                self.assertEqual(store[f"/bucket/{p1.object_key}"], b"payload-one")
                self.assertIn(("PUT", f"/bucket/{p1.object_key}", "*"), calls)
                self.assertNotIn(("PUT", f"/bucket/{p2.object_key}", "*"), calls)

                # Different bytes under same immutable key must fail without overwriting.
                store[f"/bucket/{p2.object_key}"] = b"corrupted!!"
                with self.assertRaisesRegex(RuntimeError, "immutable R2 object already exists"):
                    publisher._upload_in_process(p2, "bucket", "https://r2.example.com")


if __name__ == "__main__":
    unittest.main()


class LanguagePacksParallelSplitTest(unittest.TestCase):
    def test_parallel_and_serial_split_are_byte_identical(self) -> None:
        import os, sys
        langs = ["de", "es", "fr", "it", "ja", "ko", "ru", "tr"]
        script = Path(__file__).resolve().parents[1] / "scripts" / "cmux-next" / "language-packs.py"

        def make_app(root: Path) -> Path:
            app = root / "cmux NIGHTLY.app"
            (app / "Contents").mkdir(parents=True)
            import plistlib
            (app / "Contents" / "Info.plist").write_bytes(plistlib.dumps({"CFBundleLocalizations": ["en", *langs]}))
            bundle = app / "Contents" / "Resources" / "CmuxNext_Demo.bundle"
            (bundle / "Contents").mkdir(parents=True)
            (bundle / "Contents" / "Info.plist").write_text("<plist/>", encoding="utf-8")
            (bundle / "Contents" / "Resources" / "en.lproj").mkdir(parents=True)
            (bundle / "Contents" / "Resources" / "en.lproj" / "Localizable.strings").write_text(
                '"hello" = "hello";\n', encoding="utf-8"
            )
            chrom = app / "Contents" / "Resources" / "ChromiumLocales"
            for lang in langs:
                lproj = bundle / "Contents" / "Resources" / f"{lang}.lproj"
                lproj.mkdir(parents=True)
                (lproj / "Localizable.strings").write_text(
                    f'"hello" = "hello-{lang}";\n' * 300, encoding="utf-8"
                )
                cpak = chrom / f"{lang}.lproj"
                cpak.mkdir(parents=True)
                (cpak / "locale.pak").write_bytes((f"pak-{lang}-" * 500).encode("utf-8"))
            return app

        with tempfile.TemporaryDirectory() as tmp:
            t = Path(tmp)
            app1, out1 = make_app(t / "serial"), t / "serial-out"
            app2, out2 = make_app(t / "parallel"), t / "parallel-out"
            subprocess.run(
                [sys.executable, str(script), "split", str(app1), str(out1), "--base-url", "https://example.com/packs"],
                env=dict(os.environ, CMUX_LANGUAGE_PACKS_JOBS="1"),
                check=True,
                capture_output=True,
            )
            subprocess.run(
                [sys.executable, str(script), "split", str(app2), str(out2), "--base-url", "https://example.com/packs"],
                env=dict(os.environ, CMUX_LANGUAGE_PACKS_JOBS="4"),
                check=True,
                capture_output=True,
            )
            self.assertEqual(
                (out1 / "language-packs.json").read_text(encoding="utf-8"),
                (out2 / "language-packs.json").read_text(encoding="utf-8"),
            )
            for lang in langs:
                self.assertEqual(
                    (out1 / f"{lang}.tar.zst").read_bytes(),
                    (out2 / f"{lang}.tar.zst").read_bytes(),
                )
