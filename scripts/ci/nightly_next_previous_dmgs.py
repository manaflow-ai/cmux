#!/usr/bin/env python3
"""The nearest earlier nightly-next DMGs, from the feed's own R2 base, for the deltas a build ships with.

nightly-next-one's "Generate Sparkle appcasts (nightly)" builds the deltas from the nearest earlier builds
before the feed is written, so a build is never published full-only (hq#13299: the dispatched tail landed
deltas 60-100 min after the feed, and a newer build every ~30 min threw them away).

Which builds: the live feed names them, so this needs no listing, no token and no GitHub API. Its items are
the newest published builds, and the newest item's sparkle:deltas name the builds before those
(sparkle:deltaFrom). Every published DMG stays on R2 at <base>/<prefix>-<variant>-<build>.dmg. The first
build after this lands finds the feed's two items; the next one finds three.

usage: nightly_next_previous_dmgs.py --feed-url URL --base URL --prefix P --variant V --build N
                                     [--count 3] [--cache-dir DIR] --out DIR
       nightly_next_previous_dmgs.py --save DMG --cache-dir DIR --prefix P --variant V [--keep 4]
Downloads at most --count DMGs below --build, newest first, each checked against the length R2 serves.
With --cache-dir, a DMG this Mac kept (--save, after a build's feed write) is used instead when its size is the
Content-Length R2 serves for the build's DMG (one HEAD request, 150 MB not downloaded again: 56 s for three DMGs
in run 44904268153); a cached copy that disagrees is deleted and downloaded. --save copies a final signed DMG
into the cache and deletes all but the newest --keep builds of the prefix and variant.
A missing or failed one is skipped with a warning: deltas are optional, the publication never waits on them.
Exit 0 unless the arguments are wrong.
"""
from __future__ import annotations

import argparse
import atexit
import concurrent.futures
import http.client
import os
import re
import shutil
import socket
import ssl
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.request
import xml.etree.ElementTree as ET
from pathlib import Path
from typing import Callable

sys.path.insert(0, str(Path(__file__).resolve().parent))
import deadline_http  # noqa: E402
from ci_process_tree import run_bounded  # noqa: E402

_ORIG_DEADLINE_REQUEST = deadline_http.request
_HTTP_POOL = deadline_http.ConnectionPool(max_per_host=6)
atexit.register(_HTTP_POOL.close)

SPARKLE = "{http://www.andymatuschak.org/xml-namespaces/sparkle}"
USER_AGENT = "cmux-nightly-next-previous/1"
# One DMG download ends within this (about 150 MB from the CDN); 60 s of silence ends it sooner as a stall.
DOWNLOAD_SECONDS = 900
FETCH_ATTEMPTS = 4
HEAD_ATTEMPTS = 3
DOWNLOAD_ATTEMPTS = 3
RETRY_BASE_DELAY_S = 1.0
RETRY_MAX_DELAY_S = 8.0
_sleep = time.sleep


class _TruncatedDownload(RuntimeError):
    """A streamed DMG ended short of the server's announced Content-Length."""


def _is_transient_http_error(error: BaseException) -> bool:
    if isinstance(error, urllib.error.HTTPError):
        return error.code in (408, 429) or error.code >= 500
    return isinstance(
        error,
        (
            urllib.error.URLError,
            ssl.SSLError,
            TimeoutError,
            socket.timeout,
            OSError,
            http.client.HTTPException,
        ),
    )


def _retry_delay(attempt: int, base_delay: float) -> float:
    if base_delay <= 0:
        return 0.0
    return min(base_delay * (2 ** (attempt - 1)), RETRY_MAX_DELAY_S)


def earlier_builds(xml: bytes, below: int) -> list[int]:
    builds: set[int] = set()
    root = ET.fromstring(xml)
    for item in root.iter("item"):
        version = (item.findtext(f"{SPARKLE}version") or "").strip()
        if version.isdigit():
            builds.add(int(version))
        for delta in item.findall(f"{SPARKLE}deltas/enclosure"):
            source = (delta.get(f"{SPARKLE}deltaFrom") or "").strip()
            if source.isdigit():
                builds.add(int(source))
    return sorted((b for b in builds if b < below), reverse=True)


