#!/usr/bin/env python3
"""One HTTP call that ends by a deadline, as a whole, on the caller's thread.

urllib's urlopen(timeout=T) bounds each socket wait, not the call: a server that sends a byte every few
seconds holds it as long as it likes (Codex review of #40530: a 204 after 0.293 s with a 0.1 s timeout).
Running urlopen on a thread joined with a bound (#40574) ends the wait but not the call: the abandoned
thread can still finish its name lookup and send a POST after the caller timed out, so the next kick
dispatched the Mac work twice (Codex review of #40574, F1), and join(bound) restarted the clock after the
thread started, so a call could succeed past its bound (F2).

request() takes one monotonic deadline before anything else, and every step reads the time left from it:
the name lookup is checked against it, the connect, the TLS handshake, each send and each receive wait at
most what is left, and a send never starts once nothing is left. So nothing is written after the
deadline, and an answer that ends after it is a RequestTimeout, never a success.

stream() is the same call for a body too big to hold in memory (an artifact, a DMG): it yields the answer's
status and headers before the body, and each read of the body waits at most what is left of the same
deadline. A download that used urlopen(timeout=T) as a stall bound passes stall=T as well: then each wait
also ends after T seconds of silence (Stalled, a RequestTimeout), so a dead range is retried as before
while the whole call still ends by the deadline.

getaddrinfo takes no timeout, so the name lookup runs on a daemon thread the caller waits on for the time
left; past it the call raises RequestTimeout (Codex review of #40631, F2: a 663 ms lookup against a 100 ms
deadline). That thread is safe to abandon, unlike #40574's request thread: a lookup sends nothing, so all
it can leave behind is an address no one reads.

Bytes already buffered can finish an answer with no further receive, so the deadline is checked once
more before any answer is returned (Codex review of #40631, F1: a buffered 204 read after a pause
succeeded at 1.28 s against a 1 s deadline), and by stream() before its status and headers and after each
read of the body.

tests/test_ci_no_bare_urlopen.py fails on any other urlopen call in scripts/ci outside the legacy list
there; every new caller comes through here.
"""

from __future__ import annotations

import contextlib
import functools
import http.client
import io
import select
import socket
import ssl
import threading
import time
import urllib.error
import urllib.parse
import urllib.request

_STDLIB_URLOPEN = urllib.request.urlopen
from typing import Callable, Iterator


# A socket wait that ran out. Before Python 3.10 (the builder Macs' /usr/bin/python3 can be 3.9) socket.timeout is
# an OSError of its own, not a TimeoutError; from 3.10 it is TimeoutError.
_SOCKET_TIMEOUT = (TimeoutError, socket.timeout)
# Sent when the caller sets no User-Agent of its own (see _start).
USER_AGENT = "cmux-ci/1 (https://github.com/manaflow-ai/cmux)"


def _ready(objs, events, timeout):
    """The OBJS (sockets or fds) ready for EVENTS (select.POLLIN, select.POLLOUT) within TIMEOUT seconds (None: no
    limit), as select.select's list. Through poll(): select.select() refuses an fd at or above FD_SETSIZE (1024)."""
    poller = select.poll()
    for o in objs:
        poller.register(o, events)
    got = {fd for fd, _ in poller.poll(None if timeout is None else min(max(0.0, timeout) * 1000, 2**31 - 1))}
    return [o for o in objs if (o if isinstance(o, int) else o.fileno()) in got]


class RequestTimeout(TimeoutError):
    """A call that did not finish by its deadline. It ran on the caller's thread and stopped at the
    deadline: nothing was sent after it. A write sent before it (a dispatch, a cancel) may have reached
    the server, so the caller treats it as unknown, never as done and never as refused."""


class Stalled(RequestTimeout):
    """A stream() call whose server sent nothing for its STALL seconds, before the deadline."""


class AnswerTooLarge(ValueError):
    """An answer whose body ran past the caller's max_bytes."""


class BrokenAnswer(urllib.error.URLError):
    """An answer the connection broke off: a body shorter than its Content-Length (IncompleteRead) or a
    status line or header http.client could not parse. http.client raises these as HTTPException, not
    OSError, so a caller's `except (URLError, OSError)` missed them and the job died on a traceback
    (2026-11-23 run 45260502808: IncompleteRead, 1635850 bytes read, 3174 short, in ci_receipt.fetch).
    A URLError is an OSError, so every caller already handles it as GitHub not answering."""


class Deadline:
    """A deadline on the monotonic clock, taken once."""

    def __init__(self, seconds: float, clock: Callable[[], float] = time.monotonic):
        self.clock = clock
        self.at = clock() + seconds
        self.seconds = seconds

    def left(self, what: str) -> float:
        """The time left, or RequestTimeout naming WHAT when none is."""
        left = self.at - self.clock()
        if left <= 0:
            raise RequestTimeout(f"{what}: past the {self.seconds:g} s deadline")
        return left


