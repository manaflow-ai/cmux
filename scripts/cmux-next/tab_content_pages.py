#!/usr/bin/env python3
"""The local pages of the tab-content check, and the marks each page sends back.

One HTTP server on 127.0.0.1 serves a fixed set of pages; no page of a run needs the internet. Every page carries the
same small script, so the same marks come from Google Chrome, from a cmux Chromium tab and from a cmux WebKit tab, on
one clock (the wall clock: `performance.timeOrigin + performance.now()`), and the server keeps them by the load's token:

  request    the server received the page's GET (its own clock): the navigation reached the network
  fcp        the page's first contentful paint (`first-contentful-paint`; `first-paint` too where the engine has it)
  load       the load event ended
  content    what the page calls its content is there: the last image decoded, the scripted rows built and laid out
  shown      the page became visible and two animation frames ran (a tab that was in the background, shown again)
  input      a key the page's text field received (a check that the page takes input)

The pages are shaped after the two sites of Aziz's recording of 2026-12-06 23:37:
  light      a few KB of text
  heavy_js   a GitHub pull request's shape: a large script that builds a long conversation and blocks the main thread
             in chunks while it does
  large_dom  20,000 rows of static HTML
  media      fotmob's shape: a grey skeleton at once, then a JSON fetch, then 24 images and a carousel that keeps
             changing the picture
  video      a canvas animated at the display's rate and an audio-less MediaRecorder video of it, playing in a loop

`Pages` is used by tab_content.py; nothing here knows which browser asked.
"""

from __future__ import annotations

import json, struct, threading, time, urllib.parse, zlib
import http.server as _hs; _hs.HTTPServer.server_bind = lambda s: (_hs.socketserver.TCPServer.server_bind(s), setattr(s, "server_name", str(s.server_address[0])), setattr(s, "server_port", s.server_address[1])) and None  # no reverse DNS on bind, a macOS Local Network ask: tests/test_python_http_server_no_lookup.py

KINDS = ("light", "heavy_js", "large_dom", "media", "video")
MARKS = ("request", "fp", "fcp", "load", "content", "shown", "input")

# The script every page carries. `T` is the load's token. A mark is sent once per document, except `shown` and `input`.
COMMON_JS = r"""
(() => {
  const T = new URLSearchParams(location.search).get('n') || 'none';
  const wall = () => performance.timeOrigin + performance.now();
  const sent = {};
  const send = (name, at, again) => {
    if (sent[name] && !again) return;
    sent[name] = true;
    const body = JSON.stringify({n: T, mark: name, at: at === undefined ? wall() : at, hidden: document.hidden,
                                 origin: performance.timeOrigin});
    if (!(navigator.sendBeacon && navigator.sendBeacon('/mark', body))) {
      fetch('/mark', {method: 'POST', body, keepalive: true}).catch(() => {});
    }
  };
  window.benchMark = send;
  try {
    new PerformanceObserver((list) => {
      for (const e of list.getEntries()) {
        if (e.name === 'first-contentful-paint') send('fcp', performance.timeOrigin + e.startTime);
        if (e.name === 'first-paint') send('fp', performance.timeOrigin + e.startTime);
      }
    }).observe({type: 'paint', buffered: true});
  } catch (e) {}
  addEventListener('load', () => setTimeout(() => {
    const nav = performance.getEntriesByType('navigation')[0];
    send('load', nav && nav.loadEventEnd ? performance.timeOrigin + nav.loadEventEnd : wall());
  }, 0));
  const shown = () => { if (!document.hidden) requestAnimationFrame(() => requestAnimationFrame(() => send('shown', wall(), true))); };
  document.addEventListener('visibilitychange', shown);
  addEventListener('pageshow', (e) => { if (e.persisted) shown(); });
  addEventListener('DOMContentLoaded', () => {
    const field = document.getElementById('bench-input');
    if (field) field.addEventListener('input', () => send('input', wall(), true));
  });
  // The content mark waits for a frame after the page says its content is in the document.
  window.benchContent = () => requestAnimationFrame(() => requestAnimationFrame(() => send('content')));
})();
"""

HEAD = ("<!doctype html><html><head><meta charset=utf-8><title>bench {kind}</title><style>"
        "body{{font:14px -apple-system,sans-serif;margin:16px;background:#0d1117;color:#e6edf3}}"
        ".row{{padding:6px 0;border-bottom:1px solid #30363d}}.sk{{background:#2a2a2a;border-radius:6px;margin:8px 0}}"
        "img{{display:block;margin:6px 0;border-radius:6px}}</style><script>" + COMMON_JS.replace("{", "{{").replace("}", "}}")
        + "</script></head><body><input id=bench-input placeholder='type here'>")


