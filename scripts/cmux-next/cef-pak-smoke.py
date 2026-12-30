#!/usr/bin/env python3
# guard-inputs: scripts/cmux-next/cef-pak-smoke.py
"""Deterministic local-127.0.0.1 real-CEF pak-drop smoke gate for cmux-next.

Exercises a built cmux-next.app against local 127.0.0.1 fixtures and kept internal
chrome:// pages to catch missing native CEF resources (e.g. #90404 / #90653 where
dropping IDR_WEB_DISTILLER_TRIGGERING_JS caused Chromium 159 to SIGTRAP crash-loop
1-3s after page load via ReadAnythingOmniboxController::DebounceCheckSuggestion):

  - /article.html       Long <article> HTML page (triggers ReadAnythingOmniboxController ->
                        IDR_WEB_DISTILLER_TRIGGERING_JS and distiller/readability heuristics)
  - /product.html       <script type="application/ld+json"> Product page (triggers
                        ShoppingService -> IDR_QUERY_SHOPPING_META_JS)
  - chrome://settings/  Kept internal WebUI page
  - chrome://downloads/ Kept internal WebUI page
  - chrome://extensions/ Kept internal WebUI page
  - chrome://version/   Kept internal WebUI page

After each page finishes loading, the smoke waits >= 5 seconds (past Chromium's 1-3s
debounce timers), verifies the app and renderer are alive, terminates cleanly, and
asserts:
  - 0 crash signals (SIGTRAP, SIGSEGV, SIGABRT, SIGBUS, SIGILL, SIGFPE, SIGSYS)
  - 0 FATAL / Check-failed lines in cef.log (and cef.previous.log / app.log)
  - 0 new DiagnosticReports (.ips / .crash) for the app or its CEF helpers
  - clean exit on shutdown

Usage:
  cef-pak-smoke.py --app-bundle /path/to/cmux.app [--pak-only] [--cef-header FILE] [--tag TAG] [--out DIR] [--json FILE] [--dwell-seconds 5.0]
  cef-pak-smoke.py --app /path/to/cmux.app [--tag TAG] [--out DIR] [--json FILE] [--dwell-seconds 5.0]
  cef-pak-smoke.py --check-log /path/to/cef.log [...]
  cef-pak-smoke.py --list-matrix
  cef-pak-smoke.py --serve-only

Exit codes:
  0   all checks passed
  1   smoke failure (crash signal, FATAL log line, crash report, load error, unclean exit)
  2   CLI / usage error
  69  cannot-run (non-macOS host or missing app binary)
"""
from __future__ import annotations

import argparse
import glob
import http.server
import importlib.util
import json
import mmap
import os
import plistlib
import re
import shutil
import signal
import socket
import struct
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path
from typing import Any, Callable, Iterable, Sequence

import http.server as _hs; _hs.HTTPServer.server_bind = lambda s: (_hs.socketserver.TCPServer.server_bind(s), setattr(s, "server_name", str(s.server_address[0])), setattr(s, "server_port", s.server_address[1])) and None  # no reverse DNS on bind, a macOS Local Network ask: tests/test_python_http_server_no_lookup.py

MIN_DWELL_SECONDS = 5.0
DEFAULT_DWELL_SECONDS = 5.0
DEFAULT_LOAD_TIMEOUT_MS = 20000
DEFAULT_LAUNCH_TIMEOUT_S = 90.0
DEFAULT_SHUTDOWN_TIMEOUT_S = 20.0

EXIT_OK = 0
EXIT_FAIL = 1
EXIT_USAGE = 2
EXIT_CANNOT_RUN = 69

# Crash signals that must fail the smoke immediately (includes SIGTRAP/SIGSEGV/SIGABRT).
CRASH_SIGNALS: dict[int, str] = {}
for _sig_name in ("SIGILL", "SIGTRAP", "SIGABRT", "SIGFPE", "SIGBUS", "SIGSEGV", "SIGSYS"):
    _sig_val = getattr(signal, _sig_name, None)
    if _sig_val is not None:
        CRASH_SIGNALS[int(_sig_val)] = _sig_name

FATAL_LOG_PATTERNS: tuple[tuple[str, re.Pattern[str]], ...] = (
    ("fatal", re.compile(r"(?::FATAL:|\]\s*FATAL\b|\bFATAL:)")),
    ("check_failed", re.compile(r"\bCheck failed:")),
    ("missing_bitmap", re.compile(r"Unable to load bitmap image with id\b")),
    ("v8_coderange_oom", re.compile(r"Failed to reserve virtual memory for CodeRange")),
    ("crash_signal", re.compile(r"(?:Received signal (?:4|5|6|8|10|11|12)\b|\b(?:SIGTRAP|SIGSEGV|SIGABRT|SIGBUS)\b)")),
)

SMOKE_PAGES: tuple[dict[str, str], ...] = (
    {
        "name": "article",
        "kind": "http",
        "path": "/article.html",
        "title_prefix": "Readability Article Smoke",
        "purpose": "Long <article> HTML triggering ReadAnythingOmniboxController -> IDR_WEB_DISTILLER_TRIGGERING_JS",
    },
    {
        "name": "product-jsonld",
        "kind": "http",
        "path": "/product.html",
        "title_prefix": "Product JSON-LD Smoke",
        "purpose": "Schema.org Product JSON-LD triggering ShoppingService -> IDR_QUERY_SHOPPING_META_JS",
    },
    {
        "name": "chrome-settings",
        "kind": "internal",
        "url": "chrome://settings/",
        "purpose": "Kept internal WebUI: Settings",
    },
    {
        "name": "chrome-downloads",
        "kind": "internal",
        "url": "chrome://downloads/",
        "purpose": "Kept internal WebUI: Downloads",
    },
    {
        "name": "chrome-extensions",
        "kind": "internal",
        "url": "chrome://extensions/",
        "purpose": "Kept internal WebUI: Extensions",
    },
    {
        "name": "chrome-version",
        "kind": "internal",
        "url": "chrome://version/",
        "purpose": "Kept internal WebUI: Version",
    },
)

SMOKE_CASE_NAMES: frozenset[str] = frozenset(page["name"] for page in SMOKE_PAGES)


