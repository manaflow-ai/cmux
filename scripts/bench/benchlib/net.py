"""HTTP for benches: IPv4 addresses first.

urllib tries each address of a host in turn with the full timeout. On a host whose IPv6 route is
dead (some fleet and lane machines), a CDN name with several IPv6 addresses then hangs for minutes
before IPv4 is tried. curl does not (it races the families). cmux-bench sorts IPv4 first, only
inside its own process.
"""
from __future__ import annotations

import http.client
import os
import socket
import ssl
import urllib.error
import urllib.parse
import urllib.request

_orig_getaddrinfo = socket.getaddrinfo
_STDLIB_URLOPEN = urllib.request.urlopen
_PROXY_ENV_KEYS = ("http_proxy", "https_proxy", "all_proxy", "HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY")
_TCP_QUICKACK = getattr(socket, "TCP_QUICKACK", None)
_REDIRECT_CODES = (301, 302, 303, 307, 308)


def _v4_first(*args, **kwargs):
    infos = _orig_getaddrinfo(*args, **kwargs)
    return sorted(infos, key=lambda info: 0 if info[0] == socket.AF_INET else 1)


socket.getaddrinfo = _v4_first  # type: ignore[assignment]

UA = {"User-Agent": "cmux-bench"}


def _urlopen_is_real() -> bool:
    fn = urllib.request.urlopen
    return (
        fn is _STDLIB_URLOPEN
        and getattr(fn, "__module__", None) == "urllib.request"
        and getattr(fn, "__qualname__", None) == "urlopen"
        and not any(os.environ.get(k) for k in _PROXY_ENV_KEYS)
    )


def _tune_socket(sock: socket.socket | None) -> None:
    if sock is None:
        return
    try:
        sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
    except OSError:
        pass
    if _TCP_QUICKACK is not None:
        try:
            sock.setsockopt(socket.IPPROTO_TCP, _TCP_QUICKACK, 1)
        except OSError:
            pass


class _KeepAliveResponse:
    def __init__(self, session: "Session", key: tuple[str, str, int], conn: http.client.HTTPConnection,
                 resp: http.client.HTTPResponse, url: str) -> None:
        self._session = session
        self._key = key
        self._conn = conn
        self._resp = resp
        self._url = url
        self.status = resp.status
        self.headers = resp.headers
        self._closed = False

    def geturl(self) -> str:
        return self._url

    def read(self, amt: int | None = None) -> bytes:
        return self._resp.read() if amt is None else self._resp.read(amt)

    def close(self) -> None:
        if self._closed:
            return
        self._closed = True
        if self._resp.will_close:
            self._session._drop(self._key, self._conn)
        elif not self._resp.isclosed():
            # Drain empty HEAD / small trailer so the connection can stay pooled; otherwise drop cleanly.
            try:
                if self._resp.length == 0:
                    self._resp.read()
                else:
                    self._session._drop(self._key, self._conn)
            except (OSError, http.client.HTTPException):
                self._session._drop(self._key, self._conn)

    def __enter__(self) -> "_KeepAliveResponse":
        return self

    def __exit__(self, *_exc) -> None:
        self.close()


class Session:
    """Reusable HTTP/1.1 keep-alive session (TCP_NODELAY/TCP_QUICKACK) for multi-request bench helpers."""

    def __init__(self) -> None:
        self._conns: dict[tuple[str, str, int], http.client.HTTPConnection] = {}
        self._ssl_ctx: ssl.SSLContext | None = None

    def _acquire(self, scheme: str, host: str, port: int, timeout: float) -> http.client.HTTPConnection:
        key = (scheme, host, port)
        conn = self._conns.get(key)
        if conn is not None:
            conn.timeout = timeout
            if conn.sock is not None:
                try:
                    conn.sock.settimeout(timeout)
                except OSError:
                    pass
                _tune_socket(conn.sock)
            return conn
        if scheme == "https":
            if self._ssl_ctx is None:
                self._ssl_ctx = ssl.create_default_context()
            conn = http.client.HTTPSConnection(host, port, timeout=timeout, context=self._ssl_ctx)
        else:
            conn = http.client.HTTPConnection(host, port, timeout=timeout)
        self._conns[key] = conn
        return conn

    def _drop(self, key: tuple[str, str, int], conn: http.client.HTTPConnection) -> None:
        if self._conns.get(key) is conn:
            self._conns.pop(key, None)
        try:
            conn.close()
        except OSError:
            pass

    def open(self, url: str, *, method: str | None = None, headers: dict[str, str] | None = None, timeout: float = 30):
        cur = url
        verb = (method or "GET").upper()
        base_hdrs = {**UA, "Connection": "keep-alive", **(headers or {})}
        for _ in range(10):
            parsed = urllib.parse.urlsplit(cur)
            scheme = parsed.scheme.lower()
            if scheme not in ("http", "https") or not parsed.hostname:
                req = urllib.request.Request(cur, method=method, headers={**UA, **(headers or {})})
                return urllib.request.urlopen(req, timeout=timeout)
            host = parsed.hostname
            port = parsed.port or (443 if scheme == "https" else 80)
            target = parsed.path or "/"
            if parsed.query:
                target = f"{target}?{parsed.query}"
            key = (scheme, host, port)
            last_err: Exception | None = None
            for attempt in range(2):
                conn = self._acquire(scheme, host, port, timeout)
                reused = conn.sock is not None
                try:
                    if not reused:
                        conn.connect()
                        _tune_socket(conn.sock)
                    conn.request(verb, target, headers=base_hdrs)
                    resp = conn.getresponse()
                    _tune_socket(conn.sock)
                except (http.client.RemoteDisconnected, http.client.BadStatusLine, ConnectionResetError, BrokenPipeError) as err:
                    self._drop(key, conn)
                    last_err = err
                    if reused and attempt == 0:
                        continue
                    raise urllib.error.URLError(err) from err
                except (OSError, http.client.HTTPException) as err:
                    self._drop(key, conn)
                    raise urllib.error.URLError(err) from err

                if resp.status in _REDIRECT_CODES:
                    loc = resp.getheader("Location")
                    if loc:
                        try:
                            resp.read()
                        except (OSError, http.client.HTTPException):
                            self._drop(key, conn)
                        if resp.will_close:
                            self._drop(key, conn)
                        cur = urllib.parse.urljoin(cur, loc)
                        if resp.status == 303 and verb not in ("GET", "HEAD"):
                            verb = "GET"
                        break
                if resp.status >= 400:
                    try:
                        resp.read()
                    except (OSError, http.client.HTTPException):
                        pass
                    self._drop(key, conn)
                    raise urllib.error.HTTPError(cur, resp.status, resp.reason, resp.headers, None)
                return _KeepAliveResponse(self, key, conn, resp, cur)
            else:
                raise urllib.error.URLError(last_err or "request failed")
        raise urllib.error.URLError("too many redirects")

    def close(self) -> None:
        for conn in list(self._conns.values()):
            try:
                conn.close()
            except OSError:
                pass
        self._conns.clear()

    def __enter__(self) -> "Session":
        return self

    def __exit__(self, *_exc) -> None:
        self.close()


def open_url(
    url: str,
    *,
    method: str | None = None,
    headers: dict[str, str] | None = None,
    timeout: float = 30,
    session: Session | None = None,
):
    if session is not None and _urlopen_is_real():
        return session.open(url, method=method, headers=headers, timeout=timeout)
    req = urllib.request.Request(url, method=method, headers={**UA, **(headers or {})})
    return urllib.request.urlopen(req, timeout=timeout)