def light(_token: str) -> str:
    rows = "".join(f"<p class=row>row {i}</p>" for i in range(40))
    return HEAD.format(kind="light") + f"<h1>light</h1>{rows}<script>benchContent()</script></body></html>"


def large_dom(_token: str) -> str:
    rows = "".join(f"<div class=row><b>row {i}</b> <span>a line of text for row {i}</span> <a href='#r{i}'>link</a></div>"
                   for i in range(20_000))
    return HEAD.format(kind="large_dom") + f"<h1>large DOM</h1>{rows}<script>benchContent()</script></body></html>"


def heavy_js(token: str) -> str:
    # The document is small and paints a header at once; the script (about 1.5 MB) arrives after it.
    return (HEAD.format(kind="heavy_js") + "<h1>heavy JS</h1><div id=app><div class=sk style='height:120px'></div></div>"
            f"<script src='/heavy.js?n={token}' defer></script></body></html>")


def heavy_script() -> str:
    """About 1.5 MB of script: a parse cost, then 3,000 comment blocks built in chunks that each hold the main thread."""
    padding = "\n".join(f"function pad{i}(a,b){{return (a*{i}+b)%{i + 7};}}" for i in range(30_000))
    return padding + r"""
(() => {
  const app = document.getElementById('app');
  const total = 3000; let made = 0;
  const spin = (ms) => { const end = performance.now() + ms; let x = 0; while (performance.now() < end) x += Math.sqrt(x + 1); return x; };
  const chunk = () => {
    const frag = document.createDocumentFragment();
    for (let i = 0; i < 250 && made < total; i++, made++) {
      const d = document.createElement('div'); d.className = 'row';
      d.innerHTML = '<b>comment ' + made + '</b><p>' + 'review text '.repeat(12) + '</p><code>' + 'diff line '.repeat(6) + '</code>';
      frag.appendChild(d);
    }
    if (made <= 250) app.textContent = '';
    app.appendChild(frag);
    spin(12);  // hydration work per chunk
    if (made < total) setTimeout(chunk, 0); else { void app.offsetHeight; benchContent(); }
  };
  chunk();
})();
"""


def media(token: str) -> str:
    skeleton = "".join(f"<div class=sk style='height:{h}px'></div>" for h in (28, 18, 220, 14, 14, 14, 180))
    return (HEAD.format(kind="media") + f"<h1>media</h1><div id=app>{skeleton}</div><script>"
            "fetch('/media.json?n=" + token + "').then(r => r.json()).then(async (list) => {"
            "const app = document.getElementById('app'); const imgs = list.map((src) => { const i = new Image(); i.width = 640; i.height = 360; i.src = src; return i; });"
            "await Promise.all(imgs.map((i) => i.decode().catch(() => {})));"
            "app.textContent = ''; imgs.forEach((i) => app.appendChild(i));"
            "let at = 0; setInterval(() => { imgs[0].src = list[++at % list.length]; }, 1500);"
            "benchContent(); });</script></body></html>")


def video(_token: str) -> str:
    return (HEAD.format(kind="video") + "<h1>video</h1><canvas id=c width=640 height=360></canvas><video id=v width=640 height=360 muted loop playsinline></video><script>"
            "const c = document.getElementById('c'), g = c.getContext('2d'); let f = 0;"
            "const draw = () => { f++; g.fillStyle = 'hsl(' + (f % 360) + ',60%,40%)'; g.fillRect(0, 0, 640, 360);"
            "g.fillStyle = '#fff'; g.fillRect((f * 4) % 640, 160, 40, 40); requestAnimationFrame(draw); }; draw();"
            "const v = document.getElementById('v'); let done = false; const ok = () => { if (!done) { done = true; benchContent(); } };"
            "try { const rec = new MediaRecorder(c.captureStream(30)); const parts = [];"
            "rec.ondataavailable = (e) => parts.push(e.data);"
            "rec.onstop = () => { v.src = URL.createObjectURL(new Blob(parts, {type: rec.mimeType})); v.onplaying = ok; v.play().catch(ok); };"
            "rec.start(); setTimeout(() => rec.stop(), 400); setTimeout(ok, 3000); } catch (e) { ok(); }"
            "</script></body></html>")


BUILDERS = {"light": light, "heavy_js": heavy_js, "large_dom": large_dom, "media": media, "video": video}