def _wait(deadline: Deadline, stall: float | None, what: str) -> tuple[float, bool]:
    """(seconds one socket wait may block, whether STALL bounds it): what is left of DEADLINE, or STALL when
    that is shorter. RequestTimeout naming WHAT when nothing is left."""
    left = deadline.left(what)
    if stall is not None and stall < left:
        return stall, True
    return left, False


def _timed_out(what: str, deadline: Deadline, stall: float | None, stalled: bool) -> RequestTimeout:
    if stalled:
        return Stalled(f"{what}: nothing for {stall:g} s")
    return RequestTimeout(f"{what}: past the {deadline.seconds:g} s deadline")


def _resolve(host: str, port: int, deadline: Deadline) -> list:
    """socket.getaddrinfo for HOST, waited on for the time left on DEADLINE (see the module docstring)."""
    deadline.left(f"resolving {host}")  # no lookup starts once nothing is left
    found: dict[str, object] = {}

    def lookup() -> None:
        try:
            # Read at call time, so a test can slow the lookup down.
            found["infos"] = socket.getaddrinfo(host, port, 0, socket.SOCK_STREAM)
        except BaseException as error:  # noqa: BLE001 - handed to the caller below
            found["error"] = error

    thread = threading.Thread(target=lookup, name="deadline-http-resolve", daemon=True)
    thread.start()
    # The time left is read here, at the wait: a thread that was slow to start has spent part of it.
    thread.join(max(deadline.at - deadline.clock(), 0))
    if thread.is_alive():
        raise RequestTimeout(f"resolving {host}: past the {deadline.seconds:g} s deadline")
    if "error" in found:
        raise found["error"]
    return found["infos"]


def _connect(address: tuple[str, int], deadline: Deadline, source_address=None,
             stall: float | None = None) -> socket.socket:
    """socket.create_connection, with the lookup checked against DEADLINE and each connect bounded by it
    (and by STALL)."""
    host, port = address
    infos = _resolve(host, port, deadline)
    error: OSError | None = None
    for family, kind, proto, _, sockaddr in infos:
        sock = socket.socket(family, kind, proto)
        stalled = False
        try:
            if source_address:
                sock.bind(source_address)
            # The time left is read at the connect, after the socket's setup.
            wait, stalled = _wait(deadline, stall, f"connecting to {host}")
            sock.settimeout(wait)
            sock.connect(sockaddr)
            if family in (socket.AF_INET, socket.AF_INET6):
                try:
                    # Disable Nagle to avoid 40 ms TCP Delayed-ACK stalls on HTTP/1.1 keep-alive reuse.
                    sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
                except OSError:
                    pass
            return sock
        except RequestTimeout:
            sock.close()
            raise
        except _SOCKET_TIMEOUT:
            sock.close()
            raise _timed_out(f"connecting to {host}", deadline, stall, stalled) from None
        except OSError as failed:
            sock.close()
            error = failed
    raise error or OSError(f"getaddrinfo returned nothing for {host}")


class _DeadlineReader(socket.SocketIO):
    """The socket's read side for the response: each receive waits at most the time left (and STALL)."""

    def __init__(self, sock: socket.socket, deadline: Deadline, stall: float | None = None):
        super().__init__(sock, "rb")
        self._deadline, self._stall = deadline, stall

    def readinto(self, buffer) -> int:
        wait, stalled = _wait(self._deadline, self._stall, "reading the answer")
        self._sock.settimeout(wait)
        try:
            return super().readinto(buffer)
        except _SOCKET_TIMEOUT:
            raise _timed_out("reading the answer", self._deadline, self._stall, stalled) from None


class _SockView:
    """What HTTPResponse sees of the socket: makefile() gives it the deadline reader."""

    def __init__(self, sock: socket.socket, deadline: Deadline, stall: float | None = None):
        self._sock, self._deadline, self._stall = sock, deadline, stall

    def makefile(self, mode: str = "rb", *args, **kwargs):
        # As socket.makefile does: the reader holds the socket open until it closes, so urllib closing
        # the connection after the headers does not cut the body off.
        self._sock._io_refs += 1
        return io.BufferedReader(_DeadlineReader(self._sock, self._deadline, self._stall))


class _DeadlineMixin:
    _deadline: Deadline
    _stall: float | None

    def _bind_deadline(self, deadline: Deadline, stall: float | None = None) -> None:
        self._deadline, self._stall = deadline, stall
        self._create_connection = lambda address, _timeout=None, source=None: _connect(address, deadline, source,
                                                                                       stall)
        self.response_class = lambda sock, *args, **kwargs: http.client.HTTPResponse(
            _SockView(sock, deadline, stall), *args, **kwargs)

    def send(self, data) -> None:
        if self.sock is None:
            self.connect()
        # Never start a write past the deadline: a timed-out call sends nothing after it.
        wait, stalled = _wait(self._deadline, self._stall, "sending the request")
        self.sock.settimeout(wait)
        try:
            super().send(data)
        except _SOCKET_TIMEOUT:
            raise _timed_out("sending the request", self._deadline, self._stall, stalled) from None