def build_article_html() -> bytes:
    """Deterministic long <article> HTML page (>3,000 chars of prose) to trigger
    Chromium's ReadAnythingOmniboxController / DOM distiller triggering heuristics."""
    paragraphs = [
        (
            "Modern embedded browser runtimes rely on packed GRIT resource bundles "
            "that combine WebUI pages, localization tables, native JavaScript helpers, "
            "and compact classification models into a single binary archive. When "
            "packaging strips unused browser surfaces to keep download sizes small, "
            "native C++ services running on background debounce timers can still query "
            "ResourceBundle::LoadDataResourceString for helper scripts seconds after a "
            "document finishes loading."
        ),
        (
            "Readability and reader-mode detection heuristics evaluate article length, "
            "paragraph density, heading hierarchy, and semantic HTML landmarks such as "
            "main and article elements. After a brief debounce window of one to three "
            "seconds following navigation completion, the omnibox controller schedules "
            "a suggestion check that initializes the distiller service and asserts that "
            "its bundled triggering script is non-empty."
        ),
        (
            "If a build-time pak trimmer removes a resource that native C++ code loads "
            "behind a runtime CHECK, synthetic unit tests operating on tiny mock pak "
            "files will not observe the failure. Only launching the real Chromium "
            "Embedded Framework against representative documents and waiting past the "
            "debounce window reliably catches missing native resources before they "
            "reach nightly channels."
        ),
        (
            "Deterministic local loopback fixtures eliminate external network flakiness "
            "while providing consistent DOM structure, typography, and metadata across "
            "every continuous integration run. By combining long-form editorial prose, "
            "structured commerce markup, and kept internal chrome pages in one smoke "
            "matrix, regressions fail closed within seconds."
        ),
    ]
    sections = []
    for idx in range(3):
        body = "".join(f"<p>{p} (Section {idx + 1}, paragraph {j + 1}.)</p>" for j, p in enumerate(paragraphs))
        sections.append(
            f"<section><h2>Section {idx + 1}: Architecture and Verification Notes</h2>{body}</section>"
        )
    html = (
        "<!doctype html>\n"
        "<html lang=\"en\">\n"
        "<head>\n"
        "  <meta charset=\"utf-8\">\n"
        "  <meta name=\"author\" content=\"cmux CEF Smoke Harness\">\n"
        "  <meta name=\"description\" content=\"Deterministic long-form article fixture for CEF pak-drop smoke testing.\">\n"
        "  <title>Readability Article Smoke — CEF Pak-Drop Gate</title>\n"
        "</head>\n"
        "<body>\n"
        "  <header><nav><a href=\"/article.html\">Article</a> | <a href=\"/product.html\">Product</a></nav></header>\n"
        "  <main>\n"
        "    <article>\n"
        "      <header>\n"
        "        <h1>Deterministic Readability Article for Real-CEF Pak-Drop Verification</h1>\n"
        "        <p class=\"byline\">By cmux CI Smoke Harness &middot; <time datetime=\"2026-12-29\">December 29, 2026</time></p>\n"
        "      </header>\n"
        + "".join(sections)
        + "    </article>\n"
        "  </main>\n"
        "</body>\n"
        "</html>\n"
    )
    return html.encode("utf-8")


def build_product_jsonld_html() -> bytes:
    """Deterministic Product page with schema.org JSON-LD + OpenGraph product meta tags
    to trigger Chromium's ShoppingService (IDR_QUERY_SHOPPING_META_JS)."""
    product_ld = {
        "@context": "https://schema.org",
        "@type": "Product",
        "name": "cmux Deterministic Smoke Mechanical Keyboard",
        "description": "Local loopback fixture product used to exercise Chromium ShoppingService metadata extraction.",
        "sku": "CMUX-SMOKE-KB-001",
        "gtin13": "0012345678905",
        "brand": {
            "@type": "Brand",
            "name": "cmux Test Hardware",
        },
        "offers": {
            "@type": "Offer",
            "url": "http://127.0.0.1/product.html",
            "priceCurrency": "USD",
            "price": "149.99",
            "availability": "https://schema.org/InStock",
            "itemCondition": "https://schema.org/NewCondition",
        },
        "aggregateRating": {
            "@type": "AggregateRating",
            "ratingValue": "4.9",
            "reviewCount": "128",
        },
    }
    ld_json = json.dumps(product_ld, indent=2)
    html = (
        "<!doctype html>\n"
        "<html lang=\"en\">\n"
        "<head>\n"
        "  <meta charset=\"utf-8\">\n"
        "  <title>Product JSON-LD Smoke — $149.99</title>\n"
        "  <meta property=\"og:type\" content=\"product\">\n"
        "  <meta property=\"og:title\" content=\"cmux Deterministic Smoke Mechanical Keyboard\">\n"
        "  <meta property=\"product:price:amount\" content=\"149.99\">\n"
        "  <meta property=\"product:price:currency\" content=\"USD\">\n"
        "  <script type=\"application/ld+json\">\n"
        f"{ld_json}\n"
        "  </script>\n"
        "</head>\n"
        "<body>\n"
        "  <main itemscope itemtype=\"https://schema.org/Product\">\n"
        "    <h1 itemprop=\"name\">cmux Deterministic Smoke Mechanical Keyboard</h1>\n"
        "    <div itemprop=\"offers\" itemscope itemtype=\"https://schema.org/Offer\">\n"
        "      <span itemprop=\"priceCurrency\" content=\"USD\">$</span>"
        "<span itemprop=\"price\" content=\"149.99\">149.99</span>\n"
        "      <link itemprop=\"availability\" href=\"https://schema.org/InStock\">\n"
        "      <span>In Stock</span>\n"
        "    </div>\n"
        "    <p itemprop=\"description\">Deterministic commerce fixture for real-CEF pak-drop smoke verification.</p>\n"
        "    <button type=\"button\" id=\"add-to-cart\">Add to Cart</button>\n"
        "  </main>\n"
        "</body>\n"
        "</html>\n"
    )
    return html.encode("utf-8")


def build_fixture_routes() -> dict[str, tuple[str, bytes]]:
    return {
        "/article.html": ("text/html; charset=utf-8", build_article_html()),
        "/product.html": ("text/html; charset=utf-8", build_product_jsonld_html()),
        "/healthz": ("text/plain; charset=utf-8", b"ok\n"),
    }


