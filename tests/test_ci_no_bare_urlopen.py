#!/usr/bin/env python3
"""No bare urlopen in scripts/ci: an HTTP call goes through scripts/ci/deadline_http.py.

urlopen(timeout=T) bounds each socket wait, not the call (Codex review of #40530), and running it on a
thread joined with a bound lets the abandoned call send its write after the caller timed out (Codex review
of #40574, F1 and F2). deadline_http.request() runs on the caller's thread against one deadline, so nothing
is sent after it and no answer past it succeeds. This file holds the detector for the class and the
transport's own tests.

LEGACY is the urlopen calls that were there when the detector came in, per file. Those scripts set a
per-wait timeout and act on no whole-call deadline; they move to deadline_http one by one, and the list
only shrinks: a file not listed, or a listed file with more calls than its count, fails; a listed file with
fewer calls fails too, until its count is lowered. (The 22 files added on 2026-11-26 came in while this
check ran in no required job; they are listed at their counts so the list can shrink from there.)

A GitHub API read also outlasts a passing refusal: GH_HTTP_READERS read api.github.com through
scripts/ci/gh_http.py (deadline_http.request, asked again on a 403 rate limit, 429, 5xx or a network error;
cmux run 45900200033's false red, cmuxterm-hq#30529). A file that names api.github.com and calls
deadline_http.request itself, beyond DIRECT_GITHUB's count, fails: call gh_http.request instead.
"""

from __future__ import annotations

import ast
import re
import socket
import sys
import tempfile
import threading
import time
import concurrent.futures
import math
import multiprocessing
import os
import unittest
import urllib.error
import urllib.request
from pathlib import Path

import http.server as _hs; _hs.HTTPServer.server_bind = lambda s: (_hs.socketserver.TCPServer.server_bind(s), setattr(s, "server_name", str(s.server_address[0])), setattr(s, "server_port", s.server_address[1])) and None  # no reverse DNS on bind (Local Network prompt): tools/test_python_http_server_no_lookup.py

ROOT = Path(__file__).resolve().parents[1]
CI = ROOT / "scripts" / "ci"
sys.path.insert(0, str(CI))

import deadline_http  # noqa: E402

# The one module allowed to open HTTP connections itself (it never calls urlopen either).
TRANSPORT = "deadline_http.py"
LEGACY = {}

# Scripts whose GitHub reads go through gh_http.request: a refusal that can change is asked again.
GH_HTTP_READERS = (
    "ci_health_report.py",
    "ci_pool_tokens.py",
    "ci_receipt.py",
    "cmux_machine_channel_head_built.py",
    "cmux_machine_channel_latency.py",
    "cmux_machine_channel_pr_head.py",
    "cmux_tui_artifacts_retry.py",
    "ios_simulator_inputs.py",
    "macos_matrix_gate.py",
    "manual_dispatch_guard.py",
    "media_app_cache.py",
    "nightly_interaction_latency.py",
    "nightly_next_hedge_verdict.py",
    "pr_red_checks_comment.py",
    "proof_record.py",
    "required_status_checks.py",
    "stop_if_publish_doomed.py",
    "tooling_reuse.py",
    "warm_model_refit.py",
)
# Files that name api.github.com and call deadline_http.request themselves (one try per read), per file, on
# 2026-11-26. Shrink-only like LEGACY: each moves to gh_http.request. ci_receipt.py's is the artifact
# redirect's read (a signed blob URL, not the API).
DIRECT_GITHUB = {
    "app_ffi_rescue.py": 1,
    # 3: the third is the controller rollup read (controller_status, cmux-infra#4369), not the GitHub API.
    "base_red_excuse.py": 3,
    "base_red_skip.py": 1,
    "cancel_superseded_pr_runs.py": 1,
    "ci_receipt.py": 1,
    "cmux_next_tree_notify.py": 2,
    # 1: its one GitHub call is a GraphQL POST, which gh_http.request never repeats (READS is GET and HEAD), so it
    # would add nothing; and ci.yml's delta step runs the selector from a copy beside deadline_http.py alone.
    "delta_since_green.py": 1,
    "dev_release_product_reuse.py": 1,
    "docs_only_paths.py": 1,
    "download-run-artifact.py": 1,
    "ffi_build_supersede.py": 1,
    "github_release_asset.py": 1,
    "head_fail_fast.py": 1,
    "head_tier.py": 2,
    "ios_gate_screen_diff.py": 1,
    "ios_macos_leg.py": 1,
    "nightly_next_signer_pick.py": 1,
    "pr_runner_pool.py": 3,
    # cmux-infra#9692's TEMPORARY copy of pr_runner_pool.py (gui/session/media routing until a gui-only mac label
    # exists): the same three reads. Drop it with the copy.
    "pr_runner_pool_legacy.py": 3,
    "shed_superseded_runs.py": 1,
    "stable_next_slack.py": 2,
}
GITHUB_API = ("api.github.com", "GITHUB_API_URL")