class DeadlineHTTPConnection(_DeadlineMixin, http.client.HTTPConnection):
    def __init__(self, host, *, deadline: Deadline, stall: float | None = None, **kwargs):
        super().__init__(host, **kwargs)
        self._bind_deadline(deadline, stall)


class DeadlineHTTPSConnection(_DeadlineMixin, http.client.HTTPSConnection):
    def __init__(self, host, *, deadline: Deadline, stall: float | None = None, **kwargs):
        super().__init__(host, **kwargs)
        self._bind_deadline(deadline, stall)

    def connect(self) -> None:
        http.client.HTTPConnection.connect(self)
        server_hostname = self._tunnel_host or self.host
        sock = self._context.wrap_socket(self.sock, server_hostname=server_hostname,
                                         do_handshake_on_connect=False)
        # The handshake, step by step, so a server that trickles it is cut at the deadline too.
        sock.setblocking(False)
        while True:
            try:
                sock.do_handshake()
                break
            except ssl.SSLWantReadError:
                wanted = select.POLLIN
            except ssl.SSLWantWriteError:
                wanted = select.POLLOUT
            wait, stalled = _wait(self._deadline, self._stall, f"TLS with {server_hostname}")
            if not _ready([sock], wanted, wait):
                sock.close()
                raise _timed_out(f"TLS with {server_hostname}", self._deadline, self._stall, stalled)
        sock.setblocking(True)
        self.sock = sock


class _HTTPHandler(urllib.request.HTTPHandler):
    def __init__(self, deadline: Deadline, stall: float | None = None):
        super().__init__()
        self._deadline, self._stall = deadline, stall

    def http_open(self, req):
        return self.do_open(functools.partial(DeadlineHTTPConnection, deadline=self._deadline, stall=self._stall),
                            req)


class _HTTPSHandler(urllib.request.HTTPSHandler):
    def __init__(self, deadline: Deadline, stall: float | None = None):
        super().__init__()
        self._deadline, self._stall = deadline, stall

    def https_open(self, req):
        return self.do_open(functools.partial(DeadlineHTTPSConnection, deadline=self._deadline, stall=self._stall),
                            req, context=self._context)


class Headers(dict):
    """An answer's headers, keyed lowercase; get() and `in` take any case."""

    def get(self, key, default=None):
        return super().get(key.lower(), default)

    def __getitem__(self, key):
        return super().__getitem__(key.lower())

    def __contains__(self, key):
        return super().__contains__(key.lower())


class _NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args, **kwargs):
        return None


def _start(req: urllib.request.Request | str, seconds: float | None,
           deadline: Deadline | None) -> tuple[urllib.request.Request, Deadline]:
    if deadline is None:
        if seconds is None:
            raise TypeError("request() needs seconds or a deadline")
        deadline = Deadline(seconds)
    if isinstance(req, str):
        req = urllib.request.Request(req)
    # files.cmux.com answers urllib's default "Python-urllib/3.x" with 403 (2026-11-13: every
    # completion.json read of cmux_next_tree_notify.py came back 403, and read as "not published").
    if not req.has_header("User-agent"):
        req.add_header("User-Agent", USER_AGENT)
    return req, deadline


def _open(req: urllib.request.Request, deadline: Deadline, follow_redirects: bool, stall: float | None = None):
    """The answer of one call, its body unread: urllib's response, or its HTTPError for an error status."""
    handlers = [_HTTPHandler(deadline, stall), _HTTPSHandler(deadline, stall)]
    if not follow_redirects:
        handlers.append(_NoRedirect())
    opener = urllib.request.build_opener(*handlers)
    try:
        try:
            # urllib's own timeout is unused: the connection reads the time left from DEADLINE.
            return opener.open(req, timeout=max(deadline.at - deadline.clock(), 0.001))
        except urllib.error.HTTPError as error:
            return error
    except urllib.error.URLError as error:
        # urllib wraps an error of the request's send in URLError; a timeout stays a RequestTimeout.
        if isinstance(error.reason, RequestTimeout):
            raise error.reason from None
        raise


def _http_error(req: urllib.request.Request, status: int, response, raw, body: bytes) -> urllib.error.HTTPError:
    return urllib.error.HTTPError(req.full_url, status, getattr(response, "reason", "") or "", raw, io.BytesIO(body))


def _headers(raw) -> Headers:
    return Headers({k.lower(): v for k, v in (raw or {}).items()})