class FixtureServer:
    """Loopback-only (127.0.0.1:0) deterministic HTTP server for CEF pak smoke fixtures."""

    def __init__(self, routes: dict[str, tuple[str, bytes]] | None = None) -> None:
        self.routes = dict(routes) if routes is not None else build_fixture_routes()
        self.requests: list[str] = []
        self._lock = threading.Lock()
        self._httpd: http.server.ThreadingHTTPServer | None = None
        self._thread: threading.Thread | None = None

    @property
    def base_url(self) -> str:
        if self._httpd is None:
            raise RuntimeError("FixtureServer has not been started")
        host, port = self._httpd.server_address[:2]
        return f"http://{host}:{port}"

    def start(self) -> str:
        owner = self

        class _Handler(http.server.BaseHTTPRequestHandler):
            def do_GET(self) -> None:  # noqa: N802
                req_path = self.path.split("?", 1)[0]
                with owner._lock:
                    owner.requests.append(req_path)
                entry = owner.routes.get(req_path)
                if entry is None:
                    body = b"not found\n"
                    self.send_response(404)
                    self.send_header("Content-Type", "text/plain; charset=utf-8")
                else:
                    content_type, body = entry
                    self.send_response(200)
                    self.send_header("Content-Type", content_type)
                self.send_header("Cache-Control", "no-store")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

            def log_message(self, format: str, *args: Any) -> None:  # noqa: A002
                pass

        self._httpd = http.server.ThreadingHTTPServer(("127.0.0.1", 0), _Handler)
        self._thread = threading.Thread(target=self._httpd.serve_forever, name="cef-pak-smoke-http", daemon=True)
        self._thread.start()
        return self.base_url

    def stop(self) -> None:
        if self._httpd is not None:
            self._httpd.shutdown()
            self._httpd.server_close()
            self._httpd = None
        if self._thread is not None:
            self._thread.join(timeout=5.0)
            self._thread = None

    def __enter__(self) -> "FixtureServer":
        self.start()
        return self

    def __exit__(self, *args: Any) -> None:
        self.stop()


def analyze_log_text(text: str, source: str = "cef.log") -> dict[str, Any]:
    """Scan a log body for FATAL / CHECK / crash-signal lines."""
    hits: list[dict[str, Any]] = []
    for lineno, raw_line in enumerate(text.splitlines(), 1):
        for kind, pattern in FATAL_LOG_PATTERNS:
            if pattern.search(raw_line):
                hits.append({
                    "source": source,
                    "line": lineno,
                    "kind": kind,
                    "text": raw_line[:400],
                })
                break
    return {
        "source": source,
        "fatal_count": len(hits),
        "fatal_lines": hits,
        "ok": len(hits) == 0,
    }


def analyze_log_files(paths: Iterable[Path | str], since_mtime: float | None = None) -> dict[str, Any]:
    """Analyze one or more log files (skipping stale files older than `since_mtime` if given)."""
    scanned: list[str] = []
    all_hits: list[dict[str, Any]] = []
    seen: set[str] = set()
    for raw in paths:
        p = Path(raw)
        key = str(p.resolve()) if p.exists() else str(p)
        if key in seen or not p.is_file():
            continue
        seen.add(key)
        try:
            if since_mtime is not None and p.stat().st_mtime < since_mtime:
                continue
            text = p.read_text(encoding="utf-8", errors="replace")
        except OSError:
            continue
        scanned.append(str(p))
        result = analyze_log_text(text, source=str(p))
        all_hits.extend(result["fatal_lines"])
    return {
        "scanned_files": scanned,
        "fatal_count": len(all_hits),
        "fatal_lines": all_hits,
        "ok": len(all_hits) == 0,
    }


def classify_exit_code(returncode: int | None, expected_termination: bool = False) -> dict[str, Any]:
    """Classify a process exit code for crash signals and clean exit."""
    if returncode is None:
        return {
            "returncode": None,
            "alive": True,
            "crashed": False,
            "signal": None,
            "clean": True,
            "reason": "process running",
        }
    if returncode == 0:
        return {
            "returncode": 0,
            "alive": False,
            "crashed": False,
            "signal": None,
            "clean": True,
            "reason": "clean exit (0)",
        }
    if returncode < 0:
        sig = -returncode
        sig_name = CRASH_SIGNALS.get(sig)
        if sig_name is not None:
            return {
                "returncode": returncode,
                "alive": False,
                "crashed": True,
                "signal": sig_name,
                "clean": False,
                "reason": f"terminated by crash signal {sig_name} ({sig})",
            }
        if expected_termination and sig == int(signal.SIGTERM):
            return {
                "returncode": returncode,
                "alive": False,
                "crashed": False,
                "signal": "SIGTERM",
                "clean": True,
                "reason": "clean shutdown on expected SIGTERM",
            }
        try:
            other_name = signal.Signals(sig).name
        except ValueError:
            other_name = f"SIG{sig}"
        return {
            "returncode": returncode,
            "alive": False,
            "crashed": not expected_termination,
            "signal": other_name,
            "clean": False,
            "reason": f"terminated by unexpected signal {other_name} ({sig})",
        }
    # Shell-style 128 + signal exit code
    if returncode > 128:
        sig = returncode - 128
        sig_name = CRASH_SIGNALS.get(sig)
        if sig_name is not None:
            return {
                "returncode": returncode,
                "alive": False,
                "crashed": True,
                "signal": sig_name,
                "clean": False,
                "reason": f"exited {returncode} (crash signal {sig_name})",
            }
    return {
        "returncode": returncode,
        "alive": False,
        "crashed": False,
        "signal": None,
        "clean": False,
        "reason": f"non-zero exit ({returncode})",
    }


def find_new_crash_reports(
    directory: Path | str,
    executable_prefixes: Sequence[str],
    since_epoch: float,
) -> list[str]:
    """Return paths of .ips / .crash files created since `since_epoch` matching executable_prefixes."""
    root = Path(directory)
    if not root.is_dir():
        return []
    prefixes = tuple(p.lower() for p in executable_prefixes if p)
    found: list[str] = []
    for entry in sorted(root.iterdir()):
        if entry.suffix.lower() not in (".ips", ".crash") or not entry.is_file():
            continue
        lower = entry.name.lower()
        if prefixes and not any(lower.startswith(pref) for pref in prefixes):
            continue
        try:
            if entry.stat().st_mtime >= since_epoch:
                found.append(str(entry))
        except OSError:
            continue
    return found


def resolve_app_metadata(app_path: Path | str) -> dict[str, Any]:
    """Read CFBundleIdentifier, executable path, and bundled CLI path from a .app bundle."""
    app = Path(app_path).resolve()
    plist_path = app / "Contents" / "Info.plist"
    if not plist_path.is_file():
        raise FileNotFoundError(f"missing Info.plist in {app}")
    with plist_path.open("rb") as f:
        info = plistlib.load(f)
    bundle_id = str(info.get("CFBundleIdentifier") or "").strip()
    executable_name = str(info.get("CFBundleExecutable") or "").strip()
    if not executable_name:
        macos_dir = app / "Contents" / "MacOS"
        candidates = [p.name for p in sorted(macos_dir.iterdir()) if p.is_file() and not p.name.endswith(".dylib")]
        executable_name = candidates[0] if candidates else ""
    binary = app / "Contents" / "MacOS" / executable_name
    if not executable_name or not binary.is_file():
        raise FileNotFoundError(f"missing app executable in {app}/Contents/MacOS")
    cli = app / "Contents" / "Resources" / "bin" / "cmux"
    return {
        "app": str(app),
        "bundle_id": bundle_id,
        "executable_name": executable_name,
        "binary": str(binary),
        "cli": str(cli) if cli.is_file() else None,
    }


