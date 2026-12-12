#!/usr/bin/env python3
"""Live performance dashboard for the cmux-next iPhone app: the Mac-side collector and its web page.

The app's DEBUG sampler (CmuxMobileShell/PerfDashboardSampler.swift, switch `perf.dashboard`) posts one
small JSON batch a second; this keeps the last two hours in memory, appends every sample to a JSONL file
under ~/.cmux/perf-dashboard/, and serves one self-contained page that charts them. Python 3 standard
library only (3.9 or later), no network access of its own.

    perf-dashboard.py [--port 17350] [--bind 0.0.0.0] [--dir ~/.cmux/perf-dashboard]

    GET  /                  the dashboard
    GET  /phone             a page to open on the iPhone: links that set the app's switches to this Mac
    POST /ingest            {"v":1,"device":{...},"samples":[...]} from the app
                            (a sample's "ledger", "holds", "causes", "roots", "stalls" and "screen" are
                            kept in the JSONL file; the page charts the rest)
    GET  /samples?since=N   samples with seq > N, as JSON (the page polls it once a second)
    GET  /export.json       the session in memory
    GET  /export.csv        the same, one row per sample
    POST /clear             forget the samples in memory (the JSONL file stays)
    GET  /bench/scenarios   `~/.cmux/chat-bench/chat-bench list --json`, or {"installed": false}
    POST /bench/run         {"scenario": NAME} runs `chat-bench run NAME --replace` in the background
    POST /bench             the same as /bench/run
    POST /bench/stop        runs `chat-bench stop`: ends the scenario's chats and closes its workspaces
    GET  /bench/status      the last run: scenario, running, exit code, the end of its output
    GET  /health            {"ok": true, ...}

Samples carry numbers, metric names and event markers only. /bench/run and /clear answer loopback and
tailnet (100.64.0.0/10) callers only.
"""
import argparse
import collections
import csv
import io
import ipaddress
import json
import os
import re
import socket
import subprocess
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlparse
import http.server as _hs; _hs.HTTPServer.server_bind = lambda s: (_hs.socketserver.TCPServer.server_bind(s), setattr(s, "server_name", str(s.server_address[0])), setattr(s, "server_port", s.server_address[1])) and None  # no reverse DNS on bind, a macOS Local Network ask: tests/test_python_http_server_no_lookup.py

KEEP = 7200  # samples in memory: two hours at one a second
SEEN = 2 * KEEP  # seconds remembered so that one sent twice is kept once
MAX_BODY = 2 * 1024 * 1024
NAME = re.compile(r"^[A-Za-z0-9._:/ -]{1,64}$")
SCENARIO = re.compile(r"^[A-Za-z0-9._-]{1,64}$")
HOST = re.compile(r"^[A-Za-z0-9._-]{1,64}$")
BENCH_TOOL = os.path.expanduser("~/.cmux/chat-bench/chat-bench")
TAILNET = ipaddress.ip_network("100.64.0.0/10")

GROUPS = {
    "mem": ("footprintMB", "residentMB", "availableMB", "warnings"),
    "cpu": ("process", "main", "threads"),
    "frames": ("fps", "targetFps", "dropped", "hitchMsPerS", "longestMs", "stall50", "stall250"),
}
SCALARS = ("t", "dt", "thermal", "battery")
FLAGS = ("active", "lowPower", "charging")
# What the main thread did between frames and each time it was held (PerfFrameLedger, PerfStallSampler).
# These are kept as the app sent them, within the bounds below. The page does not chart them: they
# are read from the JSONL files.
NUMBER_GROUPS = ("ledger", "holds")
SCREEN = re.compile(r"^[a-z]{1,16}$")
CAUSE, STACK = 160, 2400


def number(value):
    if isinstance(value, bool) or not isinstance(value, (int, float)):
        return None
    if value != value or value in (float("inf"), float("-inf")):
        return None
    return value


def clean_parts(raw, limit, with_stack=False, with_count=False):
    """A hold's causes: [{"c": a function's name, "ms": its share}], each with its stack or count when asked."""
    kept = []
    for part in raw[:limit] if isinstance(raw, list) else []:
        if not isinstance(part, dict) or not isinstance(part.get("c"), str) or number(part.get("ms")) is None:
            continue
        item = {"c": part["c"][:CAUSE], "ms": part["ms"]}
        if with_stack and isinstance(part.get("stack"), str):
            item["stack"] = part["stack"][:STACK]
        if with_count and number(part.get("n")) is not None:
            item["n"] = part["n"]
        if with_count and number(part.get("cpu")) is not None:
            item["cpu"] = part["cpu"]
        kept.append(item)
    return kept


def clean_stalls(raw):
    """The second's longest holds of the main thread, each with what it was running."""
    kept = []
    for stall in raw[:8] if isinstance(raw, list) else []:
        if not isinstance(stall, dict) or number(stall.get("ms")) is None:
            continue
        item = {key: stall[key] for key in ("t", "ms", "cpuMs", "stacks", "gapMs") if number(stall.get(key)) is not None}
        if isinstance(stall.get("tracking"), bool):
            item["tracking"] = stall["tracking"]
        if isinstance(stall.get("screen"), str) and SCREEN.match(stall["screen"]):
            item["screen"] = stall["screen"]
        item["parts"] = clean_parts(stall.get("parts"), 4, with_stack=True)
        item["roots"] = clean_parts(stall.get("roots"), 4)
        kept.append(item)
    return kept


def clean_sample(raw):
    """Keeps numbers, known keys, metric names and event markers; drops everything else."""
    if not isinstance(raw, dict) or number(raw.get("t")) is None:
        return None
    out = {}
    for key in SCALARS:
        value = number(raw.get(key))
        if value is not None:
            out[key] = value
    for key in FLAGS:
        if isinstance(raw.get(key), bool):
            out[key] = raw[key]
    for group, keys in GROUPS.items():
        source = raw.get(group) if isinstance(raw.get(group), dict) else {}
        out[group] = {k: number(source.get(k)) or 0 for k in keys}
    for group in ("gauges", "counts") + NUMBER_GROUPS:
        source = raw.get(group)
        if isinstance(source, dict):
            named = {}
            for name, value in list(source.items())[:128]:
                if isinstance(name, str) and NAME.match(name) and number(value) is not None:
                    named[name] = value
            if named:
                out[group] = named
    if isinstance(raw.get("screen"), str) and SCREEN.match(raw["screen"]):
        out["screen"] = raw["screen"]
    for key, parts in (("causes", clean_parts(raw.get("causes"), 12, with_count=True)), ("roots", clean_parts(raw.get("roots"), 6)),
                       ("stalls", clean_stalls(raw.get("stalls")))):
        if parts:
            out[key] = parts
    events = raw.get("events")
    if isinstance(events, list):
        kept = []
        for event in events[:64]:
            if not isinstance(event, dict):
                continue
            name, detail = event.get("name"), event.get("detail", "")
            if isinstance(name, str) and NAME.match(name):
                kept.append({
                    "t": number(event.get("t")) or out["t"],
                    "name": name,
                    "detail": detail[:200] if isinstance(detail, str) else "",
                })
        if kept:
            out["events"] = kept
    return out


def clean_device(raw):
    if not isinstance(raw, dict):
        return {}
    return {k: v[:80] for k, v in raw.items() if isinstance(k, str) and isinstance(v, str) and len(k) <= 24}