def deadline_http_calls(path: Path) -> list[int]:
    """The lines of PATH that call deadline_http.request (or an imported request from it)."""
    text = path.read_text(encoding="utf-8")
    if "deadline_http" not in text and text.isascii():
        return []
    tree = ast.parse(text, filename=str(path))
    return sorted(node.lineno for node in ast.walk(tree)
                  if isinstance(node, ast.Call) and isinstance(node.func, ast.Attribute)
                  and node.func.attr == "request" and isinstance(node.func.value, ast.Name)
                  and node.func.value.id == "deadline_http")


def urlopen_calls(path: Path) -> list[int]:
    """The lines of PATH that call urlopen (urllib.request.urlopen, an imported urlopen, any x.urlopen)."""
    text = path.read_text(encoding="utf-8")
    if "urlopen" not in text and text.isascii():
        return []
    tree = ast.parse(text, filename=str(path))
    lines = []
    for node in ast.walk(tree):
        if isinstance(node, ast.Call):
            func = node.func
            name = func.id if isinstance(func, ast.Name) else func.attr if isinstance(func, ast.Attribute) else None
            if name == "urlopen":
                lines.append(node.lineno)
    return sorted(lines)


class NoBareUrlopen(unittest.TestCase):
    def test_every_http_call_in_scripts_ci_goes_through_deadline_http(self):
        problems = []
        seen = set()
        for path in sorted(CI.rglob("*.py")):
            relative = path.relative_to(CI).as_posix()
            if relative == TRANSPORT:
                continue
            lines = urlopen_calls(path)
            if not lines:
                continue
            seen.add(relative)
            allowed = LEGACY.get(relative, 0)
            where = ", ".join(f"scripts/ci/{relative}:{line}" for line in lines)
            if len(lines) > allowed:
                problems.append(f"bare urlopen at {where}: call deadline_http.request() instead")
            elif len(lines) < allowed:
                problems.append(f"scripts/ci/{relative} has {len(lines)} urlopen calls, LEGACY says {allowed}: "
                                f"lower its count in tests/test_ci_no_bare_urlopen.py")
        for relative in sorted(set(LEGACY) - seen):
            problems.append(f"scripts/ci/{relative} has no urlopen call left: drop it from LEGACY")
        self.assertEqual(problems, [], "\n".join(problems))

    def test_github_readers_ask_again_through_gh_http(self):
        problems = []
        seen = set()
        for path in sorted(CI.rglob("*.py")):
            relative = path.relative_to(CI).as_posix()
            if relative in (TRANSPORT, "gh_http.py"):
                continue
            text = path.read_text(encoding="utf-8")
            if not any(name in text for name in GITHUB_API):
                continue
            lines = deadline_http_calls(path)
            if not lines:
                continue
            seen.add(relative)
            allowed = DIRECT_GITHUB.get(relative, 0)
            where = ", ".join(f"scripts/ci/{relative}:{line}" for line in lines)
            if len(lines) > allowed:
                problems.append(f"GitHub read at {where} is tried once: call gh_http.request() instead")
            elif len(lines) < allowed:
                problems.append(f"scripts/ci/{relative} has {len(lines)} deadline_http.request calls, DIRECT_GITHUB "
                                f"says {allowed}: lower its count in tests/test_ci_no_bare_urlopen.py")
        for relative in sorted(set(DIRECT_GITHUB) - seen):
            problems.append(f"scripts/ci/{relative} has no direct deadline_http.request left: drop it from "
                            f"DIRECT_GITHUB")
        for relative in GH_HTTP_READERS:
            text = (CI / relative).read_text(encoding="utf-8")
            if "import gh_http" not in text or "gh_http.request(" not in text:
                problems.append(f"scripts/ci/{relative} is a GH_HTTP_READER but does not call gh_http.request")
        self.assertEqual(problems, [], "\n".join(problems))

    def test_every_sparse_checkout_of_a_gh_http_reader_has_gh_http(self):
        # A sparse checkout that names a reader without gh_http.py and deadline_http.py fails on its import.
        problems = []
        for workflow in sorted((ROOT / ".github" / "workflows").glob("*.yml")):
            blocks = re.split(r"\n(?=\s*sparse-checkout:)", workflow.read_text(encoding="utf-8"))
            for block in blocks[1:]:
                listed = block.split("\n")[1:]
                names = []
                for line in listed:
                    entry = line.strip()
                    if not entry or entry.endswith(":") or " " in entry:
                        break
                    names.append(entry.lstrip("/"))
                for reader in GH_HTTP_READERS:
                    if f"scripts/ci/{reader}" in names:
                        for need in ("scripts/ci/gh_http.py", "scripts/ci/deadline_http.py"):
                            if need not in names:
                                problems.append(f"{workflow.name}: a sparse checkout of {reader} lacks {need}")
        self.assertEqual(problems, [], "\n".join(problems))

    def test_the_transport_itself_never_calls_urlopen(self):
        self.assertEqual(urlopen_calls(CI / TRANSPORT), [])

    def test_the_detector_sees_each_spelling(self):
        with tempfile.TemporaryDirectory() as directory:
            sample = Path(directory) / "sample.py"
            sample.write_text("import urllib.request\nfrom urllib.request import urlopen\n"
                              "urllib.request.urlopen('x')\nurlopen('y')\nopener=urllib.request.urlopen\n")
            self.assertEqual(urlopen_calls(sample), [3, 4])


