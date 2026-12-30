#!/usr/bin/env python3
"""scripts/cmux-next/tui_published_size.py, and its step in the build workflow."""
import json
import os
import struct
import subprocess
import sys
import tempfile
import threading
import unittest
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/cmux-next/tui_published_size.py"
KEY = "ab" * 20


def mach_o(code: int, symbols: int) -> bytes:
    """A 64-bit Mach-O of CODE loaded bytes and SYMBOLS bytes of __LINKEDIT."""
    parts = b"".join(struct.pack("<II16s4Q4I", 0x19, 72, name, 0, 0, 0, size, 0, 0, 0, 0)
                     for name, size in ((b"__PAGEZERO", 0), (b"__TEXT", code), (b"__LINKEDIT", symbols)))
    return struct.pack("<8I", 0xFEEDFACF, 0, 0, 2, 3, len(parts), 0, 0) + parts + b"x" * (code + symbols)


class PublishedSize(unittest.TestCase):
    def run_check(self, size: int | bytes, published: int | bytes | None, target: str = "t", **env: str) -> subprocess.CompletedProcess:
        built, there = (b"x" * v if isinstance(v, int) else v for v in (size, published))

        class Files(BaseHTTPRequestHandler):
            def do_GET(self):
                part = there is not None and self.path == f"/tree/{KEY}/cmux-tui-{target}"
                body = there[:int(self.headers["Range"].split("-")[1]) + 1] if part else json.dumps({"key": KEY}).encode()
                self.send_response(206 if part else 200 if self.path == "/channels/feat-cmux-next.json" else 404)
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

            def do_HEAD(self):
                known = there is not None and self.path == f"/tree/{KEY}/cmux-tui-{target}"
                self.send_response(200 if known else 404)
                self.send_header("Content-Length", str(len(there) if known else 0))
                self.end_headers()

            def log_message(self, *_):
                pass

        server = ThreadingHTTPServer(("127.0.0.1", 0), Files)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        self.addCleanup(server.server_close)
        self.addCleanup(server.shutdown)
        with tempfile.TemporaryDirectory() as d:
            binary = Path(d) / "cmux-tui"
            binary.write_bytes(built)
            base = {k: v for k, v in os.environ.items() if k != "CMUX_TUI_SIZE_GROWTH_PCT" and "proxy" not in k.lower()}
            return subprocess.run([sys.executable, os.fspath(SCRIPT), target, os.fspath(binary)], capture_output=True, text=True,
                                  env={**base, "CMUX_TUI_FILES_BASE": f"http://127.0.0.1:{server.server_port}", **env})

    def test_growth_over_five_percent_fails_and_smaller_passes(self):
        for size, code in ((900, 0), (1000, 0), (1050, 0), (1051, 1), (1089, 1)):
            with self.subTest(size):
                r = self.run_check(size, 1000)
                self.assertEqual(r.returncode, code, r.stdout + r.stderr)
                self.assertEqual("::error" in r.stdout, bool(code))

    def test_a_mac_binary_is_measured_by_what_it_loads(self):
        mac, published = "aarch64-apple-darwin", mach_o(100_000, 50_000)
        # Apple's linker, 2026-12-25: the same code with 79 MB more debug entries.
        r = self.run_check(mach_o(100_100, 90_000), published, mac)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertIn("::warning title=cmux-tui file grew, not its code", r.stdout)
        # Grown code fails, also when fewer symbols hide it in the size of the file.
        for symbols in (50_000, 10_000):
            with self.subTest(symbols):
                r = self.run_check(mach_o(109_000, symbols), published, mac)
                self.assertEqual(r.returncode, 1, r.stdout + r.stderr)
                self.assertIn("+9.00 %", r.stdout)

    def test_wanted_growth_passes_and_the_limit_never_goes_down(self):
        self.assertEqual(self.run_check(1089, 1000, CMUX_TUI_SIZE_GROWTH_PCT="10").returncode, 0)
        self.assertEqual(self.run_check(1040, 1000, CMUX_TUI_SIZE_GROWTH_PCT="1").returncode, 0)
        self.assertEqual(self.run_check(1089, 1000, CMUX_TUI_SIZE_GROWTH_PCT="lots").returncode, 1)

    def test_no_published_size_warns_and_passes(self):
        r = self.run_check(1000, None)
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn("::warning", r.stdout)

    def test_the_build_runs_it_on_every_shipped_unix_binary(self):
        text = (ROOT / ".github/workflows/cmux-tui-build-package.yml").read_text()
        step = text.split("      - name: Compare cmux-tui's size with the last published one\n")[1].split("\n      - name:")[0]
        self.assertIn('scripts/cmux-next/tui_published_size.py "${{ matrix.target }}" "dist/cmux-tui-${{ matrix.target }}"', step)
        self.assertIn("inputs.lto == 'fat'", step)


if __name__ == "__main__":
    unittest.main()