def fetch(
    url: str,
    timeout: float = 30,
    *,
    attempts: int = FETCH_ATTEMPTS,
    base_delay: float = RETRY_BASE_DELAY_S,
    sleep: Callable[[float], None] | None = None,
) -> bytes:
    request = urllib.request.Request(url, headers={"User-Agent": USER_AGENT, "Cache-Control": "no-cache"})
    sleeper = _sleep if sleep is None else sleep
    max_attempts = max(1, attempts)
    for attempt in range(1, max_attempts + 1):
        try:
            if deadline_http.request is _ORIG_DEADLINE_REQUEST:
                _, body, _ = _HTTP_POOL.request(request, timeout, raise_errors=True)
            else:
                _, body, _ = deadline_http.request(request, timeout, raise_errors=True)
            return body
        except Exception as error:
            if attempt >= max_attempts or not _is_transient_http_error(error):
                raise
            wait = _retry_delay(attempt, base_delay)
            print(
                f"warning: transient error reading {url} (attempt {attempt}/{max_attempts}): "
                f"{error}; retrying in {wait:g} s",
                file=sys.stderr,
            )
            if wait > 0:
                sleeper(wait)
    raise AssertionError("unreachable")


def download(
    url: str,
    destination: Path,
    *,
    attempts: int = DOWNLOAD_ATTEMPTS,
    base_delay: float = 2.0,
    sleep: Callable[[float], None] | None = None,
) -> str:
    started = time.monotonic()
    partial = destination.with_name(f".{destination.name}.partial")
    request = urllib.request.Request(url, headers={"User-Agent": USER_AGENT})
    sleeper = _sleep if sleep is None else sleep
    max_attempts = max(1, attempts)
    for attempt in range(1, max_attempts + 1):
        remaining = DOWNLOAD_SECONDS - (time.monotonic() - started)
        if remaining <= 0:
            raise deadline_http.RequestTimeout(f"downloading {url}: past the {DOWNLOAD_SECONDS:g} s deadline")
        try:
            # A DMG streams: 60 s of silence is a stall, as urlopen(timeout=60) was; the whole download ends by
            # DOWNLOAD_SECONDS (tests/test_ci_no_bare_urlopen.py).
            with deadline_http.stream(request, remaining, stall=60, raise_errors=True) as response, \
                    partial.open("wb") as out:
                expected = int(response.headers.get("Content-Length") or -1)
                for chunk in iter(lambda: response.read(1 << 20), b""):
                    out.write(chunk)
            size = partial.stat().st_size
            if expected < 0 or size != expected:
                raise _TruncatedDownload(f"got {size} bytes, the server announced {expected}")
            partial.replace(destination)
            return f"{destination.name}: {size / 1e6:.1f} MB in {time.monotonic() - started:.1f} s"
        except Exception as error:
            partial.unlink(missing_ok=True)
            retryable = isinstance(error, _TruncatedDownload) or _is_transient_http_error(error)
            wait = _retry_delay(attempt, base_delay)
            if attempt >= max_attempts or not retryable or (DOWNLOAD_SECONDS - (time.monotonic() - started)) <= wait:
                raise
            print(
                f"warning: transient error downloading {url} (attempt {attempt}/{max_attempts}): "
                f"{error}; retrying in {wait:g} s",
                file=sys.stderr,
            )
            if wait > 0:
                sleeper(wait)
        finally:
            partial.unlink(missing_ok=True)
    raise AssertionError("unreachable")


def head_length(
    url: str,
    *,
    timeout: float = 30,
    attempts: int = HEAD_ATTEMPTS,
    base_delay: float = RETRY_BASE_DELAY_S,
    sleep: Callable[[float], None] | None = None,
) -> int | None:
    request = urllib.request.Request(url, method="HEAD", headers={"User-Agent": USER_AGENT})
    sleeper = _sleep if sleep is None else sleep
    max_attempts = max(1, attempts)
    for attempt in range(1, max_attempts + 1):
        try:
            if deadline_http.request is _ORIG_DEADLINE_REQUEST:
                status, _, headers = _HTTP_POOL.request(request, timeout)
            else:
                status, _, headers = deadline_http.request(request, timeout)
            if status == 200:
                length = headers.get("Content-Length")
                return int(length) if length and length.isdigit() else None
            if status not in (408, 429) and status < 500:
                return None
            detail: object = f"HTTP {status}"
        except Exception as error:  # unknown length: the cache is not trusted, the download runs
            if not _is_transient_http_error(error):
                return None
            detail = error
        if attempt >= max_attempts:
            return None
        wait = _retry_delay(attempt, base_delay)
        print(
            f"warning: transient error probing {url} (attempt {attempt}/{max_attempts}): "
            f"{detail}; retrying in {wait:g} s",
            file=sys.stderr,
        )
        if wait > 0:
            sleeper(wait)
    return None