def resolve_cef_log_paths(home_dir: Path | str, bundle_id: str | None = None) -> list[Path]:
    """Locate cef.log and cef.previous.log under a home directory's Application Support tree."""
    base = Path(home_dir) / "Library" / "Application Support"
    paths: list[Path] = []
    if bundle_id:
        for name in ("cef.log", "cef.previous.log"):
            paths.append(base / bundle_id / "Chromium" / name)
    for pattern in ("*/Chromium/cef.log", "*/Chromium/cef.previous.log"):
        for match in sorted(glob.glob(str(base / pattern))):
            p = Path(match)
            if p not in paths:
                paths.append(p)
    return paths


def resolve_matrix_urls(base_url: str) -> list[dict[str, str]]:
    """Expand SMOKE_PAGES with the live 127.0.0.1 base_url."""
    resolved = []
    for page in SMOKE_PAGES:
        item = dict(page)
        if item["kind"] == "http":
            item["url"] = base_url.rstrip("/") + item["path"]
        resolved.append(item)
    return resolved


def _rpc_call(sock_path: str, method: str, params: dict[str, Any] | None = None, timeout: float = 30.0) -> dict[str, Any]:
    conn = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    conn.settimeout(timeout)
    try:
        conn.connect(sock_path)
        payload = json.dumps({"id": 1, "method": method, "params": params or {}}) + "\n"
        conn.sendall(payload.encode("utf-8"))
        buf = b""
        while not buf.endswith(b"\n"):
            chunk = conn.recv(1 << 20)
            if not chunk:
                break
            buf += chunk
        reply = json.loads(buf.decode("utf-8", errors="replace"))
        if reply.get("ok"):
            result = reply.get("result")
            return result if isinstance(result, dict) else {"value": result}
        return {"error": reply.get("error")}
    except (OSError, ValueError) as error:
        return {"error": str(error)}
    finally:
        conn.close()


def _wait_until(
    predicate: Callable[[], Any],
    timeout_s: float,
    poll_s: float = 0.25,
    sleep_fn: Callable[[float], None] = time.sleep,
    monotonic_fn: Callable[[], float] = time.monotonic,
) -> Any:
    deadline = monotonic_fn() + timeout_s
    while monotonic_fn() < deadline:
        value = predicate()
        if value:
            return value
        sleep_fn(poll_s)  # sleep-ok: bounded poll waiting for app startup / page readiness
    return None


def _dwell_with_liveness_check(
    proc_poll: Callable[[], int | None],
    dwell_seconds: float,
    poll_interval: float = 0.25,
    sleep_fn: Callable[[float], None] = time.sleep,
    monotonic_fn: Callable[[], float] = time.monotonic,
) -> int | None:
    """Wait `dwell_seconds` after page load while continuously polling process liveness.
    Returns process returncode immediately if the app exits during the debounce window, else None."""
    deadline = monotonic_fn() + dwell_seconds
    while True:
        rc = proc_poll()
        if rc is not None:
            return rc
        remaining = deadline - monotonic_fn()
        if remaining <= 0:
            return proc_poll()
        sleep_fn(min(poll_interval, remaining))  # sleep-ok: post-load debounce dwell (>= 5s) past Chromium 1-3s timers


