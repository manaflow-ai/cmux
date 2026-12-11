"""Deadline-bounded public R2 transport for the nightly prebuild handoff."""

from __future__ import annotations

from pathlib import Path
import urllib.request

import deadline_http


def head(request: urllib.request.Request) -> dict:
    """Read one public object header without buffering its body."""
    _, _, headers = deadline_http.request(request, 30, raise_errors=True)
    return headers


def download(request: urllib.request.Request, destination: Path, timeout: float) -> None:
    """Stream one public object to DESTINATION under one whole-call deadline."""
    with deadline_http.stream(request, max(1, timeout), raise_errors=True) as response, destination.open("wb") as out:
        while chunk := response.read(1 << 20):
            out.write(chunk)