def from_cache(url: str, destination: Path, cache_dir: Path, served=head_length) -> str:
    """Put the Mac's kept copy at destination when its size is what R2 serves; raise when it cannot."""
    cached = cache_dir / destination.name
    if not cached.is_file():
        raise FileNotFoundError(f"{cached} is not cached")
    expected = served(url)
    size = cached.stat().st_size
    if expected is None or size != expected:
        cached.unlink(missing_ok=True)
        raise RuntimeError(f"cached copy is {size} bytes, R2 serves {expected}; dropped it")
    try:
        os.link(cached, destination)
    except OSError:
        shutil.copy2(cached, destination)
    return f"{destination.name}: {size / 1e6:.1f} MB from the kept copy"


def save_to_cache(dmg: Path, cache_dir: Path, prefix: str, variant: str, keep: int) -> list[str]:
    """Keep the final DMG for later builds' deltas; delete the older ones beyond the newest `keep`."""
    cache_dir.mkdir(parents=True, exist_ok=True)
    target = cache_dir / dmg.name
    started = time.monotonic()
    method = "copy"
    # A private staging directory allows APFS copy-on-write clones and keeps the
    # previous cached image intact if either the clone or regular copy fails.
    with tempfile.TemporaryDirectory(prefix=".dmg-save-", dir=cache_dir) as scratch:
        partial = Path(scratch) / dmg.name
        if sys.platform == "darwin":
            try:
                run_bounded(["/bin/cp", "-c", str(dmg), str(partial)], check=True,
                            timeout=30, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
                method = "clone-capable copy"
            except (OSError, subprocess.SubprocessError):
                partial.unlink(missing_ok=True)
                shutil.copyfile(dmg, partial)
        else:
            shutil.copyfile(dmg, partial)
        partial.replace(target)
    print(f"delta cache: retained {dmg.name} via {method} in {time.monotonic() - started:.3f}s")
    pattern = re.compile(rf"{re.escape(prefix)}-{re.escape(variant)}-(\d+)\.dmg")
    found = sorted(((int(m.group(1)), p) for p in cache_dir.iterdir() if (m := pattern.fullmatch(p.name))),
                   reverse=True)
    dropped = []
    for _, old in found[keep:]:
        old.unlink(missing_ok=True)
        dropped.append(old.name)
    return dropped


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    parser.add_argument("--feed-url")
    parser.add_argument("--base")
    parser.add_argument("--prefix", required=True)
    parser.add_argument("--variant", required=True)
    parser.add_argument("--build", type=int)
    parser.add_argument("--count", type=int, default=3)
    parser.add_argument("--out", type=Path)
    parser.add_argument("--cache-dir", type=Path)
    parser.add_argument("--save", type=Path)
    parser.add_argument("--keep", type=int, default=4)
    args = parser.parse_args(argv)
    if args.save:
        if not args.cache_dir:
            parser.error("--save needs --cache-dir")
        try:
            dropped = save_to_cache(args.save, args.cache_dir, args.prefix, args.variant, args.keep)
            print(f"kept {args.save.name} in {args.cache_dir}; dropped {', '.join(dropped) or 'nothing'}")
        except Exception as error:  # the cache only saves a download, never fails a build
            print(f"::warning::could not keep {args.save.name} in {args.cache_dir}: {error}")
        return 0
    for needed in ("feed_url", "base", "build", "out"):
        if getattr(args, needed) is None:
            parser.error(f"--{needed.replace('_', '-')} is required")
    args.out.mkdir(parents=True, exist_ok=True)
    started = time.monotonic()
    try:
        builds = earlier_builds(fetch(args.feed_url), args.build)[: args.count]
    except Exception as error:  # an unreadable feed means no deltas this time, never a failed publication
        print(f"::warning::could not read {args.feed_url}: {error}; publishing without deltas")
        return 0
    if not builds:
        print(f"no earlier build on {args.feed_url}; publishing without deltas")
        return 0
    base = args.base.rstrip("/") + "/"
    jobs = {b: (base + f"{args.prefix}-{args.variant}-{b}.dmg", args.out / f"{args.prefix}-{args.variant}-{b}.dmg")
            for b in builds}
    fetched = 0
    with concurrent.futures.ThreadPoolExecutor(max_workers=len(jobs)) as pool:
        def get(url: str, path: Path) -> str:
            if args.cache_dir:
                try:
                    return from_cache(url, path, args.cache_dir)
                except FileNotFoundError:
                    pass
                except Exception as error:
                    print(f"::notice::{path.name}: {error}; downloading")
            return download(url, path)

        futures = {pool.submit(get, url, path): build for build, (url, path) in jobs.items()}
        for future in concurrent.futures.as_completed(futures):
            try:
                print(future.result(), flush=True)
                fetched += 1
            except Exception as error:
                print(f"::warning::skipping build {futures[future]}: {error}")
    print(f"fetched {fetched} of {len(builds)} earlier build(s) ({', '.join(map(str, builds))}) "
          f"in {time.monotonic() - started:.1f} s into {args.out}")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
