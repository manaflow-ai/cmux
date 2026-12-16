# SPDX-License-Identifier: MIT
"""A multi-page web fixture served from a task pack's site folder, for browser chores that cross several pages
(an app's settings console: create, choose scopes, install, copy a token, paste it elsewhere).

  python3 web_site.py --root PACK/sites/NAME --port 8765 --state /tmp/site.json [--vars '{"bot_token": "..."}']

Every .html under --root is served at its relative path (`/` is index.html), with {name} replaced by --vars
(HTML-escaped) and the post() helper put before </head>. A page records what the person or agent did with
post({key: value}); each patch is merged into --state (JSON, atomically) as web_app.py does, latest post per key
(its _seq is the page's clock, so a later page's post wins over an earlier page's).
`state.visited` lists the pages loaded, in order. Nothing outside --root is served, and only .html, .css and .svg.

The pages are a pack's own markup (no vendor assets): packs live outside this repo (CUEVAL_TASK_DIRS, tasks.py).
"""

from __future__ import annotations

import argparse
import html
import json
import os
import re
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import http.server as _hs; _hs.HTTPServer.server_bind = lambda s: (_hs.socketserver.TCPServer.server_bind(s), setattr(s, "server_name", str(s.server_address[0])), setattr(s, "server_port", s.server_address[1])) and None  # no reverse DNS on bind, a macOS Local Network ask: tests/test_python_http_server_no_lookup.py

POST = """<script>
var _n=0;
function post(patch){_n+=1;patch._seq=Date.now()*1000+_n%1000;return fetch('/state',{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify(patch)});}
post({visit:location.pathname});
</script>"""
TYPES = {".html": "text/html; charset=utf-8", ".css": "text/css; charset=utf-8", ".svg": "image/svg+xml"}
VAR = re.compile(r"\{(\w+)\}")


def resolve(root: str, path: str) -> str | None:
    """The file under ROOT a request path names, or None (outside ROOT, a type not served, missing)."""
    rel = path.split("?", 1)[0].split("#", 1)[0].lstrip("/") or "index.html"
    full = os.path.realpath(os.path.join(root, rel))
    base = os.path.realpath(root)
    if not full.startswith(base + os.sep) or os.path.splitext(full)[1] not in TYPES or not os.path.isfile(full):
        return None
    return full


def render(text: str, values: dict[str, str]) -> str:
    out = VAR.sub(lambda m: html.escape(values[m.group(1)]) if m.group(1) in values else m.group(0), text)
    return out.replace("</head>", POST + "</head>", 1) if "</head>" in out else POST + out


def make_handler(root: str, state_path: str, values: dict[str, str]):
    state: dict = {"visited": []}
    seqs: dict[str, int] = {}
    lock = threading.Lock()

    def write():
        tmp = state_path + ".tmp"
        with open(tmp, "w") as f:
            json.dump(state, f, indent=1, sort_keys=True)
        os.replace(tmp, state_path)

    class H(BaseHTTPRequestHandler):
        def log_message(self, *_):
            pass

        def do_GET(self):
            full = resolve(root, self.path)
            if full is None:
                data, code, ctype = b"not found", 404, "text/plain"
            else:
                with open(full, encoding="utf-8") as f:
                    text = f.read()
                ext = os.path.splitext(full)[1]
                data = (render(text, values) if ext == ".html" else text).encode()
                code, ctype = 200, TYPES[ext]
            self.send_response(code)
            self.send_header("Content-Type", ctype)
            self.send_header("Content-Length", str(len(data)))
            self.send_header("Cache-Control", "no-store")
            self.end_headers()
            self.wfile.write(data)

        def do_POST(self):
            n = int(self.headers.get("Content-Length") or 0)
            try:
                patch = json.loads(self.rfile.read(n) or b"{}")
            except ValueError:
                patch = {}
            with lock:  # posts can arrive out of order: a key keeps the value of its latest post
                if isinstance(patch, dict):
                    seq = patch.pop("_seq", 0)
                    visit = patch.pop("visit", None)
                    if isinstance(visit, str):
                        state["visited"].append(visit)
                    for k, v in patch.items():
                        if seq >= seqs.get(k, -1):
                            state[k] = v
                            seqs[k] = seq
                write()
            self.send_response(204)
            self.end_headers()

    return H  # the state file appears with the first page's visit post: the ready signal, as in web_app.py


def main():
    p = argparse.ArgumentParser()
    p.add_argument("--root", required=True)
    p.add_argument("--port", type=int, required=True)
    p.add_argument("--state", required=True)
    p.add_argument("--vars", default="{}")
    a = p.parse_args()
    values = {str(k): str(v) for k, v in json.loads(a.vars).items()}
    ThreadingHTTPServer(("127.0.0.1", a.port), make_handler(a.root, a.state, values)).serve_forever()


if __name__ == "__main__":
    main()