class Store:
    def __init__(self, directory):
        self.directory = directory
        self.lock = threading.Lock()
        self.samples = collections.deque(maxlen=KEEP)
        self.seq = 0
        self.epoch = int(time.time())
        self.device = {}
        self.last_rt = 0.0
        self.total = 0
        # The seconds already kept, newest last: a post the app gave up on (3 s) may still have arrived, and
        # its next try sends the same seconds again (2026-12-11: one in five rows of a run through a forwarded
        # port was a second kept before; four phone seconds were kept five times each).
        self.seen = collections.OrderedDict()
        os.makedirs(directory, exist_ok=True)
        self._reload()

    def _path(self, when=None):
        return os.path.join(self.directory, time.strftime("samples-%Y%m%d.jsonl", time.localtime(when)))

    def _first(self, device, sample):
        """Whether this second of this session is new here (call with the lock held)."""
        key = ((device or {}).get("session"), sample.get("t"))
        if key in self.seen:
            return False
        self.seen[key] = True
        if len(self.seen) > SEEN:
            self.seen.popitem(last=False)
        return True

    def _reload(self):
        """A restart keeps the last two hours: read them back from today's file."""
        path = self._path()
        if not os.path.exists(path):
            return
        horizon = time.time() - KEEP
        try:
            with open(path, "rb") as handle:
                handle.seek(max(0, os.path.getsize(path) - 8 * 1024 * 1024))
                for line in handle.read().decode("utf-8", "replace").splitlines()[1:]:
                    try:
                        row = json.loads(line)
                    except ValueError:
                        continue
                    sample = clean_sample(row.get("sample")) if isinstance(row, dict) else None
                    if sample is None or number(row.get("rt")) is None or row["rt"] < horizon:
                        continue
                    if not self._first(clean_device(row.get("device")), sample):
                        continue
                    self.seq += 1
                    sample["seq"], sample["rt"] = self.seq, row["rt"]
                    self.samples.append(sample)
                    self.device = clean_device(row.get("device")) or self.device
                    self.last_rt = row["rt"]
        except OSError:
            pass

    def ingest(self, body):
        device = clean_device(body.get("device"))
        raw = body.get("samples")
        if not isinstance(raw, list):
            return 0
        now = time.time()
        lines = []
        with self.lock:
            for item in raw[:600]:
                sample = clean_sample(item)
                if sample is None or not self._first(device, sample):
                    continue
                lines.append(json.dumps({"rt": round(now, 3), "device": device, "sample": sample}, separators=(",", ":")))
                self.seq += 1
                sample["seq"], sample["rt"] = self.seq, round(now, 3)
                self.samples.append(sample)
            if lines:
                self.device = device or self.device
                self.last_rt = now
                self.total += len(lines)
                try:
                    with open(self._path(now), "a", encoding="utf-8") as handle:
                        handle.write("\n".join(lines) + "\n")
                except OSError as error:
                    print(f"perf-dashboard: cannot append: {error}", file=sys.stderr)
        return len(lines)

    def since(self, seq):
        with self.lock:
            rows = [s for s in self.samples if s["seq"] > seq]
            return {
                "epoch": self.epoch, "next": self.seq, "now": round(time.time(), 3),
                "lastRt": round(self.last_rt, 3), "device": self.device, "samples": rows,
            }

    def clear(self):
        with self.lock:
            self.samples.clear()
            self.epoch = int(time.time() * 1000)

    def csv(self):
        with self.lock:
            rows = list(self.samples)
        gauges = sorted({n for s in rows for n in s.get("gauges", {})})
        counts = sorted({n for s in rows for n in s.get("counts", {})})
        out = io.StringIO()
        writer = csv.writer(out)
        head = ["t", "time", "active"]
        for group, keys in GROUPS.items():
            head += [f"{group}.{k}" for k in keys]
        head += ["thermal", "lowPower", "battery", "charging"]
        head += [f"gauge:{n}" for n in gauges] + [f"count:{n}" for n in counts] + ["events"]
        writer.writerow(head)
        for s in rows:
            stamp = time.strftime("%Y-%m-%d %H:%M:%S", time.localtime(s["t"]))
            row = [s["t"], stamp, s.get("active", "")]
            for group, keys in GROUPS.items():
                row += [s[group][k] for k in keys]
            row += [s.get("thermal", ""), s.get("lowPower", ""), s.get("battery", ""), s.get("charging", "")]
            row += [s.get("gauges", {}).get(n, "") for n in gauges]
            row += [s.get("counts", {}).get(n, "") for n in counts]
            row.append("; ".join((e["name"] + " " + e["detail"]).strip() for e in s.get("events", [])))
            writer.writerow(row)
        return out.getvalue()


class Bench:
    """The thin shell-out to ~/.cmux/chat-bench/chat-bench (`list --json`, `run NAME`)."""

    def __init__(self):
        self.lock = threading.Lock()
        self.last = None

    @staticmethod
    def installed():
        return os.path.isfile(BENCH_TOOL) and os.access(BENCH_TOOL, os.X_OK)

    def scenarios(self):
        if not self.installed():
            return {"installed": False, "message": "bench tool not installed", "tool": BENCH_TOOL, "scenarios": []}
        try:
            done = subprocess.run([BENCH_TOOL, "list", "--json"], capture_output=True, text=True, timeout=15)
            listed = json.loads(done.stdout)
        except (OSError, ValueError, subprocess.SubprocessError) as error:
            return {"installed": True, "message": f"chat-bench list --json failed: {error}", "scenarios": []}
        if isinstance(listed, dict):
            listed = listed.get("scenarios", [])
        return {"installed": True, "scenarios": listed if isinstance(listed, list) else []}

    def run(self, scenario):
        if not self.installed():
            return 404, {"installed": False, "message": "bench tool not installed", "tool": BENCH_TOOL}
        if not isinstance(scenario, str) or not SCENARIO.match(scenario):
            return 400, {"message": "scenario: letters, digits, . _ - (at most 64)"}
        with self.lock:
            if self.last and self.last["running"]:
                return 409, {"message": f"{self.last['scenario']} is still running"}
            state = {"scenario": scenario, "running": True, "exit": None, "started": time.time(), "output": "",
                     "args": ["run", scenario, "--replace"]}
            self.last = state
        threading.Thread(target=self._work, args=(state,), daemon=True).start()
        return 200, {"installed": True, "started": True, "scenario": scenario}

    def stop(self):
        if not self.installed():
            return 404, {"installed": False, "message": "bench tool not installed", "tool": BENCH_TOOL}
        with self.lock:
            if self.last and self.last["running"]:
                return 409, {"message": f"{self.last['scenario']} is still starting or stopping"}
            state = {"scenario": "stop", "running": True, "exit": None, "started": time.time(), "output": "",
                     "args": ["stop"]}
            self.last = state
        threading.Thread(target=self._work, args=(state,), daemon=True).start()
        return 200, {"installed": True, "started": True, "scenario": "stop"}

    def _work(self, state):
        try:
            process = subprocess.Popen([BENCH_TOOL] + state["args"], stdout=subprocess.PIPE,
                                       stderr=subprocess.STDOUT, text=True, errors="replace")
            for line in process.stdout:
                with self.lock:
                    state["output"] = (state["output"] + line)[-4000:]
            code = process.wait()
        except OSError as error:
            code = -1
            with self.lock:
                state["output"] += f"\n{error}"
        with self.lock:
            state["running"], state["exit"], state["finished"] = False, code, time.time()

    def status(self):
        with self.lock:
            out = {"installed": self.installed(), "last": dict(self.last) if self.last else None}
        if out["installed"]:
            # What the tool itself says is up now: a scenario's chats stay after its driver ends.
            try:
                done = subprocess.run([BENCH_TOOL, "status", "--json"], capture_output=True, text=True, timeout=20)
                tool = json.loads(done.stdout)
                out["tool"] = {k: tool.get(k) for k in ("active", "app_running", "scenario", "elapsed", "seconds",
                                                        "driver_running", "finished", "errors", "say")}
                out["tool"]["chats"] = [{k: c.get(k) for k in ("name", "status", "turns", "step", "history_turns",
                                                               "history_target", "pending_permissions")}
                                        for c in tool.get("chats") or []]
            except (OSError, ValueError, subprocess.SubprocessError) as error:
                out["tool"] = {"say": f"chat-bench status failed: {error}"}
        return out