class Server:
    """An HTTP server on 127.0.0.1 that answers each connection with ANSWER (bytes, or a callable of the
    request), a byte every GAP seconds (0: all at once), then holds the connection open HOLD seconds, and
    keeps the requests it received."""

    def __init__(self, answer, gap: float = 0, hold: float = 0):
        self.answer, self.gap, self.hold = answer, gap, hold
        self.requests: list[tuple[float, bytes]] = []
        self.done = threading.Event()
        self.listener = socket.socket()
        self.listener.bind(("127.0.0.1", 0))
        self.listener.listen()
        self.listener.settimeout(0.05)
        self.url = f"http://127.0.0.1:{self.listener.getsockname()[1]}"
        self.thread = threading.Thread(target=self.serve, daemon=True)
        self.thread.start()

    def serve(self) -> None:
        while not self.done.is_set():
            try:
                conn, _ = self.listener.accept()
            except OSError:
                continue
            threading.Thread(target=self.answer_one, args=(conn,), daemon=True).start()

    def answer_one(self, conn: socket.socket) -> None:
        with conn:
            try:
                conn.settimeout(1)
                data = self.read_request(conn)
                if not data:
                    return
                self.requests.append((time.monotonic(), data))
                answer = self.answer(data) if callable(self.answer) else self.answer
                if not self.gap:
                    conn.sendall(answer)
                    self.done.wait(self.hold)
                    return
                for byte in answer:
                    if self.done.wait(self.gap):
                        return
                    conn.sendall(bytes([byte]))
            except OSError:
                return

    @staticmethod
    def read_request(conn: socket.socket) -> bytes:
        """The whole request: its head, then the Content-Length body. http.client sends a POST's body in a send of
        its own, so one recv could stop at the head, and closing on the unread body sends a reset: the client then
        read ConnectionResetError, not the short answer a test sent (cmux run 48151281876)."""
        data = b""
        while b"\r\n\r\n" not in data:
            chunk = conn.recv(65536)
            if not chunk:
                return data
            data += chunk
        head, _, body = data.partition(b"\r\n\r\n")
        length = 0
        for line in head.split(b"\r\n")[1:]:
            name, _, value = line.partition(b":")
            if name.strip().lower() == b"content-length":
                length = int(value.strip() or 0)
        while len(body) < length:
            chunk = conn.recv(65536)
            if not chunk:
                break
            body += chunk
        return head + b"\r\n\r\n" + body

    def stop(self) -> None:
        self.done.set()
        self.thread.join(2)
        self.listener.close()