def run_live_smoke(
    app_path: str,
    tag: str = "cefpaksmoke",
    out_dir: str | None = None,
    dwell_seconds: float = DEFAULT_DWELL_SECONDS,
    launch_timeout: float = DEFAULT_LAUNCH_TIMEOUT_S,
    shutdown_timeout: float = DEFAULT_SHUTDOWN_TIMEOUT_S,
    diagnostic_reports_dir: str | None = None,
    popen_fn: Callable[..., Any] = subprocess.Popen,
    rpc_fn: Callable[[str, str, dict[str, Any] | None], dict[str, Any]] | None = None,
    cli_fn: Callable[[list[str], dict[str, str], float], tuple[int, str]] | None = None,
    sleep_fn: Callable[[float], None] = time.sleep,
    monotonic_fn: Callable[[], float] = time.monotonic,
    platform_name: str | None = None,
) -> tuple[int, dict[str, Any]]:
    """Run the full real-CEF page-matrix smoke against a built macOS cmux-next .app."""
    plat = platform_name if platform_name is not None else sys.platform
    if plat != "darwin":
        return EXIT_CANNOT_RUN, {
            "ok": False,
            "verdict": "cannot-run",
            "reason": f"real-CEF live smoke requires macOS (darwin), got {plat}",
        }
    if dwell_seconds < MIN_DWELL_SECONDS:
        return EXIT_USAGE, {
            "ok": False,
            "verdict": "usage-error",
            "reason": f"dwell_seconds must be >= {MIN_DWELL_SECONDS} (got {dwell_seconds})",
        }
    try:
        meta = resolve_app_metadata(app_path)
    except FileNotFoundError as exc:
        return EXIT_CANNOT_RUN, {
            "ok": False,
            "verdict": "cannot-run",
            "reason": str(exc),
        }

    out_path = Path(out_dir).resolve() if out_dir else Path(tempfile.mkdtemp(prefix=f"cef-pak-smoke-{tag}-"))
    out_path.mkdir(parents=True, exist_ok=True)
    scratch = Path(tempfile.mkdtemp(prefix=f"cef-pak-smoke-home-{tag}-"))
    sock_path = str(scratch / f"cmux-smoke-{tag}.sock")
    (scratch / "ghostty").write_text("", encoding="utf-8")
    config_file = scratch / "cmux.json"
    config_file.write_text("{}\n", encoding="utf-8")
    app_log_path = out_path / f"app-{tag}.log"

    rpc_impl = rpc_fn or (lambda s, m, p=None: _rpc_call(s, m, p))

    def _default_cli(args: list[str], env: dict[str, str], timeout_s: float) -> tuple[int, str]:
        if not meta["cli"]:
            return 127, "missing bundled cmux CLI"
        try:
            done = subprocess.run([meta["cli"], *args], env=env, capture_output=True, text=True, timeout=timeout_s)
            return done.returncode, (done.stdout + done.stderr).strip()
        except subprocess.TimeoutExpired:
            return 124, "timeout"

    cli_impl = cli_fn or _default_cli

    cli_env = {
        "HOME": str(scratch),
        "PATH": "/usr/bin:/bin",
        "TMPDIR": os.environ.get("TMPDIR", "/tmp"),
        "CMUX_SOCKET_PATH": sock_path,
        "CMUX_QUIET": "1",
        "CMUX_TAG": tag,
        "CMUX_BUNDLE_ID": meta["bundle_id"] or f"com.cmuxterm.app.debug.{tag}",
    }
    if meta["cli"]:
        cli_env["CMUX_BUNDLED_CLI_PATH"] = meta["cli"]

    app_env = {
        "HOME": str(scratch),
        "USER": os.environ.get("USER", ""),
        "TMPDIR": os.environ.get("TMPDIR", "/tmp"),
        "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
        "CMUX_SOCKET_PATH": sock_path,
        "CMUX_TAG": tag,
        "CMUX_NEXT_NO_ACTIVATE": "1",
        "CMUX_NEXT_SOCKET_MODE": "automation",
        "CMUX_NEXT_TEST_WINDOW_SCREEN": "last",
        "CMUX_NEXT_CONFIG_FILE": str(config_file),
        "CMUX_NEXT_GHOSTTY_CONFIG": str(scratch / "ghostty"),
        "CMUX_NEXT_TEST_WINDOW_FRAME": "40,40,1400,900",
        "CMUX_NEXT_CEF_MOCK_KEYCHAIN": "1",
    }

    report: dict[str, Any] = {
        "tag": tag,
        "app": meta["app"],
        "bundle_id": meta["bundle_id"],
        "dwell_seconds": dwell_seconds,
        "pages": [],
        "checks": {},
        "ok": False,
    }

    started_wall = time.time() - 1.0
    diag_dir = (
        Path(diagnostic_reports_dir)
        if diagnostic_reports_dir is not None
        else Path.home() / "Library" / "Logs" / "DiagnosticReports"
    )
    app_log_file = app_log_path.open("w", encoding="utf-8")
    proc: Any = None
    crashed_early: dict[str, Any] | None = None
    shutdown_exit: dict[str, Any] | None = None
    pages_all_ok = True

    try:
        with FixtureServer() as server:
            report["base_url"] = server.base_url
            matrix = resolve_matrix_urls(server.base_url)
            proc = popen_fn(
                [meta["binary"]],
                env=app_env,
                stdout=app_log_file,
                stderr=app_log_file,
                stdin=subprocess.DEVNULL,
            )

            ready = _wait_until(
                lambda: (
                    proc.poll() is not None
                    or bool((rpc_impl(sock_path, "debug.windows", {}) or {}).get("windows"))
                ),
                timeout_s=launch_timeout,
                sleep_fn=sleep_fn,
                monotonic_fn=monotonic_fn,
            )
            if proc.poll() is not None:
                crashed_early = classify_exit_code(proc.poll(), expected_termination=False)
                pages_all_ok = False
            elif not ready:
                report["launch_error"] = f"app did not expose debug.windows within {launch_timeout}s"
                pages_all_ok = False
            else:
                # Ensure a terminal/browser workspace exists before opening Chromium tab.
                rpc_impl(sock_path, "action.run", {
                    "action": "newTab",
                    "args": {"name": "cef-pak-smoke"},
                    "focus": True,
                    "origin": "script",
                })
                first_url = matrix[0]["url"]
                if meta["cli"] or cli_fn is not None:
                    cli_impl(["browser", "open", first_url], cli_env, 45.0)
                else:
                    rpc_impl(sock_path, "action.run", {
                        "action": "openBrowser.chromium",
                        "args": {"url": first_url},
                        "focus": True,
                        "origin": "script",
                    })

                for idx, item in enumerate(matrix):
                    page_row: dict[str, Any] = {
                        "name": item["name"],
                        "url": item["url"],
                        "kind": item["kind"],
                        "dwell_seconds": dwell_seconds,
                    }
                    if idx > 0:
                        if meta["cli"] or cli_fn is not None:
                            nav_rc, nav_out = cli_impl(["browser", "page", "navigate", item["url"]], cli_env, 30.0)
                            page_row["navigate_rc"] = nav_rc
                            page_row["navigate_out"] = nav_out[:300]
                        else:
                            page_row["navigate_rpc"] = rpc_impl(sock_path, "browser.page.navigate", {"url": item["url"]})

                    if meta["cli"] or cli_fn is not None:
                        wait_rc, wait_out = cli_impl(
                            ["browser", "page", "wait", "--load-state", "complete",
                             "--timeout-ms", str(DEFAULT_LOAD_TIMEOUT_MS)],
                            cli_env,
                            45.0,
                        )
                        page_row["load_wait_rc"] = wait_rc
                        page_row["load_wait_out"] = wait_out[:300]

                    early_rc = _dwell_with_liveness_check(
                        proc.poll,
                        dwell_seconds=dwell_seconds,
                        sleep_fn=sleep_fn,
                        monotonic_fn=monotonic_fn,
                    )
                    if early_rc is not None:
                        crashed_early = classify_exit_code(early_rc, expected_termination=False)
                        page_row["process_exit"] = crashed_early
                        page_row["ok"] = False
                        report["pages"].append(page_row)
                        pages_all_ok = False
                        break

                    # Verify renderer is still responsive after the >= 5s debounce wait.
                    eval_res = rpc_impl(sock_path, "browser.page.eval", {"script": "document.readyState"})
                    eval_val = eval_res.get("value")
                    eval_ok = isinstance(eval_val, str) and eval_val in ("interactive", "complete")
                    if not eval_ok and (meta["cli"] or cli_fn is not None):
                        ev_rc, ev_out = cli_impl(["browser", "page", "eval", "document.readyState"], cli_env, 20.0)
                        eval_ok = ev_rc == 0 and any(tok in ev_out for tok in ("interactive", "complete"))
                        page_row["eval_cli"] = [ev_rc, ev_out[:200]]
                    else:
                        page_row["eval_rpc"] = eval_res
                    page_row["alive_after_dwell"] = proc.poll() is None
                    page_row["ok"] = bool(page_row["alive_after_dwell"] and eval_ok)
                    if not page_row["ok"]:
                        pages_all_ok = False
                    report["pages"].append(page_row)

            report["fixture_requests"] = list(server.requests)
    finally:
        if proc is not None:
            if proc.poll() is None:
                proc.terminate()
                try:
                    rc = proc.wait(timeout=shutdown_timeout)
                    shutdown_exit = classify_exit_code(rc, expected_termination=True)
                except subprocess.TimeoutExpired:
                    proc.kill()
                    rc = proc.wait(timeout=5.0)
                    shutdown_exit = {
                        "returncode": rc,
                        "alive": False,
                        "crashed": False,
                        "signal": "SIGKILL",
                        "clean": False,
                        "reason": f"app did not exit within {shutdown_timeout}s after SIGTERM; killed",
                    }
            elif crashed_early is None:
                shutdown_exit = classify_exit_code(proc.poll(), expected_termination=False)
        app_log_file.close()

    # Scan cef.log, cef.previous.log, and app.log for FATAL / CHECK / crash markers.
    cef_logs = resolve_cef_log_paths(scratch, meta["bundle_id"])
    # Also check real user home if the app ignored scratch HOME for Application Support.
    if not any(p.is_file() for p in cef_logs):
        cef_logs.extend(resolve_cef_log_paths(Path.home(), meta["bundle_id"]))
    log_analysis = analyze_log_files([*cef_logs, app_log_path], since_mtime=started_wall)
    report["log_analysis"] = log_analysis

    # Check macOS DiagnosticReports for new crash files written during the smoke.
    exec_name = meta["executable_name"]
    crash_reports = find_new_crash_reports(
        diag_dir,
        executable_prefixes=(exec_name, f"{exec_name} Helper"),
        since_epoch=started_wall,
    )
    report["crash_reports"] = crash_reports
    report["early_exit"] = crashed_early
    report["shutdown_exit"] = shutdown_exit

    no_crash_signals = (
        (crashed_early is None or not crashed_early["crashed"])
        and (shutdown_exit is None or not shutdown_exit["crashed"])
        and len(crash_reports) == 0
    )
    clean_exit = crashed_early is None and shutdown_exit is not None and bool(shutdown_exit["clean"])
    zero_fatal_logs = bool(log_analysis["ok"])

    report["checks"] = {
        "pages_loaded_and_survived_dwell": pages_all_ok and len(report["pages"]) == len(SMOKE_PAGES),
        "zero_crash_signals": no_crash_signals,
        "zero_fatal_cef_log_lines": zero_fatal_logs,
        "clean_exit": clean_exit,
    }
    report["ok"] = all(report["checks"].values())
    report["verdict"] = "pass" if report["ok"] else "fail"

    # Copy any cef.log into out_path for CI artifact inspection before removing scratch.
    for log_file in cef_logs:
        if log_file.is_file():
            try:
                shutil.copy2(log_file, out_path / log_file.name)
            except OSError:
                pass
    shutil.rmtree(scratch, ignore_errors=True)
    return (EXIT_OK if report["ok"] else EXIT_FAIL), report