class Handler(BaseHTTPRequestHandler):
    server_version = "cmux-perf-dashboard/1"
    protocol_version = "HTTP/1.1"
    store = None
    bench = None
    port = 17350

    def log_message(self, *_):
        pass

    def _send(self, code, body, kind="application/json", extra=None):
        data = body if isinstance(body, bytes) else body.encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", kind)
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Cache-Control", "no-store")
        for key, value in (extra or {}).items():
            self.send_header(key, value)
        self.end_headers()
        self.wfile.write(data)

    def _json(self, code, value, extra=None):
        self._send(code, json.dumps(value, separators=(",", ":")), extra=extra)

    def _body(self):
        try:
            length = int(self.headers.get("Content-Length", "0"))
        except ValueError:
            return None
        if length <= 0 or length > MAX_BODY:
            return None
        try:
            value = json.loads(self.rfile.read(length).decode("utf-8"))
        except ValueError:
            return None
        return value if isinstance(value, dict) else None

    def _trusted(self):
        """Loopback (this Mac's browser, `tailscale serve`) or a tailnet peer."""
        try:
            peer = ipaddress.ip_address(self.client_address[0].split("%")[0])
        except ValueError:
            return False
        if peer.version == 6 and peer.ipv4_mapped:
            peer = peer.ipv4_mapped
        return peer.is_loopback or (peer.version == 4 and peer in TAILNET)

    def do_GET(self):
        url = urlparse(self.path)
        if url.path == "/":
            self._send(200, PAGE, "text/html; charset=utf-8")
        elif url.path == "/phone":
            self._send(200, self._phone_page(), "text/html; charset=utf-8")
        elif url.path == "/samples":
            try:
                since = int(parse_qs(url.query).get("since", ["0"])[0])
            except ValueError:
                since = 0
            self._json(200, self.store.since(since))
        elif url.path == "/export.json":
            name = time.strftime("cmux-perf-%Y%m%d-%H%M%S.json")
            self._json(200, self.store.since(0), {"Content-Disposition": f'attachment; filename="{name}"'})
        elif url.path == "/export.csv":
            name = time.strftime("cmux-perf-%Y%m%d-%H%M%S.csv")
            self._send(200, self.store.csv(), "text/csv; charset=utf-8", {"Content-Disposition": f'attachment; filename="{name}"'})
        elif url.path == "/bench/scenarios":
            self._json(200, self.bench.scenarios())
        elif url.path == "/bench/status":
            self._json(200, self.bench.status())
        elif url.path == "/health":
            with self.store.lock:
                held, last = len(self.store.samples), self.store.last_rt
            self._json(200, {"ok": True, "samples": held, "lastIngestAgo": round(time.time() - last, 1) if last else None})
        else:
            self._json(404, {"message": "not found"})

    def do_POST(self):
        url = urlparse(self.path)
        if url.path == "/ingest":
            body = self._body()
            if body is None:
                self._json(400, {"message": "expected a JSON object under 2 MB"})
            else:
                self._json(200, {"ok": True, "accepted": self.store.ingest(body)})
        elif url.path == "/clear":
            self._drain()
            if not self._trusted():
                self._json(403, {"message": "loopback or tailnet only"})
            else:
                self.store.clear()
                self._json(200, {"ok": True})
        elif url.path in ("/bench/run", "/bench"):
            body = self._body() or {}
            if not self._trusted():
                self._json(403, {"message": "loopback or tailnet only"})
            else:
                code, value = self.bench.run(body.get("scenario"))
                self._json(code, value)
        elif url.path == "/bench/stop":
            self._drain()
            if not self._trusted():
                self._json(403, {"message": "loopback or tailnet only"})
            else:
                code, value = self.bench.stop()
                self._json(code, value)
        else:
            self._drain()
            self._json(404, {"message": "not found"})

    def _drain(self):
        try:
            length = min(int(self.headers.get("Content-Length", "0")), MAX_BODY)
        except ValueError:
            length = 0
        if length > 0:
            self.rfile.read(length)

    def _phone_page(self):
        host = (self.headers.get("Host") or "").strip()
        name, _, port = host.partition(":")
        if not HOST.match(name):
            name = ""
        name = app_host(name) if name else name
        secure = name.lower().endswith(".ts.net")
        links = []
        if name:
            links.append(("1. Point the app at this Mac", f"cmux-dev://switch?name=perf.dashboard.host&value={name}"))
            if not secure and port.isdigit() and int(port) != 17350:
                links.append(("1b. Use this port", f"cmux-dev://switch?name=perf.dashboard.port&value={port}"))
            links.append(("2. Turn the sampler on", "cmux-dev://switch?name=perf.dashboard&value=on"))
            links.append(("Turn it off", "cmux-dev://switch?name=perf.dashboard&value=off"))
        rows = "".join(f'<p><a class="b" href="{href}">{label}</a><br><code>{href}</code></p>' for label, href in links)
        if not rows:
            rows = "<p>Open this page by the Mac's address (an IP or a name), not through a proxy.</p>"
        return PHONE_PAGE.replace("__ROWS__", rows)


def app_host(name):
    """The address the app should post to for a page opened at `name`.

    The app sends plain http to any host but a `.ts.net` one, and App Transport Security lets it
    (`NSAllowsLocalNetworking`) only for local addresses: private and link-local IPs, `.local` and
    unqualified names. A tailnet IP (100.64.0.0/10) is not one: every post to it failed with
    NSURLErrorDomain -1022 on an iOS 27 simulator (2026-12-06). For a page opened at a tailnet IP
    the link names this Mac by its MagicDNS short name instead (the reverse lookup's first label),
    which the phone's Tailscale resolves and ATS allows; anything else is kept as given.
    """
    try:
        ip = ipaddress.ip_address(name)
    except ValueError:
        return name
    if ip.version != 4 or ip not in TAILNET:
        return name
    try:
        full = socket.gethostbyaddr(name)[0]
    except OSError:
        return name
    short = full.split(".", 1)[0]
    return short if full.lower().endswith(".ts.net") and HOST.match(short) else name


PHONE_PAGE = """<!doctype html><html lang="en"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1"><title>cmux perf dashboard: phone setup</title>
<style>
:root{color-scheme:light dark;--bg:#f9f9f9;--ink:#191919;--ink2:#666;--card:#fff;--line:rgba(11,11,11,.1);--accent:#257de0}
@media (prefers-color-scheme:dark){:root{--bg:#0b0b0b;--ink:#efefef;--ink2:#9c9c9c;--card:#191919;--line:rgba(255,255,255,.1);--accent:#338ced}}
body{font:16px/1.45 system-ui,-apple-system,sans-serif;background:var(--bg);color:var(--ink);margin:0;padding:20px}
main{max-width:520px;margin:0 auto;background:var(--card);border:1px solid var(--line);border-radius:12px;padding:20px}
h1{font-size:19px;margin:0 0 6px}p{margin:14px 0}small,code{color:var(--ink2);font-size:12px;word-break:break-all}
a.b{display:inline-block;background:var(--accent);color:#fff;text-decoration:none;font-weight:600;padding:10px 14px;border-radius:9px}
</style></head><body><main>
<h1>cmux perf dashboard</h1>
<small>Open this page in Safari on the iPhone, then tap the links in order. Each one opens the cmux dev build
and sets a developer switch (Settings &gt; Developer &gt; Switches shows them). With several cmux dev builds
installed, iOS picks which one opens the link; if the wrong one opens, set the switch in the right app's
Settings instead.</small>
__ROWS__
</main></body></html>"""