class Transport(unittest.TestCase):
    BOUND = 0.2
    OK = b'HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 12\r\n\r\n{"ok": true}'

    def serve(self, answer, gap: float = 0, hold: float = 0) -> Server:
        server = Server(answer, gap, hold)
        self.addCleanup(server.stop)
        return server

    def slow_lookup(self, seconds: float) -> None:
        real = socket.getaddrinfo

        def lookup(*args, **kwargs):
            time.sleep(seconds)  # sleep-ok: a simulated slow name lookup, what the deadline is tested against
            return real(*args, **kwargs)

        socket.getaddrinfo = lookup
        self.addCleanup(setattr, socket, "getaddrinfo", real)

    def test_a_fast_answer_returns_status_body_and_headers(self):
        server = self.serve(self.OK)
        status, body, headers = deadline_http.request(server.url + "/x", self.BOUND)
        self.assertEqual((status, body), (200, b'{"ok": true}'))
        self.assertEqual(headers["content-type"], "application/json")
        self.assertEqual(headers.get("Content-Type"), "application/json")  # any case

    def test_an_error_status_is_an_answer(self):
        server = self.serve(b"HTTP/1.1 403 Forbidden\r\nX-RateLimit-Remaining: 0\r\nContent-Length: 4\r\n\r\nnope")
        status, body, headers = deadline_http.request(server.url, self.BOUND)
        self.assertEqual((status, body, headers.get("x-ratelimit-remaining")), (403, b"nope", "0"))

    def test_raise_errors_raises_the_http_error_with_its_body_and_headers(self):
        server = self.serve(b"HTTP/1.1 429 Too Many\r\nRetry-After: 7\r\nContent-Length: 4\r\n\r\nslow")
        with self.assertRaises(urllib.error.HTTPError) as raised:
            deadline_http.request(server.url, self.BOUND, raise_errors=True)
        self.assertEqual(raised.exception.code, 429)
        self.assertEqual(raised.exception.headers.get("Retry-After"), "7")
        self.assertEqual(raised.exception.read(), b"slow")

    SHORT = b"HTTP/1.1 200 OK\r\nContent-Length: 50\r\n\r\n" + b"x" * 10

    def test_a_short_body_is_read_again_once(self):
        answers = iter([self.SHORT, self.OK])
        server = self.serve(lambda _request: next(answers))
        status, body, _ = deadline_http.request(server.url, 2)
        self.assertEqual((status, body, len(server.requests)), (200, b'{"ok": true}', 2))

    def test_a_short_body_twice_is_a_url_error_not_a_traceback(self):
        server = self.serve(self.SHORT)
        with self.assertRaises(deadline_http.BrokenAnswer) as raised:
            deadline_http.request(server.url, 2)
        self.assertIsInstance(raised.exception, urllib.error.URLError)
        self.assertIsInstance(raised.exception, OSError)
        self.assertEqual(len(server.requests), 2)

    def test_a_write_broken_off_is_not_sent_again(self):
        server = self.serve(self.SHORT)
        with self.assertRaises(deadline_http.BrokenAnswer):
            deadline_http.request(urllib.request.Request(server.url, data=b"{}", method="POST"), 2)
        self.assertEqual(len(server.requests), 1)

    def test_bounded_read_retries_a_truncated_body(self):
        answers = iter([self.SHORT, self.OK])
        server = self.serve(lambda _request: next(answers))
        status, body, _ = deadline_http.request(server.url, 2, max_bytes=64)
        self.assertEqual((status, body, len(server.requests)), (200, b'{"ok": true}', 2))

    def test_bounded_read_rejects_persistent_truncation(self):
        for answer in (self.SHORT, self.SHORT.replace(b"200 OK", b"502 Bad Gateway")):
            with self.subTest(answer=answer):
                server = self.serve(answer)
                with self.assertRaises(deadline_http.BrokenAnswer):
                    deadline_http.request(server.url, 2, max_bytes=64, raise_errors=True)
                self.assertEqual(len(server.requests), 2)

    def test_bounded_write_with_truncated_answer_is_not_repeated(self):
        server = self.serve(self.SHORT)
        request = urllib.request.Request(server.url, data=b"{}", method="POST")
        with self.assertRaises(deadline_http.BrokenAnswer):
            deadline_http.request(request, 2, max_bytes=64)
        self.assertEqual(len(server.requests), 1)

    def test_bounded_read_accepts_exact_cap_head_and_close_delimited_body(self):
        server = self.serve(self.OK)
        self.assertEqual(deadline_http.request(server.url, 2, max_bytes=12)[:2],
                         (200, b'{"ok": true}'))
        head = self.serve(b"HTTP/1.1 200 OK\r\nContent-Length: 50\r\n\r\n")
        self.assertEqual(deadline_http.request(urllib.request.Request(head.url, method="HEAD"),
                                               2, max_bytes=12)[:2], (200, b""))
        close = self.serve(b"HTTP/1.1 200 OK\r\nConnection: close\r\n\r\n{}")
        self.assertEqual(deadline_http.request(close.url, 2, max_bytes=12)[:2], (200, b"{}"))

    def test_trickled_headers_end_at_the_deadline(self):
        slow = b"HTTP/1.1 204 No Content\r\nX-Trickle: " + b"a" * 40 + b"\r\nContent-Length: 0\r\n\r\n"
        server = self.serve(slow, 0.03)
        started = time.monotonic()
        with self.assertRaises(deadline_http.RequestTimeout):
            deadline_http.request(server.url, self.BOUND)
        elapsed = time.monotonic() - started
        self.assertGreaterEqual(elapsed, self.BOUND * 0.9)
        self.assertLess(elapsed, self.BOUND + 0.3)

    def test_a_trickled_body_ends_at_the_deadline(self):
        slow = b"HTTP/1.1 200 OK\r\nContent-Length: 40\r\n\r\n" + b"b" * 40
        server = self.serve(slow[:-2], hold=2)  # the headers at once; the body's last bytes never come
        with self.assertRaises(deadline_http.RequestTimeout):
            deadline_http.request(server.url, self.BOUND)

    def test_a_lookup_past_the_deadline_sends_nothing(self):
        server = self.serve(self.OK)
        self.slow_lookup(1.5 * self.BOUND)
        request = urllib.request.Request(server.url, data=b"{}", method="POST")
        with self.assertRaises(deadline_http.RequestTimeout):
            deadline_http.request(request, self.BOUND)
        # Until the late lookup has returned: past it nothing is left that could send.
        for thread in threading.enumerate():
            if thread.name == "deadline-http-resolve":
                thread.join(10)
                self.assertFalse(thread.is_alive(), "the slow lookup never returned")
        self.assertEqual(server.requests, [])

    def test_one_deadline_shared_by_calls_counts_time_already_spent(self):
        server = self.serve(self.OK)
        # A clock moved past the bound, as if earlier calls had spent it all.
        now = [time.monotonic()]
        deadline = deadline_http.Deadline(self.BOUND, clock=lambda: now[0])
        now[0] += self.BOUND * 1.1
        with self.assertRaises(deadline_http.RequestTimeout):
            deadline_http.request(server.url, deadline=deadline)
        self.assertEqual(server.requests, [])

    def test_a_followed_redirect_drops_the_unredirected_token(self):
        target = self.serve(self.OK)
        origin = self.serve(f"HTTP/1.1 302 Found\r\nLocation: {target.url}/blob\r\nContent-Length: 0\r\n\r\n".encode())
        request = urllib.request.Request(origin.url + "/zip")
        request.add_unredirected_header("Authorization", "Bearer secret")
        status, body, _ = deadline_http.request(request, self.BOUND)
        self.assertEqual((status, body), (200, b'{"ok": true}'))
        self.assertIn(b"Bearer secret", origin.requests[0][1])
        self.assertNotIn(b"secret", target.requests[0][1])

    def test_a_redirect_not_followed_is_returned_with_its_location(self):
        origin = self.serve(b"HTTP/1.1 302 Found\r\nLocation: http://127.0.0.1:9/blob\r\nContent-Length: 0\r\n\r\n")
        status, _, headers = deadline_http.request(origin.url, self.BOUND, follow_redirects=False)
        self.assertEqual((status, headers["location"]), (302, "http://127.0.0.1:9/blob"))

    def test_a_body_over_the_cap_is_refused(self):
        server = self.serve(self.OK)
        with self.assertRaisesRegex(ValueError, "over 4 bytes"):
            deadline_http.request(server.url, self.BOUND, max_bytes=4)

    def test_a_slow_start_of_the_lookup_thread_counts_against_the_deadline(self):
        # The time left is read at the wait, not before the thread starts (Codex review of #40631, P2; the class of
        # #40574's F2): a start that takes most of the bound must not buy the lookup a fresh bound.
        server = self.serve(self.OK)
        self.slow_lookup(3 * self.BOUND)
        real_start = threading.Thread.start

        def start(thread):
            if thread.name == "deadline-http-resolve":
                time.sleep(0.8 * self.BOUND)  # sleep-ok: a simulated slow thread start, measured against the bound
            return real_start(thread)

        threading.Thread.start = start
        self.addCleanup(setattr, threading.Thread, "start", real_start)
        started = time.monotonic()
        with self.assertRaises(deadline_http.RequestTimeout):
            deadline_http.request(server.url, self.BOUND)
        self.assertLess(time.monotonic() - started, self.BOUND + 0.1)

    def test_a_stream_gives_status_and_headers_before_the_body(self):
        # The headers and the body's first bytes at once; the rest never comes.
        server = self.serve(b"HTTP/1.1 206 Partial Content\r\nContent-Range: bytes 0-39/90\r\n"
                            b"Content-Length: 40\r\n\r\n" + b"c" * 8, hold=2)
        with deadline_http.stream(server.url, self.BOUND) as answer:
            self.assertEqual((answer.status, answer.headers.get("content-range")), (206, "bytes 0-39/90"))
            self.assertEqual(answer.read(8), b"c" * 8)
            started = time.monotonic()
            with self.assertRaises(deadline_http.RequestTimeout):
                answer.read(1)
        self.assertLess(time.monotonic() - started, self.BOUND + 0.3)

    def test_a_trickled_stream_body_ends_at_the_deadline_mid_stream(self):
        # A byte every 10 ms, under the stall: only the whole-call deadline ends it, partway through the body.
        bound = 1.0
        server = self.serve(b"HTTP/1.1 200 OK\r\nContent-Length: 300\r\n\r\n" + b"d" * 300, gap=0.01)
        started = time.monotonic()
        received = 0
        with self.assertRaises(deadline_http.RequestTimeout) as raised:
            with deadline_http.stream(server.url, bound, stall=0.5) as answer:
                self.assertEqual(answer.status, 200)
                while answer.read(1):
                    received += 1
        elapsed = time.monotonic() - started
        self.assertNotIsInstance(raised.exception, deadline_http.Stalled)
        self.assertGreater(received, 0)
        self.assertLess(received, 300)
        self.assertGreaterEqual(elapsed, bound * 0.9)
        self.assertLess(elapsed, bound + 0.3)

    def test_a_stream_that_goes_silent_ends_at_its_stall(self):
        server = self.serve(b"HTTP/1.1 200 OK\r\nContent-Length: 40\r\n\r\n" + b"e" * 4, hold=3)
        with deadline_http.stream(server.url, 2.0, stall=self.BOUND) as answer:
            self.assertEqual(answer.read(4), b"e" * 4)
            started = time.monotonic()
            with self.assertRaises(deadline_http.Stalled):
                answer.read(1)
        self.assertLess(time.monotonic() - started, self.BOUND + 0.3)

    def test_stream_fixed_length_premature_eof_is_retryable(self):
        for first, second in ((2, 6), (3, 1)):
            with self.subTest(first=first, second=second):
                server = self.serve(b"HTTP/1.1 206 Partial Content\r\nContent-Length: 8\r\n\r\nabc")
                with deadline_http.stream(server.url, 2) as answer:
                    self.assertEqual(answer.read(first), b"abc"[:first])
                    with self.assertRaises(deadline_http.BrokenAnswer) as raised:
                        answer.read(second)
                    self.assertIsInstance(raised.exception, OSError)
                self.assertEqual(len(server.requests), 1)

    def test_stream_chunked_premature_eof_is_retryable_without_reissuing_the_request(self):
        for size in (5, -1):
            with self.subTest(size=size):
                server = self.serve(b"HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nabc")
                with deadline_http.stream(server.url, 2) as answer:
                    with self.assertRaises(deadline_http.BrokenAnswer):
                        answer.read(size)
                self.assertEqual(len(server.requests), 1)

    def test_stream_unbounded_truncated_fixed_length_is_retryable(self):
        server = self.serve(self.SHORT)
        with deadline_http.stream(server.url, 2) as answer:
            with self.assertRaises(deadline_http.BrokenAnswer):
                answer.read()
        self.assertEqual(len(server.requests), 1)

    def test_stream_normal_short_final_reads_and_zero_reads_still_work(self):
        for headers, body in (
            (b"Content-Length: 3\r\n", b"abc"),
            (b"Connection: close\r\n", b"abc"),
            (b"Transfer-Encoding: chunked\r\n", b"3\r\nabc\r\n0\r\n\r\n"),
        ):
            with self.subTest(headers=headers):
                server = self.serve(b"HTTP/1.1 200 OK\r\n" + headers + b"\r\n" + body)
                with deadline_http.stream(server.url, 2) as answer:
                    self.assertEqual(answer.read(0), b"")
                    self.assertEqual(answer.read(2), b"ab")
                    self.assertEqual(answer.read(4), b"c")
                    self.assertEqual(answer.read(1), b"")

    def test_a_headers_only_stream_closes_without_reading_the_body(self):
        # A probe of a big download: status and headers, then out, never waiting for the body.
        server = self.serve(b"HTTP/1.1 200 OK\r\nContent-Length: 999999\r\n\r\n" + b"f" * 4, hold=2)
        started = time.monotonic()
        with deadline_http.stream(server.url, 2.0) as answer:
            self.assertEqual((answer.status, answer.headers.get("Content-Length")), (200, "999999"))
        self.assertLess(time.monotonic() - started, 0.5)

    def test_a_stream_returns_a_redirect_not_followed_then_streams_its_location(self):
        # The release-asset shape: the token request answers with a redirect, the signed URL is streamed.
        target = self.serve(self.OK)
        origin = self.serve(f"HTTP/1.1 302 Found\r\nLocation: {target.url}/blob\r\nContent-Length: 0\r\n\r\n".encode())
        request = urllib.request.Request(origin.url + "/asset")
        request.add_unredirected_header("Authorization", "Bearer secret")
        with deadline_http.stream(request, self.BOUND, follow_redirects=False) as answer:
            self.assertEqual(answer.status, 302)
            location = answer.headers["location"]
        with deadline_http.stream(location, self.BOUND) as answer:
            self.assertEqual((answer.status, answer.read()), (200, b'{"ok": true}'))
        self.assertEqual(target.requests[0][1].count(b"secret"), 0)

    def test_a_stream_error_status_is_an_answer_or_with_raise_errors_an_http_error(self):
        server = self.serve(b"HTTP/1.1 503 Busy\r\nRetry-After: 3\r\nContent-Length: 4\r\n\r\nbusy")
        # Exercise both status modes without depending on subsecond loopback scheduling.
        status_timeout = 2.0
        with deadline_http.stream(server.url, status_timeout) as answer:
            self.assertEqual((answer.status, answer.headers.get("Retry-After"), answer.read()), (503, "3", b"busy"))
        with self.assertRaises(urllib.error.HTTPError) as raised:
            with deadline_http.stream(server.url, status_timeout, raise_errors=True):
                self.fail("an error status entered the block")
        self.assertEqual((raised.exception.code, raised.exception.headers.get("Retry-After")), (503, "3"))
        self.assertEqual(raised.exception.read(), b"busy")