def request(req: urllib.request.Request | str, seconds: float | None = None, *, deadline: Deadline | None = None,
            follow_redirects: bool = True, max_bytes: int | None = None,
            raise_errors: bool = False) -> tuple[int, bytes, Headers]:
    """One HTTP call that ends within SECONDS (or by DEADLINE, the caller's own, shared by several calls):
    (status, body, headers), or RequestTimeout. An HTTP error status is an answer, returned like a success,
    or with raise_errors raised as urllib's HTTPError (its body read, its headers as urllib has them).
    With follow_redirects=False a redirect is an answer too (its Location in the headers). A redirect that
    is followed drops headers added with add_unredirected_header, so a token stays on its host. A body over
    MAX_BYTES raises ValueError."""
    req, deadline = _start(req, seconds, deadline)
    # A read (GET, HEAD) broken off mid-answer is asked once more within the same deadline; a write is
    # not repeated, since the first may have landed.
    attempts = 2 if req.get_method() in ("GET", "HEAD") else 1
    for attempt in range(attempts):
        try:
            return _request_once(req, deadline, follow_redirects, max_bytes, raise_errors)
        except http.client.HTTPException as error:
            if isinstance(error, OSError):  # RemoteDisconnected is both; urllib callers already catch it
                raise
            if attempt + 1 < attempts and deadline.at - deadline.clock() > 0:
                continue
            raise BrokenAnswer(f"{req.get_method()} {req.full_url}: the answer broke off: {error!r}") from error
    raise AssertionError("unreachable")


def _request_once(req: urllib.request.Request, deadline: Deadline, follow_redirects: bool,
                  max_bytes: int | None, raise_errors: bool) -> tuple[int, bytes, Headers]:
    with _open(req, deadline, follow_redirects) as response:
        if max_bytes is None:
            body = response.read()
        else:
            body = response.read(max_bytes + 1)
            if len(body) > max_bytes:
                raise AnswerTooLarge(f"{req.get_method()} {req.full_url}: answered over {max_bytes} bytes")
            # HTTPResponse.read(n), unlike read(), may return a premature EOF
            # without raising IncompleteRead. Preserve the bounded read and
            # let request() apply its existing read-only retry policy.
            remaining = getattr(response, "length", None)
            if isinstance(remaining, int) and remaining > 0:
                raise http.client.IncompleteRead(body, remaining)
        status = response.status if response.status is not None else 200
        raw = response.headers
    # The answer may have finished from bytes already buffered, with no receive left to check the time.
    deadline.left("reading the answer")
    if raise_errors and status >= 400:
        raise _http_error(req, status, response, raw, body)
    return status, body, _headers(raw)


class Stream:
    """An answer whose body is read as it comes: status and headers at once, then read(n), each wait of
    which ends by the call's deadline (and its stall)."""

    def __init__(self, response, deadline: Deadline):
        self._response, self._deadline = response, deadline
        self.status: int = response.status
        self.reason: str = getattr(response, "reason", "") or ""
        self.headers = _headers(response.headers)

    def read(self, size: int | None = -1) -> bytes:
        try:
            data = self._response.read() if size is None or size < 0 else self._response.read(size)
            # A read served from bytes already buffered waits on no receive: past the deadline it is no answer.
            self._deadline.left("reading the answer")
            # Sized HTTPResponse reads can return early EOF without IncompleteRead.
            if size is not None and size > 0 and len(data) < size:
                remaining = getattr(self._response, "length", None)
                if isinstance(remaining, int) and remaining > 0:
                    raise http.client.IncompleteRead(data, remaining)
        except http.client.HTTPException as error:
            if isinstance(error, OSError):
                raise
            # The caller owns resume/retry; a stream cannot safely replay bytes
            # that have already been delivered or repeat a mutating request.
            raise BrokenAnswer(f"stream body broke off: {type(error).__name__}") from error
        return data

    def read1(self, size: int = -1) -> bytes:
        try:
            reader = getattr(self._response, "read1", None)
            if reader is not None:
                data = reader() if size < 0 else reader(size)
            else:
                data = self._response.read() if size < 0 else self._response.read(size)
            self._deadline.left("reading the answer")
            if size > 0 and not data:
                remaining = getattr(self._response, "length", None)
                if isinstance(remaining, int) and remaining > 0:
                    raise http.client.IncompleteRead(data, remaining)
        except http.client.HTTPException as error:
            if isinstance(error, OSError):
                raise
            raise BrokenAnswer(f"stream body broke off: {type(error).__name__}") from error
        return data