PAGE = r"""<!doctype html>
<html lang="en"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>cmux iPhone performance</title>
<style>
:root{
  color-scheme:light;
  --plane:#f9f9f9;--surface:#ffffff;--ink:#191919;--ink2:#666666;--grid:#e7e7e7;--axis:#c2c2c2;
  --border:rgba(11,11,11,0.10);--wash:rgba(11,11,11,0.05);
  --s1:#257de0;--s2:#f47230;
  --good:#0aac23;--warning:#fbb315;--serious:#f18a59;--critical:#dc3c3d;
}
@media (prefers-color-scheme:dark){:root:not([data-theme=light]){
  color-scheme:dark;
  --plane:#0b0b0b;--surface:#191919;--ink:#efefef;--ink2:#9c9c9c;--grid:#303030;--axis:#474747;
  --border:rgba(255,255,255,0.10);--wash:rgba(255,255,255,0.07);
  --s1:#338ced;--s2:#e76624;
}}
:root[data-theme=dark]{
  color-scheme:dark;
  --plane:#0b0b0b;--surface:#191919;--ink:#efefef;--ink2:#9c9c9c;--grid:#303030;--axis:#474747;
  --border:rgba(255,255,255,0.10);--wash:rgba(255,255,255,0.07);
  --s1:#338ced;--s2:#e76624;
}
*{box-sizing:border-box}
body{margin:0;background:var(--plane);color:var(--ink);font:13px/1.4 system-ui,-apple-system,"Segoe UI",sans-serif}
header{display:flex;flex-wrap:wrap;align-items:baseline;gap:6px 16px;padding:16px 20px 4px}
h1{font-size:17px;font-weight:650;margin:0}
h2{font-size:12px;font-weight:600;color:var(--ink2);margin:22px 20px 8px;text-transform:none}
#status{display:flex;align-items:center;gap:7px;color:var(--ink2)}
#dot{font-size:11px}
#device{color:var(--ink2);flex-basis:100%}
.bar{display:flex;flex-wrap:wrap;gap:8px;align-items:center;padding:10px 20px}
.seg{display:inline-flex;border:1px solid var(--border);border-radius:8px;overflow:hidden;background:var(--surface)}
.seg button{border:0;border-radius:0;background:transparent}
.seg button[aria-pressed=true]{background:var(--wash);font-weight:650;color:var(--ink)}
button,a.btn,select{font:inherit;color:var(--ink);background:var(--surface);border:1px solid var(--border);border-radius:8px;padding:5px 11px;cursor:pointer;text-decoration:none}
button:hover,a.btn:hover{background:var(--wash)}
button:focus-visible,a.btn:focus-visible,select:focus-visible,canvas:focus-visible{outline:2px solid var(--s1);outline-offset:1px}
button:disabled{opacity:.5;cursor:default}
.spacer{flex:1}
.tiles{display:grid;grid-template-columns:repeat(auto-fill,minmax(150px,1fr));gap:10px;padding:0 20px}
.tile{background:var(--surface);border:1px solid var(--border);border-radius:10px;padding:10px 12px}
.tile .k{color:var(--ink2);font-size:12px}
.tile .v{font-size:22px;font-weight:650;margin:1px 0;white-space:nowrap}
.tile .v small{font-size:12px;font-weight:500;color:var(--ink2);margin-left:3px}
.tile .d{color:var(--ink2);font-size:11.5px;white-space:nowrap}
.grid{display:grid;grid-template-columns:repeat(auto-fill,minmax(440px,1fr));gap:10px;padding:0 20px}
.grid.small{grid-template-columns:repeat(auto-fill,minmax(300px,1fr))}
.card{background:var(--surface);border:1px solid var(--border);border-radius:10px;padding:10px 12px 6px;min-width:0}
.card .head{display:flex;flex-wrap:wrap;align-items:baseline;gap:4px 14px;margin-bottom:4px}
.card .title{font-weight:650}
.card .unit{color:var(--ink2);font-size:12px}
.legend{display:flex;flex-wrap:wrap;gap:3px 12px;color:var(--ink2);font-size:12px;margin-left:auto}
.legend span{display:inline-flex;align-items:center;gap:5px;white-space:nowrap}
.legend b{color:var(--ink);font-weight:600;font-variant-numeric:tabular-nums}
.key{display:inline-block;width:14px;height:0;border-top:2px solid var(--c);border-radius:1px}
canvas{display:block;width:100%;height:170px;touch-action:pan-y}
.small canvas{height:120px}
#tip{position:fixed;z-index:5;pointer-events:none;background:var(--surface);border:1px solid var(--border);border-radius:8px;
  box-shadow:0 4px 18px rgba(0,0,0,.18);padding:7px 10px;font-size:12px;display:none;max-width:280px}
#tip .t{color:var(--ink2);margin-bottom:3px;font-variant-numeric:tabular-nums}
#tip .r{display:flex;align-items:center;gap:6px;white-space:nowrap}
#tip .r b{font-weight:650;font-variant-numeric:tabular-nums}
#tip .r i{font-style:normal;color:var(--ink2)}
#tip .e{color:var(--ink2);margin-top:3px;white-space:normal}
table{border-collapse:collapse;width:100%;font-size:12px}
th,td{text-align:left;padding:4px 10px 4px 0;border-bottom:1px solid var(--grid);vertical-align:top}
th{color:var(--ink2);font-weight:500}
td.n{font-variant-numeric:tabular-nums;white-space:nowrap}
.panel{margin:0 20px;background:var(--surface);border:1px solid var(--border);border-radius:10px;padding:10px 12px}
.muted{color:var(--ink2)}
#empty{margin:10px 20px;padding:14px 16px;background:var(--surface);border:1px solid var(--border);border-radius:10px}
#empty code{background:var(--wash);padding:1px 5px;border-radius:4px;font-size:12px}
#empty ol{margin:8px 0 0;padding-left:20px}#empty li{margin:4px 0}
details{margin:0 20px 30px}summary{cursor:pointer;color:var(--ink2);margin:16px 0 8px}
#benchOut{white-space:pre-wrap;font:11.5px/1.4 ui-monospace,Menlo,monospace;color:var(--ink2);max-height:160px;overflow:auto;margin:8px 0 0}
@media (max-width:520px){.grid,.grid.small{grid-template-columns:1fr}}
</style></head>
<body>
<header>
  <h1>cmux iPhone performance</h1>
  <div id="status" role="status"><span id="dot">●</span><span id="statusText">Connecting</span></div>
  <div id="device"></div>
</header>

<div class="bar">
  <div class="seg" id="ranges" role="group" aria-label="Time range">
    <button data-r="60">1 min</button><button data-r="300" aria-pressed="true">5 min</button>
    <button data-r="900">15 min</button><button data-r="3600">1 h</button><button data-r="0">All</button>
  </div>
  <button id="pause" aria-pressed="false">Pause</button>
  <button id="clear">Clear</button>
  <span class="spacer"></span>
  <a class="btn" href="/export.json" download>Export JSON</a>
  <a class="btn" href="/export.csv" download>Export CSV</a>
</div>

<div id="empty" hidden>
  <b>Waiting for the phone.</b> <span class="muted">Nothing has arrived yet. On the iPhone (a DEBUG or Demo build):</span>
  <ol>
    <li>Open <code id="phoneURL"></code> in Safari and tap the two links, or</li>
    <li>set the switches by hand: <code>perf.dashboard.host</code> = this Mac's address, then Settings &gt; Developer &gt; Switches &gt; Perf Dashboard &gt; On.</li>
  </ol>
</div>

<div class="tiles" id="tiles"></div>

<h2>Memory, CPU and frames</h2>
<div class="grid" id="main"></div>

<h2>System</h2>
<div class="grid small" id="system"></div>

<h2 id="namedTitle" hidden>Named metrics from the app</h2>
<div class="grid small" id="named"></div>

<h2>Events</h2>
<div class="panel"><div id="noEvents" class="muted">No events yet. The app's <code>cmux.perf.event</code> markers (bench phases, memory warnings) appear here and as dashed lines on every chart.</div>
<table id="events" hidden><thead><tr><th>Time</th><th>Event</th><th>Detail</th></tr></thead><tbody></tbody></table></div>

<h2>Benchmark</h2>
<div class="panel" id="bench">
  <div class="bar" style="padding:0">
    <select id="scenario" aria-label="Scenario" disabled><option>Loading</option></select>
    <button id="run" disabled>Run</button>
    <button id="stop" disabled>Stop</button>
    <span id="benchState" class="muted"></span>
  </div>
  <div id="benchDesc" class="muted" style="margin:8px 0 0"></div>
  <div id="benchUp" class="muted" style="margin:6px 0 0"></div>
  <div id="benchOut" hidden></div>
</div>

<details><summary>Latest samples (table view)</summary>
<div class="panel" style="margin:0;overflow:auto"><table id="rows"><thead></thead><tbody></tbody></table></div></details>

<div id="tip"></div>

<script>
"use strict";
const $ = id => document.getElementById(id);
const el = (tag, cls, text) => { const n = document.createElement(tag); if (cls) n.className = cls; if (text != null) n.textContent = text; return n; };
const S = { samples: [], events: [], next: 0, epoch: null, device: {}, range: 300, paused: false, pausedAt: 0,
            hoverT: null, hoverChart: null, skew: 0, clientSkew: 0, lastRt: 0, serverNow: 0, gauges: {}, counts: {}, ok: false };
const GAP = 3.5; // seconds without a sample that break a line (the app was in the background or unreachable)

// ---- colors: read the CSS custom properties, again when the scheme changes
let C = {};
function readColors() {
  const cs = getComputedStyle(document.documentElement);
  for (const k of ["surface","ink","ink2","grid","axis","s1","s2","good","warning","serious","critical"]) C[k] = cs.getPropertyValue("--" + k).trim();
}
// ?theme=light or ?theme=dark overrides the system setting.
const forced = new URLSearchParams(location.search).get("theme");
if (forced === "light" || forced === "dark") document.documentElement.dataset.theme = forced;
readColors();
matchMedia("(prefers-color-scheme: dark)").addEventListener("change", () => { readColors(); drawAll(); });

// ---- formatting
const fmt = (v, d) => v == null || !isFinite(v) ? "–" : (Math.abs(v) >= 1000 ? Math.round(v).toLocaleString("en-US") : v.toFixed(d == null ? (Math.abs(v) >= 100 ? 0 : 1) : d));
const clock = (t, secs) => { const d = new Date(t * 1000); const p = n => String(n).padStart(2, "0"); return p(d.getHours()) + ":" + p(d.getMinutes()) + (secs === false ? "" : ":" + p(d.getSeconds())); };
function niceMax(v) { if (!(v > 0)) return 1; const e = Math.pow(10, Math.floor(Math.log10(v))); const m = v / e; return (m <= 1 ? 1 : m <= 2 ? 2 : m <= 4 ? 4 : m <= 6 ? 6 : m <= 8 ? 8 : 10) * e; }

// ---- chart registry
const charts = [];
function addChart(parent, spec) {
  const card = el("div", "card"), head = el("div", "head");
  head.append(el("span", "title", spec.title));
  if (spec.unit) head.append(el("span", "unit", spec.unit));
  const legend = el("div", "legend");
  head.append(legend);
  const canvas = el("canvas");
  canvas.tabIndex = 0;
  canvas.setAttribute("role", "img");
  canvas.setAttribute("aria-label", spec.title + (spec.unit ? ", " + spec.unit : "") + ". Arrow keys move the readout; the table view below lists the values.");
  card.append(head, canvas);
  parent.append(card);
  const chart = Object.assign({ canvas, legend, card, digits: null }, spec);
  chart.series.forEach((s, i) => { s.color = i === 0 ? "s1" : "s2"; });
  buildLegend(chart);
  canvas.addEventListener("pointermove", e => hover(chart, e));
  canvas.addEventListener("pointerleave", () => unhover());
  canvas.addEventListener("blur", () => unhover());
  canvas.addEventListener("keydown", e => keyHover(chart, e));
  charts.push(chart);
  return chart;
}
function buildLegend(chart) {
  chart.legend.textContent = "";
  chart.readouts = [];
  // One series: the title names it, so only its current value shows. Two: a legend with line keys.
  chart.series.forEach(s => {
    const item = el("span");
    if (chart.series.length > 1) { const key = el("span", "key"); key.style.setProperty("--c", "var(--" + s.color + ")"); item.append(key, el("span", null, s.name)); }
    const b = el("b", null, "–"); item.append(b); chart.readouts.push(b);
    chart.legend.append(item);
  });
  (chart.marks || []).forEach(m => { chart.legend.append(el("span", null, m.glyph + " " + m.name)); });
}

const mainSpecs = [
  { id: "mem", title: "Memory", unit: "MB", series: [
      { name: "Footprint", get: s => s.mem.footprintMB }, { name: "Resident", get: s => s.mem.residentMB } ] },
  { id: "cpu", title: "CPU", unit: "% of one core", series: [
      { name: "Process", get: s => s.cpu.process }, { name: "Main thread", get: s => s.cpu.main } ] },
  { id: "fps", title: "Frames per second", unit: "fps", floor: 60, series: [ { name: "fps", get: s => s.active === false ? null : s.frames.fps } ] },
  { id: "hitch", title: "Hitch time", unit: "ms late per second", floor: 10, series: [ { name: "hitch", get: s => s.active === false ? null : s.frames.hitchMsPerS } ],
    marks: [ { glyph: "▼", name: "stall over 250 ms", color: "critical", get: s => s.frames.stall250 },
             { glyph: "▲", name: "stall over 50 ms", color: "serious", get: s => s.frames.stall50 - s.frames.stall250, low: true } ] },
  { id: "longest", title: "Longest frame", unit: "ms", floor: 20, series: [ { name: "longest", get: s => s.active === false ? null : s.frames.longestMs } ] },
  { id: "dropped", title: "Dropped frames", unit: "per second", floor: 4, digits: 0, series: [ { name: "dropped", get: s => s.active === false ? null : s.frames.dropped } ] },
];
const systemSpecs = [
  { id: "threads", title: "Threads", unit: "count", digits: 0, series: [ { name: "threads", get: s => s.cpu.threads } ] },
  { id: "avail", title: "Memory left before the limit", unit: "MB", series: [ { name: "available", get: s => s.mem.availableMB || null } ] },
  { id: "thermal", title: "Thermal state", unit: "0 nominal, 1 fair, 2 serious, 3 critical", max: 3, digits: 0, series: [ { name: "thermal", get: s => s.thermal } ] },
];
mainSpecs.forEach(s => addChart($("main"), s));
systemSpecs.forEach(s => addChart($("system"), s));

function ensureNamed(kind, name) {
  const book = kind === "gauge" ? S.gauges : S.counts;
  if (book[name]) return;
  $("namedTitle").hidden = false;
  // A gauge holds its last value between reports; a count is the sum reported in each second.
  const get = kind === "gauge" ? (s => s._g ? s._g[name] : null) : (s => (s.counts && s.counts[name]) || 0);
  book[name] = addChart($("named"), { id: kind + ":" + name, title: name, unit: kind === "gauge" ? "gauge" : "count per second", series: [ { name, get } ] });
}

// ---- time window
function nowT() { return S.serverNow ? (Date.now() / 1000 + S.clientSkew) + S.skew : Date.now() / 1000; }
function windowT() {
  const t1 = S.paused ? S.pausedAt : nowT();
  const first = S.samples.length ? S.samples[0].t : t1 - 60;
  const t0 = S.range ? t1 - S.range : Math.min(first, t1 - 60);
  return [t0, t1];
}
function lowerBound(t) { let lo = 0, hi = S.samples.length; while (lo < hi) { const m = (lo + hi) >> 1; if (S.samples[m].t < t) lo = m + 1; else hi = m; } return lo; }
function nearest(t) {
  if (!S.samples.length) return null;
  const i = lowerBound(t); const a = S.samples[Math.max(0, i - 1)], b = S.samples[Math.min(S.samples.length - 1, i)];
  const best = Math.abs(a.t - t) <= Math.abs(b.t - t) ? a : b;
  return Math.abs(best.t - t) <= GAP ? best : null;
}

// ---- drawing
const PAD = { l: 46, r: 10, t: 10, b: 20 };
function draw(chart) {
  const cv = chart.canvas, dpr = window.devicePixelRatio || 1, w = cv.clientWidth, h = cv.clientHeight;
  if (!w || !h) return;
  if (cv.width !== Math.round(w * dpr) || cv.height !== Math.round(h * dpr)) { cv.width = Math.round(w * dpr); cv.height = Math.round(h * dpr); }
  const g = cv.getContext("2d");
  g.setTransform(dpr, 0, 0, dpr, 0, 0);
  g.clearRect(0, 0, w, h);
  const [t0, t1] = windowT(), pw = w - PAD.l - PAD.r, ph = h - PAD.t - PAD.b;
  const X = t => PAD.l + (t - t0) / (t1 - t0) * pw;
  const i0 = Math.max(0, lowerBound(t0) - 1), i1 = Math.min(S.samples.length, lowerBound(t1) + 1);
  let top = chart.floor || 0;
  for (let i = i0; i < i1; i++) for (const s of chart.series) { const v = s.get(S.samples[i]); if (v != null && v > top) top = v; }
  top = chart.max || niceMax(top * 1.05);
  const ticks = chart.max || 4, tickStep = top / ticks, tickDigits = Number.isInteger(tickStep) ? 0 : Number.isInteger(Math.round(tickStep * 1e6) / 1e5) ? 1 : 2;
  const Y = v => PAD.t + ph - Math.min(1, Math.max(0, v / top)) * ph;
  chart.geom = { X, t0, t1, pw, w, h };

  // grid and axes: recessive, labels in the secondary ink
  g.font = "11px system-ui,-apple-system,sans-serif"; g.textBaseline = "middle"; g.lineWidth = 1;
  for (let k = 0; k <= ticks; k++) {
    const v = top * k / ticks, y = Math.round(Y(v)) + 0.5;
    g.strokeStyle = k === 0 ? C.axis : C.grid; g.beginPath(); g.moveTo(PAD.l, y); g.lineTo(w - PAD.r, y); g.stroke();
    g.fillStyle = C.ink2; g.textAlign = "right"; g.fillText(fmt(v, tickDigits), PAD.l - 6, y);
  }
  const span = t1 - t0, steps = [5, 10, 15, 30, 60, 120, 300, 600, 900, 1800, 3600];
  const step = steps.find(s => span / s <= Math.max(2, Math.floor(pw / 90))) || 7200;
  g.textAlign = "center"; g.textBaseline = "alphabetic";
  for (let t = Math.ceil(t0 / step) * step; t <= t1; t += step) {
    const x = X(t); if (x < PAD.l + 16 || x > w - PAD.r - 16) continue;
    g.fillStyle = C.ink2; g.fillText(clock(t, step < 60), x, h - 5);
  }

  // event markers: dashed hairlines
  g.save(); g.setLineDash([3, 3]); g.strokeStyle = C.axis;
  for (const e of S.events) { if (e.t < t0 || e.t > t1) continue; const x = Math.round(X(e.t)) + 0.5; g.beginPath(); g.moveTo(x, PAD.t); g.lineTo(x, PAD.t + ph); g.stroke(); }
  g.restore();

  // lines: 2 px, broken where samples are missing; many points per pixel keep each pixel's peak
  g.save(); g.beginPath(); g.rect(PAD.l, PAD.t - 2, pw, ph + 4); g.clip();
  const per = Math.max(1, Math.ceil((i1 - i0) / (pw * 2)));
  for (let si = chart.series.length - 1; si >= 0; si--) {
    const s = chart.series[si];
    g.strokeStyle = C[s.color]; g.lineWidth = 2; g.lineJoin = "round"; g.lineCap = "round"; g.beginPath();
    let lastT = null, pen = false, lone = [];
    for (let i = i0; i < i1; i += per) {
      let best = null, bt = 0;
      for (let j = i; j < Math.min(i + per, i1); j++) { const v = s.get(S.samples[j]); if (v != null && (best == null || v > best)) { best = v; bt = S.samples[j].t; } }
      if (best == null) { pen = false; continue; }
      const x = X(bt), y = Y(best);
      if (pen && bt - lastT <= GAP * per) g.lineTo(x, y); else { g.moveTo(x, y); lone.push([x, y]); }
      pen = true; lastT = bt;
    }
    g.stroke();
    g.fillStyle = C[s.color]; for (const [x, y] of lone) { g.beginPath(); g.arc(x, y, 1.5, 0, 6.3); g.fill(); }
  }
  // stall marks: status color plus a shape, named in the legend
  for (const m of chart.marks || []) {
    g.fillStyle = C[m.color];
    for (let i = i0; i < i1; i++) {
      const s = S.samples[i]; if (!(m.get(s) > 0)) continue;
      const x = X(s.t), y = m.low ? PAD.t + ph - 2 : PAD.t + 1, d = m.low ? -1 : 1;
      g.beginPath(); g.moveTo(x - 4, y); g.lineTo(x + 4, y); g.lineTo(x, y + d * 7); g.closePath(); g.fill();
    }
  }
  g.restore();

  // crosshair and the hovered points (a surface ring keeps them clear of the line)
  const hs = S.hoverT != null ? nearest(S.hoverT) : null;
  if (hs && hs.t >= t0 && hs.t <= t1) {
    const x = Math.round(X(hs.t)) + 0.5;
    g.strokeStyle = C.ink2; g.lineWidth = 1; g.beginPath(); g.moveTo(x, PAD.t); g.lineTo(x, PAD.t + ph); g.stroke();
    for (const s of chart.series) { const v = s.get(hs); if (v == null) continue;
      g.beginPath(); g.arc(X(hs.t), Y(v), 5, 0, 6.3); g.fillStyle = C.surface; g.fill();
      g.beginPath(); g.arc(X(hs.t), Y(v), 3.5, 0, 6.3); g.fillStyle = C[s.color]; g.fill(); }
  }
  // readouts: the hovered sample's values, else the latest
  const shown = hs || S.samples[S.samples.length - 1];
  chart.series.forEach((s, i) => { chart.readouts[i].textContent = shown ? fmt(s.get(shown), chart.digits) : "–"; });
}
let queued = false;
function drawAll() { if (queued) return; queued = true; requestAnimationFrame(() => { queued = false; charts.forEach(draw); }); }
addEventListener("resize", drawAll);

// ---- hover: one crosshair across every chart, one tooltip listing every series at that time
function hover(chart, e) {
  const r = chart.canvas.getBoundingClientRect(), gm = chart.geom; if (!gm) return;
  const t = gm.t0 + (e.clientX - r.left - PAD.l) / gm.pw * (gm.t1 - gm.t0);
  S.hoverT = t; S.hoverChart = chart; showTip(chart, e.clientX, e.clientY); drawAll();
}
function keyHover(chart, e) {
  if (e.key !== "ArrowLeft" && e.key !== "ArrowRight") { if (e.key === "Escape") unhover(); return; }
  e.preventDefault();
  if (!S.samples.length) return;
  const cur = S.hoverT == null ? S.samples.length - 1 : Math.min(S.samples.length - 1, lowerBound(S.hoverT));
  const i = Math.max(0, Math.min(S.samples.length - 1, cur + (e.key === "ArrowLeft" ? -1 : 1)));
  S.hoverT = S.samples[i].t; S.hoverChart = chart;
  const r = chart.canvas.getBoundingClientRect(); draw(chart);
  showTip(chart, r.left + (chart.geom ? chart.geom.X(S.hoverT) : 60), r.top + 30); drawAll();
}
function unhover() { S.hoverT = null; S.hoverChart = null; $("tip").style.display = "none"; drawAll(); }
function showTip(chart, cx, cy) {
  const tip = $("tip"), s = nearest(S.hoverT);
  if (!s) { tip.style.display = "none"; return; }
  tip.textContent = "";
  tip.append(el("div", "t", clock(s.t) + (s.active === false ? " · in the background" : "")));
  for (const sr of chart.series) {
    const row = el("div", "r"), key = el("span", "key"); key.style.setProperty("--c", "var(--" + sr.color + ")");
    row.append(key, el("b", null, fmt(sr.get(s), chart.digits)), el("i", null, (chart.series.length > 1 ? sr.name + " " : "") + (chart.unit || "")));
    tip.append(row);
  }
  for (const m of chart.marks || []) { const n = m.get(s); if (n > 0) tip.append(el("div", "e", m.glyph + " " + n + " " + m.name)); }
  for (const e of S.events) if (Math.abs(e.t - s.t) <= 1) tip.append(el("div", "e", "◆ " + e.name + (e.detail ? ": " + e.detail : "")));
  tip.style.display = "block";
  const tw = tip.offsetWidth, th = tip.offsetHeight;
  tip.style.left = Math.max(6, Math.min(innerWidth - tw - 6, cx + 14)) + "px";
  tip.style.top = Math.max(6, Math.min(innerHeight - th - 6, cy - th - 10)) + "px";
}

// ---- tiles: current, peak and average over the range shown
const tileSpecs = [
  ["Memory footprint", "MB", s => s.mem.footprintMB],
  ["CPU, process", "%", s => s.cpu.process],
  ["CPU, main thread", "%", s => s.cpu.main],
  ["Frames per second", "fps", s => s.active === false ? null : s.frames.fps, "low"],
  ["Hitch time", "ms/s", s => s.active === false ? null : s.frames.hitchMsPerS],
  ["Longest frame", "ms", s => s.active === false ? null : s.frames.longestMs],
  ["Stalls over 50 ms", "", s => s.frames.stall50, "sum"],
  ["Stalls over 250 ms", "", s => s.frames.stall250, "sum"],
  ["Threads", "", s => s.cpu.threads, "int"],
];
const tiles = tileSpecs.map(([k, unit, get, mode]) => {
  const t = el("div", "tile"), v = el("div", "v"), d = el("div", "d");
  t.append(el("div", "k", k), v, d); $("tiles").append(t);
  return { v, d, unit, get, mode };
});
const stateTile = (() => { const t = el("div", "tile"), v = el("div", "v"), d = el("div", "d"); t.append(el("div", "k", "Device state"), v, d); $("tiles").append(t); return { v, d }; })();
const THERMAL = [["●", "Nominal", "good"], ["▲", "Fair", "warning"], ["▲", "Serious", "serious"], ["■", "Critical", "critical"]];
function setValue(node, text, unit) { node.textContent = text; if (unit) node.append(el("small", null, unit)); }
function updateTiles() {
  const [t0, t1] = windowT(), i0 = lowerBound(t0), i1 = lowerBound(t1 + 1), last = S.samples[S.samples.length - 1];
  for (const tile of tiles) {
    let n = 0, sum = 0, peak = null, low = null;
    for (let i = i0; i < i1; i++) { const v = tile.get(S.samples[i]); if (v == null) continue; n++; sum += v; if (peak == null || v > peak) peak = v; if (low == null || v < low) low = v; }
    if (tile.mode === "sum") { setValue(tile.v, n ? fmt(sum, 0) : "–"); tile.d.textContent = n ? "in range · worst second " + fmt(peak, 0) : "no data in range"; continue; }
    const dg = tile.mode === "int" ? 0 : undefined;
    setValue(tile.v, last ? fmt(tile.get(last), dg) : "–", tile.unit);
    tile.d.textContent = n ? (tile.mode === "low" ? "low " + fmt(low) : "peak " + fmt(peak, dg)) + " · avg " + fmt(sum / n) : "no data in range";
  }
  if (last) {
    const th = THERMAL[Math.max(0, Math.min(3, last.thermal || 0))];
    stateTile.v.textContent = ""; const mark = el("span", null, th[0] + " "); mark.style.color = "var(--" + th[2] + ")"; mark.style.fontSize = "14px";
    stateTile.v.append(mark, document.createTextNode(th[1]));
    const bits = ["thermal"]; if (last.battery >= 0) bits.push("battery " + Math.round(last.battery * 100) + "%" + (last.charging ? " charging" : ""));
    if (last.lowPower) bits.push("low power mode"); if (last.mem.warnings) bits.push(last.mem.warnings + " memory warning" + (last.mem.warnings > 1 ? "s" : ""));
    stateTile.d.textContent = bits.join(" · ");
  } else { stateTile.v.textContent = "–"; stateTile.d.textContent = "thermal, battery, low power"; }
}

// ---- events and the table view
function updateEvents() {
  const body = $("events").tBodies[0]; body.textContent = "";
  $("events").hidden = !S.events.length; $("noEvents").hidden = !!S.events.length;
  for (const e of S.events.slice(-60).reverse()) { const tr = el("tr"); tr.append(el("td", "n", clock(e.t)), el("td", null, e.name), el("td", null, e.detail)); body.append(tr); }
}
const COLS = [["Time", s => clock(s.t)], ["Footprint MB", s => fmt(s.mem.footprintMB)], ["Resident MB", s => fmt(s.mem.residentMB)], ["CPU %", s => fmt(s.cpu.process)],
  ["Main %", s => fmt(s.cpu.main)], ["Threads", s => s.cpu.threads], ["fps", s => fmt(s.frames.fps)], ["Hitch ms/s", s => fmt(s.frames.hitchMsPerS)],
  ["Longest ms", s => fmt(s.frames.longestMs)], ["Dropped", s => s.frames.dropped], ["Stalls 50/250", s => s.frames.stall50 + " / " + s.frames.stall250]];
function updateRows() {
  const table = $("rows"); if (!table.closest("details").open) return;
  if (!table.tHead.rows.length) { const tr = el("tr"); COLS.forEach(c => tr.append(el("th", null, c[0]))); tr.append(el("th", null, "Named")); table.tHead.append(tr); }
  const body = table.tBodies[0]; body.textContent = "";
  for (const s of S.samples.slice(-30).reverse()) {
    const tr = el("tr"); COLS.forEach(c => tr.append(el("td", "n", String(c[1](s)))));
    const named = Object.entries(Object.assign({}, s.gauges, s.counts)).map(([k, v]) => k + " " + fmt(v)).join(", ");
    tr.append(el("td", null, named)); body.append(tr);
  }
}
$("rows").closest("details").addEventListener("toggle", updateRows);

// ---- data
let held = {};
function absorb(rows) {
  for (const s of rows) {
    if (s.gauges) for (const n in s.gauges) { ensureNamed("gauge", n); held[n] = s.gauges[n]; }
    if (s.counts) for (const n in s.counts) ensureNamed("count", n);
    s._g = Object.assign({}, held);
    if (s.events) for (const e of s.events) S.events.push(e);
    if (s.events) S.events.sort((a, b) => a.t - b.t);
    S.samples.push(s);
  }
  // samples can arrive late and out of order after the phone was unreachable
  if (rows.length > 1 || (S.samples.length > 1 && S.samples[S.samples.length - 1].t < S.samples[S.samples.length - 2].t)) S.samples.sort((a, b) => a.t - b.t);
  if (S.samples.length > 7200) S.samples.splice(0, S.samples.length - 7200);
  if (S.events.length > 500) S.events.splice(0, S.events.length - 500);
}
function reset() { S.samples = []; S.events = []; S.next = 0; held = {}; }
function describe() {
  const d = S.device || {}, parts = [];
  if (d.model) parts.push(d.model); if (d.os) parts.push(d.os);
  if (d.bundle) parts.push(d.bundle + (d.version ? " " + d.version : "") + (d.build ? " (" + d.build + ")" : ""));
  if (d.tag) parts.push("tag " + d.tag); if (d.commit) parts.push(d.commit.slice(0, 9)); if (d.session) parts.push("session " + d.session);
  $("device").textContent = parts.join(" · ");
  const ago = S.lastRt ? S.serverNow - S.lastRt + (Date.now() / 1000 + S.clientSkew - S.serverNow) : null;
  const dot = $("dot"), text = $("statusText");
  if (!S.ok) { dot.style.color = "var(--critical)"; dot.textContent = "■"; text.textContent = "Collector not answering"; }
  else if (ago == null) { dot.style.color = "var(--ink2)"; dot.textContent = "○"; text.textContent = "Waiting for the phone"; }
  else if (ago < 5) { dot.style.color = "var(--good)"; dot.textContent = "●"; text.textContent = S.paused ? "Receiving (view paused)" : "Receiving"; }
  else { dot.style.color = "var(--warning)"; dot.textContent = "▲"; text.textContent = "No data for " + (ago < 120 ? Math.round(ago) + " s" : Math.round(ago / 60) + " min") + " (app in the background, switch off, or the Mac out of reach)"; }
  $("empty").hidden = !(S.ok && !S.samples.length);
}
async function poll() {
  try {
    const r = await fetch("/samples?since=" + S.next, { cache: "no-store" }); const d = await r.json();
    if (S.epoch !== null && d.epoch !== S.epoch) reset();
    const fresh = S.epoch === null || d.epoch !== S.epoch; S.epoch = d.epoch;
    if (fresh && S.next !== 0) { S.next = 0; setTimeout(poll, 50); return; }
    S.ok = true; S.serverNow = d.now; S.clientSkew = d.now - Date.now() / 1000; S.lastRt = d.lastRt; S.device = d.device; S.next = d.next;
    if (d.samples.length) { absorb(d.samples); const last = d.samples[d.samples.length - 1]; S.skew = last.t - last.rt; updateEvents(); }
  } catch (e) { S.ok = false; }
  describe();
  if (!S.paused) { updateTiles(); updateRows(); drawAll(); if (S.hoverChart) showTipAgain(); }
  setTimeout(poll, 1000);
}
function showTipAgain() { const tip = $("tip"); if (tip.style.display === "block") { const r = tip.getBoundingClientRect(); showTip(S.hoverChart, r.left - 14, r.bottom + 10); } }

// ---- controls
$("ranges").addEventListener("click", e => { const b = e.target.closest("button"); if (!b) return;
  S.range = Number(b.dataset.r); for (const o of $("ranges").children) o.setAttribute("aria-pressed", o === b ? "true" : "false"); updateTiles(); drawAll(); });
$("pause").addEventListener("click", () => { S.paused = !S.paused; S.pausedAt = nowT(); $("pause").textContent = S.paused ? "Resume" : "Pause"; $("pause").setAttribute("aria-pressed", String(S.paused)); describe(); updateTiles(); drawAll(); });
$("clear").addEventListener("click", async () => { try { await fetch("/clear", { method: "POST" }); } catch (e) {} reset(); updateEvents(); updateTiles(); drawAll(); });
$("phoneURL").textContent = "http://THIS-MAC:" + (location.port || "17350") + "/phone";

// ---- benchmark: a thin front for ~/.cmux/chat-bench/chat-bench
const B = { scenarios: {}, busy: false, timer: 0 };
function describeScenario() { const s = B.scenarios[$("scenario").value];
  $("benchDesc").textContent = s && s.description ? s.description + (s.seconds ? " About " + (s.seconds >= 120 ? Math.round(s.seconds / 60) + " min." : s.seconds + " s.") : "") : ""; }
async function loadBench() {
  const sel = $("scenario"), state = $("benchState");
  try {
    const d = await (await fetch("/bench/scenarios")).json(); sel.textContent = "";
    if (!d.installed) { sel.append(el("option", null, "No scenarios")); state.textContent = "bench tool not installed (" + (d.tool || "~/.cmux/chat-bench/chat-bench") + ")"; return; }
    const list = d.scenarios || [];
    for (const s of list) { const name = typeof s === "string" ? s : s.name; if (!name) continue; const o = el("option", null, typeof s === "string" || !s.title ? name : s.title + " (" + name + ")"); o.value = name; sel.append(o); if (typeof s !== "string") B.scenarios[name] = s; }
    if (!sel.options.length) { sel.append(el("option", null, "No scenarios")); state.textContent = d.message || "The bench tool lists no scenarios."; return; }
    sel.disabled = false; state.textContent = ""; describeScenario(); benchStatus();
  } catch (e) { state.textContent = "Could not load scenarios."; }
}
async function benchStatus() {
  clearTimeout(B.timer);
  try { const d = await (await fetch("/bench/status", { cache: "no-store" })).json(); const last = d.last, tool = d.tool || {};
    B.busy = !!(last && last.running);
    let text = "";
    if (last) text = last.scenario === "stop" ? (last.running ? "Stopping" : (last.exit === 0 ? "Stopped" : "Stop failed, exit code " + last.exit))
      : (last.running ? "Starting " + last.scenario : (last.exit === 0 ? last.scenario + " started" : last.scenario + " did not start, exit code " + last.exit));
    $("benchState").textContent = text;
    $("benchOut").hidden = !(last && last.output); $("benchOut").textContent = last ? last.output || "" : "";
    let up = "";
    if (tool.app_running === false) up = "The Mac app the bench tool drives is not running, so no scenario can start.";
    else if (tool.active) { const chats = tool.chats || [];
      up = "Up now: " + tool.scenario + ", " + chats.length + " chat" + (chats.length === 1 ? "" : "s") + ", " + (tool.driver_running ? Math.round(tool.elapsed) + " s of about " + tool.seconds + " s" : "finished; its chats stay open until Stop or the next Run") + ".";
      const c = chats[0]; if (c && tool.driver_running) up += " " + [c.step, c.history_target ? "history " + c.history_turns + "/" + c.history_target : "", c.turns != null ? "turns " + c.turns : "", c.pending_permissions ? "waiting for a permission answer on the phone" : ""].filter(Boolean).join(", ") + ".";
      if ((tool.errors || []).length) up += " Errors: " + tool.errors.join("; "); }
    else up = tool.say === "nothing running" ? "Nothing is up." : (tool.say || "");
    $("benchUp").textContent = up;
    const ready = !$("scenario").disabled && !B.busy;
    $("run").disabled = !ready; $("stop").disabled = !ready || !tool.active;
    $("run").textContent = tool.active && ready ? "Run (replaces " + tool.scenario + ")" : "Run";
    if (B.busy || tool.driver_running) B.timer = setTimeout(benchStatus, B.busy ? 1500 : 4000);
  } catch (e) {}
}
async function benchPost(path, body) {
  $("run").disabled = true; $("stop").disabled = true;
  try { const r = await fetch(path, { method: "POST", headers: { "Content-Type": "application/json" }, body: JSON.stringify(body || {}) });
    const d = await r.json(); if (!r.ok) { await benchStatus(); $("benchState").textContent = d.message || "The request was refused."; return; } }
  catch (e) { await benchStatus(); $("benchState").textContent = "The dashboard server did not answer."; return; }
  benchStatus();
}
$("scenario").addEventListener("change", describeScenario);
$("run").addEventListener("click", () => benchPost("/bench/run", { scenario: $("scenario").value }));
$("stop").addEventListener("click", () => benchPost("/bench/stop"));
loadBench(); poll();
</script>
</body></html>
"""


def main():
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("--port", type=int, default=17350)
    parser.add_argument("--bind", default="0.0.0.0")
    parser.add_argument("--dir", default=os.path.expanduser("~/.cmux/perf-dashboard"))
    args = parser.parse_args()
    Handler.store = Store(args.dir)
    Handler.bench = Bench()
    Handler.port = args.port
    try:
        server = ThreadingHTTPServer((args.bind, args.port), Handler)
    except OSError as error:
        sys.exit(f"perf-dashboard: cannot listen on {args.bind}:{args.port}: {error}")
    server.daemon_threads = True
    print(f"perf-dashboard: http://127.0.0.1:{args.port}/  (samples in {args.dir})", flush=True)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    main()