class ConnectionPoolTests(unittest.TestCase):
    def _start_keepalive_server(self, *, close_after_first: bool = False):
        import http.server

        stats = {"accepts": 0, "requests": 0, "lock": threading.Lock()}

        class KeepAliveHTTPServer(http.server.ThreadingHTTPServer):
            def get_request(self):
                conn, addr = super().get_request()
                with stats["lock"]:
                    stats["accepts"] += 1
                return conn, addr

        class Handler(http.server.BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def log_message(self, fmt, *args):
                return

            def _respond(self, body: bytes, status: int = 200):
                with stats["lock"]:
                    stats["requests"] += 1
                    n = stats["requests"]
                self.send_response(status)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(body)))
                if close_after_first and n == 1:
                    self.send_header("Connection", "close")
                    self.close_connection = True
                self.end_headers()
                self.wfile.write(body)

            def do_GET(self):
                self._respond(b'{"ok":true}')

            def do_POST(self):
                clen = int(self.headers.get("Content-Length", "0"))
                if clen:
                    self.rfile.read(clen)
                self._respond(b'{"ok":true}')

        server = KeepAliveHTTPServer(("127.0.0.1", 0), Handler)
        thread = threading.Thread(target=server.serve_forever, kwargs={"poll_interval": 0.01}, daemon=True)
        thread.start()
        self.addCleanup(server.shutdown)
        self.addCleanup(server.server_close)
        return f"http://127.0.0.1:{server.server_address[1]}", stats

    def test_keepalive_pool_reuses_single_tcp_connection_across_requests(self):
        base, stats = self._start_keepalive_server()
        pool = deadline_http.ConnectionPool(max_per_host=4)
        self.addCleanup(pool.close)
        for i in range(10):
            req = urllib.request.Request(f"{base}/item/{i}", data=b'{"x":1}' if i % 2 else None,
                                         method="POST" if i % 2 else "GET")
            status, body, _ = pool.request(req, seconds=5.0, max_bytes=1024)
            self.assertEqual((status, body), (200, b'{"ok":true}'))
        self.assertEqual(stats["requests"], 10)
        self.assertEqual(stats["accepts"], 1, "10 sequential HTTP/1.1 requests must reuse 1 TCP socket")
        self.assertEqual(pool.stats(), {"opened": 1, "reused": 9})

    def test_keepalive_pool_recovers_transparently_when_server_drops_idle_socket(self):
        base, stats = self._start_keepalive_server()
        pool = deadline_http.ConnectionPool(max_per_host=4)
        self.addCleanup(pool.close)
        status, body, _ = pool.request(f"{base}/first", seconds=5.0)
        self.assertEqual((status, body), (200, b'{"ok":true}'))
        # Forcibly close the server-side/client-side idle socket to simulate idle peer drop.
        with pool._lock:
            for entries in pool._idle.values():
                for conn, _ in entries:
                    conn.sock.shutdown(socket.SHUT_RDWR)
        status, body, _ = pool.request(f"{base}/second", seconds=5.0)
        self.assertEqual((status, body), (200, b'{"ok":true}'))
        self.assertEqual(stats["requests"], 2)
        self.assertEqual(stats["accepts"], 2)

    def test_keepalive_pool_respects_connection_close_and_max_bytes_and_raise_errors(self):
        base, stats = self._start_keepalive_server(close_after_first=True)
        pool = deadline_http.ConnectionPool(max_per_host=4)
        self.addCleanup(pool.close)
        self.assertEqual(pool.request(f"{base}/a", seconds=5.0)[0], 200)
        self.assertEqual(pool.request(f"{base}/b", seconds=5.0)[0], 200)
        self.assertEqual(stats["accepts"], 2, "Connection: close must not be pooled")
        with self.assertRaises(deadline_http.AnswerTooLarge):
            pool.request(f"{base}/c", seconds=5.0, max_bytes=4)

    def test_keepalive_pool_stream_reuses_socket_and_supports_read1(self):
        base, stats = self._start_keepalive_server()
        pool = deadline_http.ConnectionPool(max_per_host=4)
        self.addCleanup(pool.close)
        for i in range(8):
            with pool.stream(f"{base}/s/{i}", seconds=5.0, stall=2.0) as resp:
                self.assertEqual(resp.status, 200)
                chunks = []
                while True:
                    piece = resp.read1(4) if i % 2 else resp.read(4)
                    if not piece:
                        break
                    chunks.append(piece)
                self.assertEqual(b"".join(chunks), b'{"ok":true}')
        self.assertEqual(stats["requests"], 8)
        self.assertEqual(stats["accepts"], 1, "8 drained streams must reuse 1 TCP socket")
        self.assertEqual(pool.stats(), {"opened": 1, "reused": 7})

    def test_keepalive_pool_stream_closes_unconsumed_socket_without_poisoning_pool(self):
        base, stats = self._start_keepalive_server()
        pool = deadline_http.ConnectionPool(max_per_host=4)
        self.addCleanup(pool.close)
        with pool.stream(f"{base}/partial", seconds=5.0) as resp:
            self.assertEqual(resp.read(2), b'{"')
        # Leaving unread bytes must close the socket rather than return a dirty stream to the pool.
        with pool.stream(f"{base}/clean", seconds=5.0) as resp:
            self.assertEqual(resp.read(), b'{"ok":true}')
        self.assertEqual(stats["accepts"], 2)
        self.assertEqual(pool.stats()["opened"], 2)

    def test_keepalive_pool_stream_recovers_from_dropped_idle_socket(self):
        base, stats = self._start_keepalive_server()
        pool = deadline_http.ConnectionPool(max_per_host=4)
        self.addCleanup(pool.close)
        with pool.stream(f"{base}/one", seconds=5.0) as resp:
            self.assertEqual(resp.read(), b'{"ok":true}')
        with pool._lock:
            for entries in pool._idle.values():
                for conn, _ in entries:
                    conn.sock.shutdown(socket.SHUT_RDWR)
        with pool.stream(f"{base}/two", seconds=5.0) as resp:
            self.assertEqual(resp.read(), b'{"ok":true}')
        self.assertEqual(stats["requests"], 2)
        self.assertEqual(stats["accepts"], 2)



    def test_keepalive_pool_honors_monkeypatched_urlopen_for_legacy_tests(self):
        import importlib.util
        import io
        from unittest import mock

        spec = importlib.util.spec_from_file_location("notify_indexnow_test", CI / "notify-indexnow.py")
        assert spec is not None and spec.loader is not None
        notify = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(notify)

        err_401 = urllib.error.HTTPError("https://example.test", 401, "Unauthorized", {}, io.BytesIO())
        with mock.patch.object(notify.urllib.request, "urlopen", side_effect=err_401) as patched:
            with self.assertRaises(urllib.error.HTTPError):
                notify.request("https://example.test")
        self.assertEqual(patched.call_count, 1)
        self.assertEqual(patched.call_args.kwargs["timeout"], 30)

        err_503 = urllib.error.HTTPError("https://example.test", 503, "Unavailable", {}, io.BytesIO())
        import types
        with mock.patch.object(notify.urllib.request, "urlopen", side_effect=err_503) as patched, \
                mock.patch.object(notify, "time", types.SimpleNamespace(sleep=lambda _: None)):
            with self.assertRaises(urllib.error.HTTPError):
                notify.request("https://example.test")
        self.assertEqual(patched.call_count, 3)
        self.assertEqual(patched.call_args.kwargs["timeout"], 30)

        pool = deadline_http.ConnectionPool(max_per_host=2)
        self.addCleanup(pool.close)

        class _FakeResp:
            status = 200
            headers = {"X-Test": "ok"}

            def read(self, n=-1):
                return b"mock-body" if n < 0 else b"mock-body"[:n]

            def close(self):
                pass

        with mock.patch.object(urllib.request, "urlopen", return_value=_FakeResp()) as patched:
            status, body, hdrs = pool.request("https://example.test/ok", seconds=7)
            self.assertEqual((status, body, hdrs.get("x-test")), (200, b"mock-body", "ok"))
            self.assertEqual(patched.call_args.kwargs["timeout"], 7)
            with pool.stream("https://example.test/stream", seconds=9) as answer:
                self.assertEqual(answer.status, 200)
                self.assertEqual(answer.read(), b"mock-body")
            self.assertEqual(patched.call_args.kwargs["timeout"], 9)


