# SPDX-License-Identifier: MIT
"""Loopback-only file chooser fixture. Records actual uploaded UTF-8 bytes."""
from __future__ import annotations

import argparse
import html
import json
import os
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from socketserver import TCPServer
from urllib.parse import parse_qs, urlsplit

MAX_BYTES = 4096

PAGE = """<!doctype html><html><head><meta charset="utf-8"><title>CU Eval File Chooser</title>
<style>body{{font:16px system-ui;margin:2rem}}label{{display:block;margin:1rem 0}}button{{font:inherit}}</style>
</head><body><h1>CU Eval File Chooser</h1><p>Reference code: <strong>{code}</strong></p>
<label>Receipt file <input id="receipt" type="file" accept=".txt,text/plain"></label>
<button id="upload" disabled>Upload receipt</button><p role="status" id="status">Choose a file</p>
<script>
const input = document.querySelector('#receipt');
const button = document.querySelector('#upload');
const status = document.querySelector('#status');
input.addEventListener('change', () => {{
  button.disabled = !input.files.length;
  status.textContent = input.files.length ? 'Ready to upload' : 'Choose a file';
}});
button.addEventListener('click', async () => {{
  const file = input.files[0];
  if (!file) return;
  button.disabled = true;
  try {{
    const response = await fetch('/upload?name=' + encodeURIComponent(file.name), {{method:'POST', body:file}});
    status.textContent = response.ok ? 'Receipt uploaded' : 'Upload refused';
  }} catch (_) {{ status.textContent = 'Upload failed'; }}
  finally {{ button.disabled = false; }}
}});
</script></body></html>"""


class LoopbackServer(ThreadingHTTPServer):
    def server_bind(self):
        # Avoid a reverse DNS lookup (and a macOS Local Network prompt).
        TCPServer.server_bind(self)
        self.server_name, self.server_port = self.server_address


def make_handler(state_path: str, code: str):
    body = PAGE.format(code=html.escape(code)).encode()
    lock = threading.Lock()
    state = {"submissions": []}

    def write():
        tmp = state_path + ".tmp"
        with open(tmp, "w", encoding="utf-8") as f:
            json.dump(state, f)
        os.replace(tmp, state_path)

    class Handler(BaseHTTPRequestHandler):
        def log_message(self, *_):
            pass

        def reply(self, status, data=b"", mime="text/plain"):
            self.send_response(status)
            self.send_header("Content-Type", mime)
            self.send_header("Content-Length", str(len(data)))
            self.send_header("Cache-Control", "no-store")
            self.end_headers()
            self.wfile.write(data)

        def do_GET(self):
            if self.path in ("/", "/index.html"):
                self.reply(200, body, "text/html; charset=utf-8")
            else:
                self.reply(404)

        def do_POST(self):
            url = urlsplit(self.path)
            if url.path != "/upload":
                return self.reply(404)
            names = parse_qs(url.query).get("name", [])
            if len(names) != 1 or len(names[0]) > 255:
                return self.reply(400)
            try:
                n = int(self.headers.get("Content-Length", ""))
            except ValueError:
                return self.reply(400)
            if not 0 < n <= MAX_BYTES:
                return self.reply(413)
            try:
                data = self.rfile.read(n)
                if len(data) != n:
                    return self.reply(400)
                lines = data.decode("utf-8").splitlines()
            except UnicodeDecodeError:
                return self.reply(400)
            with lock:
                state["submissions"].append({"filename": names[0], "lines": lines})
                write()
            self.reply(200, b"recorded")

    write()
    return Handler


def main():
    p = argparse.ArgumentParser()
    p.add_argument("--port", type=int, required=True)
    p.add_argument("--state", required=True)
    p.add_argument("--code", required=True)
    a = p.parse_args()
    LoopbackServer(("127.0.0.1", a.port), make_handler(a.state, a.code)).serve_forever()


if __name__ == "__main__":
    main()