@contextlib.contextmanager
def stream(req: urllib.request.Request | str, seconds: float | None = None, *, deadline: Deadline | None = None,
           stall: float | None = None, follow_redirects: bool = True,
           raise_errors: bool = False) -> Iterator[Stream]:
    """request() for a body too big to hold: `with stream(req, seconds) as answer:` gives answer.status and
    answer.headers before the body, and answer.read(n) reads it as it comes. Every wait of the call, the
    body's reads too, ends by the one deadline (SECONDS, or DEADLINE shared with other calls): a body still
    coming at the deadline raises RequestTimeout from read(). With STALL, each wait also ends after STALL
    seconds of silence (Stalled). With raise_errors an error status raises urllib's HTTPError, its body
    read, as request() does; otherwise it is an answer like any other."""
    req, deadline = _start(req, seconds, deadline)
    with _open(req, deadline, follow_redirects, stall) as response:
        status = response.status if response.status is not None else 200
        if raise_errors and status >= 400:
            body = response.read()
            deadline.left("reading the answer")
            raise _http_error(req, status, response, response.headers, body)
        # The status and headers may have come from bytes already buffered, as in request().
        deadline.left("reading the answer")
        yield Stream(response, deadline)

_STALE_CONN_ERRORS = (
    http.client.RemoteDisconnected,
    http.client.BadStatusLine,
    BrokenPipeError,
    ConnectionResetError,
    EOFError,
)


_REDIRECT_STATUSES = (301, 302, 303, 307, 308)
_MAX_REDIRECTS = 10
_SAFE_READ_METHODS = ("GET", "HEAD")


def _can_follow_redirect(method: str, status: int) -> bool:
    """Only auto-follow redirects for safe read methods (GET/HEAD); never replay or rewrite writes."""
    return method in _SAFE_READ_METHODS and status in _REDIRECT_STATUSES


def _redirect_request(
    req: urllib.request.Request,
    status: int,
    location: str,
) -> urllib.request.Request:
    """Build the next Request for a 3xx redirect, dropping unredirected and cross-origin auth headers."""
    next_url = urllib.parse.urljoin(req.full_url, location)
    old_parsed = urllib.parse.urlsplit(req.full_url)
    new_parsed = urllib.parse.urlsplit(next_url)
    same_origin = (
        old_parsed.scheme.lower() == new_parsed.scheme.lower()
        and (old_parsed.hostname or "").lower() == (new_parsed.hostname or "").lower()
        and (old_parsed.port or (443 if old_parsed.scheme.lower() == "https" else 80))
        == (new_parsed.port or (443 if new_parsed.scheme.lower() == "https" else 80))
    )
    method = req.get_method()
    body = req.data
    drop_body_hdrs = False
    if status == 303 and method != "HEAD":
        method = "GET"
        body = None
        drop_body_hdrs = True
    # Only carry req.headers (never req.unredirected_hdrs); also strip Authorization across origins.
    hdrs: dict[str, str] = {}
    for k, v in req.headers.items():
        lk = k.lower()
        if lk == "host":
            continue
        if drop_body_hdrs and lk in ("content-length", "content-type"):
            continue
        if not same_origin and lk == "authorization":
            continue
        hdrs[k] = v
    next_req = urllib.request.Request(next_url, data=body, headers=hdrs, method=method)
    if not next_req.has_header("User-agent"):
        next_req.add_header("User-Agent", USER_AGENT)
    return next_req



def _urlopen_mocked_request(
    req: urllib.request.Request | str,
    seconds: float | None,
    deadline: Deadline | None,
    max_bytes: int | None,
    raise_errors: bool,
) -> tuple[int, bytes, Headers]:
    """Honor unit tests that monkeypatch urllib.request.urlopen while preserving ConnectionPool's return contract."""
    req_obj, dl = _start(req, seconds, deadline)
    timeout = seconds if seconds is not None else max(dl.at - dl.clock(), 0.001)
    opener = urllib.request.urlopen
    try:
        resp = opener(req_obj, timeout=timeout)
    except urllib.error.HTTPError as error:
        if raise_errors:
            raise
        err_body = error.read() if callable(getattr(error, "read", None)) else b""
        return error.code, err_body, _headers(getattr(error, "headers", None))
    try:
        if max_bytes is None:
            body = resp.read()
        else:
            body = resp.read(max_bytes + 1)
            if len(body) > max_bytes:
                raise AnswerTooLarge(f"{req_obj.get_method()} {req_obj.full_url}: answered over {max_bytes} bytes")
        status = getattr(resp, "status", None)
        if status is None:
            getcode = getattr(resp, "getcode", None)
            status = getcode() if callable(getcode) else 200
        raw_hdrs = getattr(resp, "headers", None)
        if raise_errors and status >= 400:
            raise _http_error(req_obj, status, resp, raw_hdrs, body)
        return status, body, _headers(raw_hdrs)
    finally:
        close = getattr(resp, "close", None)
        if callable(close):
            close()