_CEF_PAK_DROP_MOD: Any = None


def _load_cef_pak_drop() -> Any:
    """Load sibling cef-pak-drop.py as the single source of truth for KEEP_NATIVE_RESOURCES and pak parsing."""
    global _CEF_PAK_DROP_MOD
    if _CEF_PAK_DROP_MOD is not None:
        return _CEF_PAK_DROP_MOD
    script = Path(__file__).resolve().with_name("cef-pak-drop.py")
    if not script.is_file():
        raise FileNotFoundError(f"missing sibling {script}")
    spec = importlib.util.spec_from_file_location("cef_pak_drop_for_smoke", script)
    if spec is None or spec.loader is None:
        raise RuntimeError(f"cannot load {script}")
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    _CEF_PAK_DROP_MOD = mod
    return mod


def resolve_cef_bundle_paths(app_path: Path | str) -> dict[str, Any]:
    """Locate CEF framework, binary, resources.pak, sibling paks, and helper apps inside a .app bundle."""
    app = Path(app_path).resolve()
    frameworks = app / "Contents" / "Frameworks"
    framework = frameworks / "Chromium Embedded Framework.framework"
    version_root = framework / "Versions" / "A"
    base_root = version_root if version_root.is_dir() else framework

    resources_dir = base_root / "Resources"
    resources_pak = resources_dir / "resources.pak"
    if not resources_pak.is_file():
        fallback_pak = framework / "Resources" / "resources.pak"
        if fallback_pak.is_file():
            resources_pak = fallback_pak
            resources_dir = fallback_pak.parent

    framework_binary = base_root / "Chromium Embedded Framework"
    if not framework_binary.is_file():
        fallback_bin = framework / "Chromium Embedded Framework"
        if fallback_bin.is_file():
            framework_binary = fallback_bin

    sibling_paks: list[Path] = []
    if resources_dir.is_dir():
        sibling_paks = sorted(p for p in resources_dir.glob("*.pak") if p.is_file())

    helpers: list[str] = []
    if frameworks.is_dir():
        for entry in sorted(frameworks.iterdir()):
            if entry.is_dir() and entry.name.endswith(".app") and (
                " Helper" in entry.name or entry.name.endswith(" Chromium Host.app")
            ):
                helpers.append(entry.name)

    return {
        "app": str(app),
        "framework": str(framework),
        "framework_exists": framework.is_dir(),
        "framework_binary": str(framework_binary) if framework_binary.is_file() else None,
        "resources_dir": str(resources_dir) if resources_dir.is_dir() else None,
        "resources_pak": str(resources_pak) if resources_pak.is_file() else None,
        "paks": [str(p) for p in sibling_paks],
        "helpers": helpers,
    }