def _available_cpus() -> int:
    try:
        raw = Path("/sys/fs/cgroup/cpu.max").read_text(encoding="utf-8").strip().split()
        if len(raw) == 2 and raw[0] != "max":
            quota, period = int(raw[0]), int(raw[1])
            if quota > 0 and period > 0:
                return max(1, math.ceil(quota / period))
    except OSError:
        pass
    try:
        if hasattr(os, "sched_getaffinity"):
            return max(1, len(os.sched_getaffinity(0)))
    except OSError:
        pass
    return max(1, os.cpu_count() or 1)


def _run_one_case(item: tuple[str, str]):
    cls_name, method_name = item
    cls = globals()[cls_name]
    case = cls(method_name)
    result = unittest.TestResult()
    case.run(result)
    return (
        result.testsRun,
        [(str(t), err) for t, err in result.failures],
        [(str(t), err) for t, err in result.errors],
        len(result.skipped),
        len(result.expectedFailures),
        len(result.unexpectedSuccesses),
    )


def _maybe_run_parallel() -> None:
    if (
        len(sys.argv) != 1
        or os.environ.get("TEST_CI_NO_BARE_URLOPEN_SERIAL") == "1"
        or threading.active_count() != 1
        or multiprocessing.current_process().daemon
        or not hasattr(os, "fork")
    ):
        return
    loader = unittest.defaultTestLoader
    work: list[tuple[str, str]] = []
    for name, obj in list(globals().items()):
        if isinstance(obj, type) and issubclass(obj, unittest.TestCase) and obj is not unittest.TestCase:
            if obj.__module__ != __name__:
                continue
            for method in loader.getTestCaseNames(obj):
                work.append((name, method))
    workers = min(_available_cpus(), 8, len(work))
    if workers <= 1 or len(work) < 4:
        return
    started = time.monotonic()
    total_run = 0
    all_failures: list[tuple[str, str]] = []
    all_errors: list[tuple[str, str]] = []
    total_skipped = 0
    total_xfail = 0
    total_xpass = 0
    ctx = multiprocessing.get_context("fork")
    with concurrent.futures.ProcessPoolExecutor(max_workers=workers, mp_context=ctx) as pool:
        for ran, fails, errs, sk, xf, xp in pool.map(_run_one_case, work):
            total_run += ran
            all_failures.extend(fails)
            all_errors.extend(errs)
            total_skipped += sk
            total_xfail += xf
            total_xpass += xp
    elapsed = time.monotonic() - started
    out = sys.stderr
    for desc, err in sorted(all_errors, key=lambda kv: kv[0]):
        out.write("=" * 70 + "\n")
        out.write(f"ERROR: {desc}\n")
        out.write("-" * 70 + "\n")
        out.write(err + ("" if err.endswith("\n") else "\n"))
    for desc, err in sorted(all_failures, key=lambda kv: kv[0]):
        out.write("=" * 70 + "\n")
        out.write(f"FAIL: {desc}\n")
        out.write("-" * 70 + "\n")
        out.write(err + ("" if err.endswith("\n") else "\n"))
    out.write("-" * 70 + "\n")
    out.write(f"Ran {total_run} test{'' if total_run == 1 else 's'} in {elapsed:.3f}s\n\n")
    infos = []
    ok = not all_failures and not all_errors and not total_xpass
    if ok:
        out.write("OK")
    else:
        out.write("FAILED")
        if all_failures:
            infos.append(f"failures={len(all_failures)}")
        if all_errors:
            infos.append(f"errors={len(all_errors)}")
    if total_skipped:
        infos.append(f"skipped={total_skipped}")
    if total_xfail:
        infos.append(f"expected failures={total_xfail}")
    if total_xpass:
        infos.append(f"unexpected successes={total_xpass}")
    if infos:
        out.write(f" ({', '.join(infos)})")
    out.write("\n")
    out.flush()
    sys.exit(0 if ok else 1)


if __name__ == "__main__":
    _maybe_run_parallel()
    unittest.main()