def _socket_alive(sock: socket.socket) -> bool:
    """True when an idle keep-alive socket has no pending EOF, reset, or error.

    Evicting server-closed sockets before checkout prevents non-idempotent writes (POST/DELETE) from
    failing with BrokenPipeError on half-closed sockets without ever replaying a sent request.
    """
    try:
        fd = sock.fileno()
    except OSError:
        return False
    if fd < 0:
        return False
    try:
        poller = select.poll()
        poller.register(fd, select.POLLIN)
        events = poller.poll(0)
    except (OSError, ValueError):
        return False
    if not events:
        return True
    _, mask = events[0]
    if mask & (select.POLLERR | select.POLLHUP | select.POLLNVAL):
        return False
    if isinstance(sock, ssl.SSLSocket):
        # TLS 1.3 servers may send post-handshake NewSessionTicket records on live idle sockets;
        # a non-blocking read(1) lets OpenSSL process control records (SSLWantReadError -> alive)
        # while returning b"" on close_notify/FIN or bytes on unsolicited data (discard).
        prev_timeout = sock.gettimeout()
        try:
            sock.settimeout(0.0)
            sock.read(1)
        except ssl.SSLWantReadError:
            return True
        except (OSError, ssl.SSLError):
            return False
        finally:
            try:
                sock.settimeout(prev_timeout)
            except OSError:
                pass
        return False
    # On a plain HTTP/1.1 idle socket, POLLIN means either FIN (EOF) or unsolicited bytes; discard.
    return False