def scan_protected_native_resources_in_macho(
    macho_bytes: bytes | bytearray | memoryview | mmap.mmap,
    keep_patterns: Sequence[str] | None = None,
) -> dict[int, str]:
    """Fast scan of the CEF framework Mach-O GRIT name table for KEEP_NATIVE_RESOURCES IDs.

    Finds protected IDs directly from the framework binary without filtering against an existing
    resources.pak, so dropped protected IDs are still detected in post-trim .app bundles.
    """
    drop = _load_cef_pak_drop()
    patterns = tuple(keep_patterns) if keep_patterns is not None else tuple(drop.KEEP_NATIVE_RESOURCES)
    if not patterns:
        return {}
    macho = drop.macho_slice(macho_bytes)
    secs = drop.sections(macho)

    # First locate virtual addresses of NUL-terminated IDR_* strings matching keep_patterns in __cstring.
    protected_vaddrs: dict[int, str] = {}
    idr_re = re.compile(rb"(?:^|\x00)(IDR_[A-Z0-9_]+)\x00")
    with memoryview(macho) as macho_view:
        for _, name, addr, length, offset in secs:
            if name != "__cstring" or length <= 0:
                continue
            with macho_view[offset : offset + length] as blob:
                pos = 0
                while True:
                    m = idr_re.search(blob, pos)
                    if m is None:
                        break
                    label = m.group(1).decode("ascii", "replace")
                    if drop.is_protected_native_resource(label, patterns):
                        protected_vaddrs[addr + m.start(1)] = label
                    # Back up by 1 so the trailing NUL can start the next adjacent C-string.
                    pos = m.end(1)
        if not protected_vaddrs:
            return {}

        # Scan __DATA* __const / __data for 8-byte aligned {uint32_t id, uint32_t pad, uint64_t ptr}.
        # Match the low 32 bits of candidate pointer addresses at C speed, then validate alignment and full 64-bit layout.
        low32_patterns = sorted({struct.pack("<I", vaddr & 0xFFFFFFFF) for vaddr in protected_vaddrs})
        ptr_re = re.compile(b"|".join(re.escape(b) for b in low32_patterns))
        found: dict[int, str] = {}
        for segment, name, _, length, offset in secs:
            if not segment.startswith("__DATA") or name not in ("__const", "__data") or length < 16:
                continue
            with macho_view[offset : offset + length] as sec_view:
                for m in ptr_re.finditer(sec_view):
                    rel = m.start()
                    # Pointer sits at rel (must be >= 8 and 8-byte aligned relative to section start, with 8 bytes available).
                    if rel < 8 or (rel & 7) != 0 or rel + 8 > length:
                        continue
                    rid, pad, ptr = struct.unpack_from("<IIQ", sec_view, rel - 8)
                    if pad != 0 or (ptr >> 63) or not (1 <= rid <= 65535):
                        continue
                    label = protected_vaddrs.get(ptr & 0xFFFFFFFFF)
                    if label is not None:
                        found[int(rid)] = label
    return found


def verify_app_bundle_paks(
    app_path: Path | str,
    cef_header: Path | str | None = None,
    keep_patterns: Sequence[str] | None = None,
) -> dict[str, Any]:
    """Fast static verification that a built .app bundle's CEF paks retain all KEEP_NATIVE_RESOURCES."""
    started = time.monotonic()
    drop = _load_cef_pak_drop()
    patterns = tuple(keep_patterns) if keep_patterns is not None else tuple(drop.KEEP_NATIVE_RESOURCES)
    paths = resolve_cef_bundle_paths(app_path)

    report: dict[str, Any] = {
        "ok": False,
        "app": paths["app"],
        "framework": paths["framework"],
        "resources_pak": paths["resources_pak"],
        "paks_checked": [],
        "helpers": paths["helpers"],
        "drop_config_violations": [],
        "protected_expected_count": 0,
        "protected_present_count": 0,
        "missing_protected": [],
        "empty_protected": [],
        "error": None,
        "elapsed_seconds": 0.0,
    }

    def _finish(ok: bool, error: str | None = None) -> dict[str, Any]:
        report["ok"] = ok
        report["error"] = error
        report["elapsed_seconds"] = round(time.monotonic() - started, 3)
        return report

    violations = drop.validate_drop_config(keep_patterns=patterns)
    if violations:
        report["drop_config_violations"] = [{"name": n, "pattern": pat} for n, pat in violations]
        return _finish(False, f"NAMED_RESOURCE_DROPS overlaps KEEP_NATIVE_RESOURCES: {violations}")

    if not paths["resources_pak"]:
        return _finish(False, f"missing CEF resources.pak in {paths['framework']}")

    # Parse resources.pak (required) and sibling *.pak files (e.g., chrome_100_percent.pak).
    pak_entries_sizes: dict[int, int] = {}
    paks_to_parse: list[Path] = [Path(paths["resources_pak"])]
    for extra in paths["paks"]:
        ep = Path(extra)
        if ep != paks_to_parse[0]:
            paks_to_parse.append(ep)

    for pak_file in paks_to_parse:
        try:
            _, entries, aliases = drop.parse(pak_file.read_bytes())
        except (OSError, ValueError, struct.error) as exc:
            return _finish(False, f"failed to parse {pak_file.name}: {exc}")
        report["paks_checked"].append(pak_file.name)
        for rid, data in entries:
            prev = pak_entries_sizes.get(rid, 0)
            if len(data) >= prev:
                pak_entries_sizes[rid] = len(data)
        for alias_id, entry_idx in aliases:
            target_len = len(entries[entry_idx][1])
            prev = pak_entries_sizes.get(alias_id, 0)
            if target_len >= prev:
                pak_entries_sizes[alias_id] = target_len

    expected: dict[int, str] = {}
    if paths["framework_binary"]:
        try:
            with Path(paths["framework_binary"]).open("rb") as fw_fh:
                with mmap.mmap(fw_fh.fileno(), 0, access=mmap.ACCESS_READ) as fw_mm:
                    expected.update(scan_protected_native_resources_in_macho(fw_mm, keep_patterns=patterns))
        except (OSError, ValueError, struct.error) as exc:
            return _finish(False, f"failed to scan CEF framework binary: {exc}")

    if cef_header is not None:
        hdr_path = Path(cef_header)
        if not hdr_path.is_file():
            return _finish(False, f"missing cef header: {hdr_path}")
        expected.update(
            drop.protected_native_header_ids(
                hdr_path.read_text(encoding="utf-8", errors="replace"),
                keep_patterns=patterns,
            )
        )

    if not expected:
        return _finish(
            False,
            f"no KEEP_NATIVE_RESOURCES IDs discovered from framework binary ({paths['framework_binary']}) or --cef-header",
        )

    missing: list[dict[str, Any]] = []
    empty: list[dict[str, Any]] = []
    for rid, name in sorted(expected.items()):
        if rid not in pak_entries_sizes:
            missing.append({"id": rid, "name": name})
        elif pak_entries_sizes[rid] == 0:
            empty.append({"id": rid, "name": name})

    report["protected_expected_count"] = len(expected)
    report["protected_present_count"] = len(expected) - len(missing) - len(empty)
    report["missing_protected"] = missing
    report["empty_protected"] = empty

    if missing or empty:
        parts = []
        if missing:
            parts.append(f"{len(missing)} missing KEEP_NATIVE_RESOURCES")
        if empty:
            parts.append(f"{len(empty)} empty KEEP_NATIVE_RESOURCES")
        return _finish(False, "; ".join(parts))

    return _finish(True, None)


