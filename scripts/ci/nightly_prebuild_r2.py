"""Deadline-bounded public R2 transport for the nightly prebuild handoff."""

from __future__ import annotations

from pathlib import Path
import sys
import urllib.request

sys.path.insert(0, str(Path(__file__).resolve().parent))  # run alone or under `python3 -I`, its sibling still loads
import deadline_http  # noqa: E402

_ORIG_DEADLINE_REQUEST = deadline_http.request
_ORIG_DEADLINE_STREAM = deadline_http.stream
_HTTP_POOL = deadline_http.ConnectionPool(max_per_host=4)


def head(request: urllib.request.Request) -> dict:
    """Read one public object header without buffering its body."""
    if deadline_http.request is _ORIG_DEADLINE_REQUEST:
        _, _, headers = _HTTP_POOL.request(request, 30, raise_errors=True)
    else:
        _, _, headers = deadline_http.request(request, 30, raise_errors=True)
    return headers


def download(request: urllib.request.Request, destination: Path, timeout: float) -> None:
    """Stream one public object to DESTINATION under one whole-call deadline."""
    stream_fn = _HTTP_POOL.stream if deadline_http.stream is _ORIG_DEADLINE_STREAM else deadline_http.stream
    with stream_fn(request, max(1, timeout), raise_errors=True) as response, destination.open("wb") as out:
        while chunk := response.read(1 << 20):
            out.write(chunk)