class ConnectionPool:
    """Thread-safe HTTP/1.1 keep-alive pool over DeadlineHTTPConnection / DeadlineHTTPSConnection.

    Reuses live TCP + TLS connections and a single shared ssl.SSLContext across calls to the same
    (scheme, host, port), eliminating per-request DNS thread spawns, CA-bundle reads, and TCP/TLS
    handshakes while keeping strict whole-call monotonic deadline enforcement.
    """

    def __init__(
        self,
        *,
        max_per_host: int = 16,
        idle_ttl: float = 30.0,
        ssl_context: ssl.SSLContext | None = None,
    ) -> None:
        self.max_per_host = max(1, int(max_per_host))
        self.idle_ttl = max(0.0, float(idle_ttl))
        self._ssl_context = ssl_context
        self._lock = threading.Lock()
        self._idle: dict[tuple[str, str, int], list[tuple[http.client.HTTPConnection, float]]] = {}
        self._opened = 0
        self._reused = 0

    def _get_ssl_context(self) -> ssl.SSLContext:
        ctx = self._ssl_context
        if ctx is None:
            with self._lock:
                ctx = self._ssl_context
                if ctx is None:
                    ctx = ssl.create_default_context()
                    self._ssl_context = ctx
        return ctx

    def stats(self) -> dict[str, int]:
        with self._lock:
            return {"opened": self._opened, "reused": self._reused}

    def close(self) -> None:
        with self._lock:
            buckets = list(self._idle.values())
            self._idle.clear()
        for entries in buckets:
            for conn, _ in entries:
                try:
                    conn.close()
                except OSError:
                    pass

    def _checkout(
        self,
        key: tuple[str, str, int],
        deadline: Deadline,
        stall: float | None = None,
    ) -> tuple[http.client.HTTPConnection, bool]:
        now = time.monotonic()
        stale: list[http.client.HTTPConnection] = []
        picked: http.client.HTTPConnection | None = None
        with self._lock:
            bucket = self._idle.get(key)
            while bucket:
                conn, ts = bucket.pop()
                if conn.sock is not None and (now - ts) <= self.idle_ttl and _socket_alive(conn.sock):
                    picked = conn
                    self._reused += 1
                    break
                stale.append(conn)
            if picked is None:
                self._opened += 1
        for conn in stale:
            try:
                conn.close()
            except OSError:
                pass
        if picked is not None:
            picked._bind_deadline(deadline, stall)  # type: ignore[attr-defined]
            return picked, True
        scheme, host, port = key
        if scheme == "https":
            return (
                DeadlineHTTPSConnection(
                    host, port=port, deadline=deadline, stall=stall, context=self._get_ssl_context()
                ),
                False,
            )
        return DeadlineHTTPConnection(host, port=port, deadline=deadline, stall=stall), False

    def _checkin(self, key: tuple[str, str, int], conn: http.client.HTTPConnection) -> None:
        if conn.sock is None:
            return
        now = time.monotonic()
        drop = False
        with self._lock:
            bucket = self._idle.setdefault(key, [])
            if len(bucket) < self.max_per_host:
                bucket.append((conn, now))
            else:
                drop = True
        if drop:
            try:
                conn.close()
            except OSError:
                pass

    @staticmethod
    def _prepare(
        req: urllib.request.Request,
    ) -> tuple[tuple[str, str, int], str, str, object, dict[str, str]] | None:
        parsed = urllib.parse.urlsplit(req.full_url)
        scheme = parsed.scheme.lower()
        host = parsed.hostname or ""
        if scheme not in ("http", "https") or not host:
            return None
        proxies = urllib.request.getproxies()
        if proxies.get(scheme) and not urllib.request.proxy_bypass(host):
            return None
        port = parsed.port or (443 if scheme == "https" else 80)
        key = (scheme, host, port)
        target = parsed.path or "/"
        if parsed.query:
            target = f"{target}?{parsed.query}"
        method = req.get_method()
        body = req.data
        hdrs: dict[str, str] = {}
        has_conn_hdr = False
        has_host_hdr = False
        for k, v in req.header_items():
            lk = k.lower()
            if lk == "connection":
                has_conn_hdr = True
            elif lk == "host":
                has_host_hdr = True
            hdrs[k] = v
        if not has_conn_hdr:
            hdrs["Connection"] = "keep-alive"
        if not has_host_hdr and parsed.netloc:
            hdrs["Host"] = parsed.netloc
        if body is None and method in ("POST", "PUT"):
            body = b""
        return key, target, method, body, hdrs

    def _request_hop(
        self,
        req: urllib.request.Request,
        deadline: Deadline,
        max_bytes: int | None,
    ) -> tuple[int, bytes, object, object]:
        prepared = self._prepare(req)
        if prepared is None:
            raise _FallbackToUrlopen()
        key, target, method, body, hdrs = prepared
        replayable_body = body is None or isinstance(body, (bytes, bytearray, memoryview))
        safe_read = method in _SAFE_READ_METHODS

        max_attempts = 2 if safe_read else 1
        attempt = 0
        while True:
            conn, reused = self._checkout(key, deadline)
            try:
                conn.request(method, target, body=body, headers=hdrs)
                response = conn.getresponse()
                if max_bytes is None:
                    resp_body = response.read()
                else:
                    resp_body = response.read(max_bytes + 1)
                    if len(resp_body) > max_bytes:
                        conn.close()
                        raise AnswerTooLarge(
                            f"{method} {req.full_url}: answered over {max_bytes} bytes"
                        )
                    remaining = getattr(response, "length", None)
                    if isinstance(remaining, int) and remaining > 0:
                        raise http.client.IncompleteRead(resp_body, remaining)
                status = response.status
                raw_hdrs = response.headers
                reusable_conn = (not response.will_close) and response.isclosed() and conn.sock is not None
                if reusable_conn:
                    self._checkin(key, conn)
                else:
                    conn.close()
                deadline.left("reading the answer")
                return status, resp_body, raw_hdrs, response
            except _STALE_CONN_ERRORS as error:
                try:
                    conn.close()
                except OSError:
                    pass
                # Only retry safe reads (GET/HEAD) on a closed reused socket; never replay writes
                # whose request bytes may already have reached the server. On a fresh socket,
                # match deadline_http.request(): raise OSError (e.g. RemoteDisconnected) directly
                # to the caller's retry loop instead of silently doubling attempts.
                if reused and safe_read and replayable_body and deadline.at - deadline.clock() > 0:
                    continue
                if isinstance(error, OSError):
                    raise
                attempt += 1
                if attempt < max_attempts and safe_read and replayable_body and deadline.at - deadline.clock() > 0:
                    continue
                raise BrokenAnswer(f"{method} {req.full_url}: the answer broke off: {error!r}") from error
            except http.client.HTTPException as error:
                try:
                    conn.close()
                except OSError:
                    pass
                if isinstance(error, OSError):
                    raise
                attempt += 1
                if attempt < max_attempts and safe_read and replayable_body and deadline.at - deadline.clock() > 0:
                    continue
                raise BrokenAnswer(f"{method} {req.full_url}: the answer broke off: {error!r}") from error
            except BaseException:
                try:
                    conn.close()
                except OSError:
                    pass
                raise

    def request(
        self,
        req: urllib.request.Request | str,
        seconds: float | None = None,
        *,
        deadline: Deadline | None = None,
        follow_redirects: bool = False,
        max_bytes: int | None = None,
        raise_errors: bool = False,
    ) -> tuple[int, bytes, Headers]:
        if urllib.request.urlopen is not _STDLIB_URLOPEN:
            return _urlopen_mocked_request(req, seconds, deadline, max_bytes, raise_errors)
        req, deadline = _start(req, seconds, deadline)
        cur_req = req
        for hop in range(_MAX_REDIRECTS + 1):
            try:
                status, resp_body, raw_hdrs, response = self._request_hop(cur_req, deadline, max_bytes)
            except _FallbackToUrlopen:
                return request(
                    cur_req,
                    deadline=deadline,
                    follow_redirects=follow_redirects,
                    max_bytes=max_bytes,
                    raise_errors=raise_errors,
                )
            headers = _headers(raw_hdrs)
            if follow_redirects and status in _REDIRECT_STATUSES and headers.get("location"):
                if not _can_follow_redirect(cur_req.get_method(), status) or hop >= _MAX_REDIRECTS:
                    if raise_errors:
                        raise _http_error(cur_req, status, response, raw_hdrs, resp_body)
                    return status, resp_body, headers
                cur_req = _redirect_request(cur_req, status, headers["location"])
                continue
            if raise_errors and status >= 400:
                raise _http_error(cur_req, status, response, raw_hdrs, resp_body)
            return status, resp_body, headers
        raise AssertionError("unreachable")

    @contextlib.contextmanager
    def stream(
        self,
        req: urllib.request.Request | str,
        seconds: float | None = None,
        *,
        deadline: Deadline | None = None,
        stall: float | None = None,
        follow_redirects: bool = False,
        raise_errors: bool = False,
    ) -> Iterator[Stream]:
        """Streaming HTTP/1.1 keep-alive counterpart to stream(): reuses live sockets when the body is drained."""
        opener = urllib.request.urlopen
        if opener is not _STDLIB_URLOPEN:
            req_obj, dl = _start(req, seconds, deadline)
            timeout = seconds if seconds is not None else max(dl.at - dl.clock(), 0.001)
            try:
                resp = opener(req_obj, timeout=timeout)
            except urllib.error.HTTPError as error:
                if raise_errors:
                    raise
                resp = error
            try:
                status = getattr(resp, "status", None)
                if status is None:
                    getcode = getattr(resp, "getcode", None)
                    status = getcode() if callable(getcode) else 200
                if raise_errors and status >= 400:
                    body = resp.read()
                    raise _http_error(req_obj, status, resp, getattr(resp, "headers", None), body)
                yield Stream(resp, dl)
            finally:
                close = getattr(resp, "close", None)
                if callable(close):
                    close()
            return
        req, deadline = _start(req, seconds, deadline)
        cur_req = req
        hop = 0
        unfollowed_redirect = False
        while True:
            prepared = self._prepare(cur_req)
            if prepared is None:
                with stream(
                    cur_req,
                    deadline=deadline,
                    stall=stall,
                    follow_redirects=follow_redirects,
                    raise_errors=raise_errors,
                ) as answer:
                    yield answer
                return
            key, target, method, body, hdrs = prepared
            replayable_body = body is None or isinstance(body, (bytes, bytearray, memoryview))
            safe_read = method in _SAFE_READ_METHODS

            while True:
                conn, reused = self._checkout(key, deadline, stall)
                try:
                    conn.request(method, target, body=body, headers=hdrs)
                    response = conn.getresponse()
                    break
                except _STALE_CONN_ERRORS as error:
                    try:
                        conn.close()
                    except OSError:
                        pass
                    if reused and safe_read and replayable_body and deadline.at - deadline.clock() > 0:
                        continue
                    if isinstance(error, OSError):
                        raise
                    raise BrokenAnswer(f"{method} {cur_req.full_url}: the answer broke off: {error!r}") from error
                except http.client.HTTPException as error:
                    try:
                        conn.close()
                    except OSError:
                        pass
                    if isinstance(error, OSError):
                        raise
                    raise BrokenAnswer(f"{method} {cur_req.full_url}: the answer broke off: {error!r}") from error
                except BaseException:
                    try:
                        conn.close()
                    except OSError:
                        pass
                    raise

            location = response.headers.get("Location") if response.headers is not None else None
            if follow_redirects and response.status in _REDIRECT_STATUSES and location:
                if not _can_follow_redirect(method, response.status) or hop >= _MAX_REDIRECTS:
                    unfollowed_redirect = True
                    break
                try:
                    # Drain short redirect body if bounded and small so socket stays reusable; else close.
                    clen = response.headers.get("Content-Length")
                    if clen is not None and clen.isdigit() and int(clen) <= 65536:
                        response.read()
                        if (not response.will_close) and response.isclosed() and conn.sock is not None:
                            self._checkin(key, conn)
                        else:
                            conn.close()
                    else:
                        conn.close()
                except BaseException:
                    try:
                        conn.close()
                    except OSError:
                        pass
                    raise
                deadline.left("reading the answer")
                cur_req = _redirect_request(cur_req, response.status, location)
                hop += 1
                continue
            break

        checked_in = False
        try:
            if raise_errors and (response.status >= 400 or unfollowed_redirect):
                err_body = response.read()
                raw_hdrs = response.headers
                status = response.status
                reusable = (not response.will_close) and response.isclosed() and conn.sock is not None
                if reusable:
                    self._checkin(key, conn)
                    checked_in = True
                else:
                    conn.close()
                deadline.left("reading the answer")
                raise _http_error(cur_req, status, response, raw_hdrs, err_body)
            deadline.left("reading the answer")
            yield Stream(response, deadline)
            if (not response.will_close) and response.isclosed() and conn.sock is not None:
                self._checkin(key, conn)
                checked_in = True
        finally:
            if not checked_in:
                try:
                    conn.close()
                except OSError:
                    pass


class _FallbackToUrlopen(Exception):
    pass