def run_app_bundle_canary(
    app_bundle: str,
    *,
    pak_only: bool = False,
    cef_header: str | None = None,
    tag: str = "cefpakcanary",
    out_dir: str | None = None,
    dwell_seconds: float = DEFAULT_DWELL_SECONDS,
    launch_timeout: float = DEFAULT_LAUNCH_TIMEOUT_S,
    shutdown_timeout: float = DEFAULT_SHUTDOWN_TIMEOUT_S,
    diagnostic_reports_dir: str | None = None,
    popen_fn: Callable[..., Any] = subprocess.Popen,
    rpc_fn: Callable[[str, str, dict[str, Any] | None], dict[str, Any]] | None = None,
    cli_fn: Callable[[list[str], dict[str, str], float], tuple[int, str]] | None = None,
    sleep_fn: Callable[[float], None] = time.sleep,
    monotonic_fn: Callable[[], float] = time.monotonic,
    platform_name: str | None = None,
) -> tuple[int, dict[str, Any]]:
    """Pre-publish Nightly canary: fast static KEEP_NATIVE_RESOURCES pak verification + live smoke."""
    pak_check = verify_app_bundle_paks(app_bundle, cef_header=cef_header)
    if not pak_check["ok"]:
        return EXIT_FAIL, {
            "mode": "app-bundle-pak-only" if pak_only else "app-bundle",
            "app": pak_check["app"],
            "pak_check": pak_check,
            "checks": {"keep_native_resources_present": False},
            "ok": False,
            "verdict": "fail",
            "reason": pak_check["error"] or "KEEP_NATIVE_RESOURCES pak verification failed",
        }

    if pak_only:
        return EXIT_OK, {
            "mode": "app-bundle-pak-only",
            "app": pak_check["app"],
            "pak_check": pak_check,
            "checks": {"keep_native_resources_present": True},
            "ok": True,
            "verdict": "pass",
        }

    code, report = run_live_smoke(
        app_path=app_bundle,
        tag=tag,
        out_dir=out_dir,
        dwell_seconds=dwell_seconds,
        launch_timeout=launch_timeout,
        shutdown_timeout=shutdown_timeout,
        diagnostic_reports_dir=diagnostic_reports_dir,
        popen_fn=popen_fn,
        rpc_fn=rpc_fn,
        cli_fn=cli_fn,
        sleep_fn=sleep_fn,
        monotonic_fn=monotonic_fn,
        platform_name=platform_name,
    )
    report["mode"] = "app-bundle"
    report["pak_check"] = pak_check
    checks = dict(report.get("checks") or {})
    checks["keep_native_resources_present"] = True
    report["checks"] = checks
    if code == EXIT_OK:
        report["ok"] = all(checks.values())
        report["verdict"] = "pass" if report["ok"] else "fail"
        code = EXIT_OK if report["ok"] else EXIT_FAIL
    return code, report


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description="Deterministic local-127.0.0.1 real-CEF pak-drop smoke gate.")
    parser.add_argument("--app", help="Path to built cmux-next .app bundle for live macOS smoke.")
    parser.add_argument(
        "--app-bundle",
        help="Pre-publish Nightly canary mode: verify KEEP_NATIVE_RESOURCES in the signed .app bundle's resources.pak, then run the live smoke matrix.",
    )
    parser.add_argument(
        "--pak-only",
        action="store_true",
        help="Fast static mode (with --app-bundle or --app): verify KEEP_NATIVE_RESOURCES in resources.pak and exit without launching the app.",
    )
    parser.add_argument(
        "--cef-header",
        help="Optional path to cef_pack_resources.h to supplement the CEF framework binary's GRIT resource table.",
    )
    parser.add_argument("--tag", default="cefpaksmoke", help="Isolation tag for socket/log filenames.")
    parser.add_argument("--out", help="Output directory for report.json and captured logs.")
    parser.add_argument("--json", dest="json_path", help="Optional path to write JSON report.")
    parser.add_argument(
        "--dwell-seconds",
        type=float,
        default=DEFAULT_DWELL_SECONDS,
        help=f"Post-load debounce wait per page in seconds (must be >= {MIN_DWELL_SECONDS}).",
    )
    parser.add_argument(
        "--check-log",
        nargs="+",
        metavar="LOG",
        help="Offline mode: scan one or more cef.log/app.log files for FATAL/crash lines and exit 0/1.",
    )
    parser.add_argument(
        "--list-matrix",
        action="store_true",
        help="Print the deterministic page matrix JSON and exit 0.",
    )
    parser.add_argument(
        "--serve-only",
        action="store_true",
        help="Start the deterministic 127.0.0.1 fixture server and serve until interrupted.",
    )
    return parser


def main(argv: Sequence[str] | None = None) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)

    if args.list_matrix:
        print(json.dumps({"min_dwell_seconds": MIN_DWELL_SECONDS, "pages": list(SMOKE_PAGES)}, indent=2))
        return EXIT_OK

    if args.check_log:
        result = analyze_log_files(args.check_log)
        print(json.dumps(result, indent=2))
        return EXIT_OK if result["ok"] else EXIT_FAIL

    if args.serve_only:
        with FixtureServer() as server:
            print(server.base_url, flush=True)
            try:
                while True:
                    time.sleep(1.0)  # sleep-ok: --serve-only interactive server loop until Ctrl-C
            except KeyboardInterrupt:
                return EXIT_OK

    bundle_path = args.app_bundle or args.app
    if not bundle_path:
        parser.error("one of --app-bundle, --app, --check-log, --list-matrix, or --serve-only is required")

    if not args.pak_only and args.dwell_seconds < MIN_DWELL_SECONDS:
        print(
            f"error: --dwell-seconds must be >= {MIN_DWELL_SECONDS} (got {args.dwell_seconds}) "
            "to wait past Chromium's 1-3s debounce timers",
            file=sys.stderr,
        )
        return EXIT_USAGE

    if args.app_bundle or args.pak_only:
        code, report = run_app_bundle_canary(
            app_bundle=bundle_path,
            pak_only=args.pak_only,
            cef_header=args.cef_header,
            tag=args.tag,
            out_dir=args.out,
            dwell_seconds=args.dwell_seconds,
        )
    else:
        code, report = run_live_smoke(
            app_path=args.app,
            tag=args.tag,
            out_dir=args.out,
            dwell_seconds=args.dwell_seconds,
        )
    if args.out:
        out_report = Path(args.out) / "report.json"
        out_report.parent.mkdir(parents=True, exist_ok=True)
        out_report.write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
    if args.json_path:
        jp = Path(args.json_path)
        jp.parent.mkdir(parents=True, exist_ok=True)
        jp.write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
    print(json.dumps(report, indent=2))
    return code


if __name__ == "__main__":
    sys.exit(main())