def png(width: int, height: int, seed: int) -> bytes:
    """A width x height RGB PNG whose pixels do not compress to nothing (a decode has real work), from `seed` (pure)."""
    rows = bytearray()
    state = (seed * 2654435761 + 1) & 0xFFFFFFFF
    for y in range(height):
        rows.append(0)
        for x in range(width):
            state = (state * 1664525 + 1013904223) & 0xFFFFFFFF
            noise = (state >> 24) & 0x1F
            rows += bytes((((x * 255) // width + noise) & 0xFF, ((y * 255) // height + noise) & 0xFF, ((seed * 37) + noise) & 0xFF))

    def chunk(kind: bytes, data: bytes) -> bytes:
        return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data) & 0xFFFFFFFF)

    return (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0))
            + chunk(b"IDAT", zlib.compress(bytes(rows), 1)) + chunk(b"IEND", b""))


class Marks:
    """The marks of every load, by token: {token: [(mark, wall seconds, hidden)]} in arrival order. Thread-safe."""

    def __init__(self):
        self.lock = threading.Condition()
        self.by_token: dict = {}

    def add(self, token: str, mark: str, at: float, hidden=None):
        with self.lock:
            self.by_token.setdefault(token, []).append((mark, at, hidden))
            self.lock.notify_all()

    def first(self, token: str, mark: str, after: float = 0.0):
        """The wall time of the first `mark` of `token` at or after `after`, or None."""
        with self.lock:
            return next((at for name, at, _ in self.by_token.get(token, ()) if name == mark and at >= after), None)

    def wait(self, token: str, mark: str, after: float = 0.0, timeout: float = 20.0):
        """`first`, waiting up to `timeout` seconds for it."""
        deadline = time.monotonic() + timeout
        with self.lock:
            while True:
                found = next((at for name, at, _ in self.by_token.get(token, ()) if name == mark and at >= after), None)
                left = deadline - time.monotonic()
                if found is not None or left <= 0:
                    return found
                self.lock.wait(left)

    def since(self, token: str, after: float) -> dict:
        """{mark: milliseconds after `after`} of the first of each mark of `token` at or after `after` (pure read)."""
        out: dict = {}
        with self.lock:
            for name, at, _ in self.by_token.get(token, ()):
                if at >= after and name not in out:
                    out[name] = round((at - after) * 1000, 1)
        return out


class Pages:
    """The server. `url(kind, token)` is one load's address; `marks` holds what each load sent back."""

    def __init__(self, images: int = 24):
        import http.server

        marks = self.marks = Marks()
        script = heavy_script().encode()
        pictures = [png(640, 360, seed) for seed in range(images)]

        class Handler(http.server.BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def reply(self, body: bytes, kind: str = "text/html; charset=utf-8", cache: bool = False):
                self.send_response(200)
                self.send_header("Content-Type", kind)
                self.send_header("Content-Length", str(len(body)))
                self.send_header("Cache-Control", "max-age=3600" if cache else "no-store")
                self.end_headers()
                self.wfile.write(body)

            def do_GET(self):  # noqa: N802
                parsed = urllib.parse.urlparse(self.path)
                token = (urllib.parse.parse_qs(parsed.query).get("n") or ["none"])[0]
                parts = parsed.path.strip("/").split("/")
                if parts[0] == "page" and len(parts) == 2 and parts[1] in BUILDERS:
                    marks.add(token, "request", time.time())
                    self.reply(BUILDERS[parts[1]](token).encode())
                elif parsed.path == "/heavy.js":
                    self.reply(script, "application/javascript")
                elif parsed.path == "/media.json":
                    self.reply(json.dumps([f"/img/{i}.png?n={token}" for i in range(len(pictures))]).encode(), "application/json")
                elif parts[0] == "img" and len(parts) == 2 and parts[1].split(".")[0].isdigit():
                    self.reply(pictures[int(parts[1].split(".")[0]) % len(pictures)], "image/png")
                else:
                    self.send_response(404)
                    self.send_header("Content-Length", "0")
                    self.end_headers()

            def do_POST(self):  # noqa: N802
                length = int(self.headers.get("Content-Length") or 0)
                try:
                    sent = json.loads(self.rfile.read(length) or b"{}")
                    if sent.get("mark") in MARKS:
                        marks.add(str(sent.get("n")), str(sent["mark"]), float(sent["at"]) / 1000.0, sent.get("hidden"))
                except (ValueError, KeyError, TypeError):
                    pass
                self.send_response(204)
                self.send_header("Content-Length", "0")
                self.end_headers()

            def log_message(self, *_):
                pass

        self.server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.server.daemon_threads = True
        self.server.handle_error = lambda *_: None  # a browser that drops a connection mid-reply is not this server's news
        self.port = self.server.server_address[1]
        threading.Thread(target=self.server.serve_forever, daemon=True).start()

    def url(self, kind: str, token: str) -> str:
        return f"http://127.0.0.1:{self.port}/page/{kind}?n={token}"

    def close(self):
        self.server.shutdown()
        self.server.server_close()
