"""Publish verified public Stable feed bytes with per-key compare-and-swap."""
from __future__ import annotations

import argparse
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime, timezone
import hashlib
import importlib.util
import os
from pathlib import Path
import re
import time
import urllib.request
import xml.etree.ElementTree as ET

_spec = importlib.util.spec_from_file_location("uploader", Path(__file__).parent / "ci/upload-r2-object.py")
uploader = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(uploader)

RELEASES = "https://github.com/manaflow-ai/cmux/releases/"
LATEST = RELEASES + "latest/download/"
PUBLIC = "https://files.cmux.com/stable/"
# The compatibility feed goes last. A failed write can be resumed with the original pins.
NAMES = ("appcast-arm64.xml", "appcast-x86_64.xml", "appcast.xml")
SPARKLE = "{http://www.andymatuschak.org/xml-namespaces/sparkle}"


def require(condition, reason):
    if not condition:
        raise ValueError(reason)


def _origin(name, body=b"", etag=None):
    endpoint = os.environ["R2_ENDPOINT"]
    require(name in NAMES and re.fullmatch(r"https://[a-f0-9]{32}\.r2\.cloudflarestorage\.com", endpoint),
            "unexpected Stable destination")
    args = argparse.Namespace(endpoint_url=endpoint, bucket="cmux-binaries", key="stable/" + name,
                              content_type="application/xml", cache_control="no-cache, no-store, must-revalidate")
    now = datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%SZ")
    request = uploader._build_signed_request(args, body, now, method="PUT" if etag else "GET",
                                             extra_headers={"if-match": etag} if etag else None)
    with uploader._open_signed_request(request, timeout=12) as response:
        return response.read(), response.headers.get("ETag")


def _public(url, length=None):
    headers = {"Cache-Control": "no-cache", "User-Agent": "cmux-public-release/1"}
    if length:
        headers["Range"] = "bytes=0-0"
    with urllib.request.urlopen(urllib.request.Request(url, headers=headers), timeout=12) as response:
        if length:
            ok = (response.status == 206 and response.headers.get("Content-Range") == f"bytes 0-0/{length}"
                  or response.status == 200 and response.headers.get("Content-Length") == length)
            require(ok and response.read(1), f"DMG unavailable or wrong size: {url}")
        else:
            require(response.status == 200, f"cannot read {url}")
            return response.read()


def _items(data):
    root = ET.fromstring(data)
    items = root.findall("./channel/item")
    require(items and list(root.iter("item")) == items, "empty or ambiguous feed")
    for item in items:
        version, = item.findall(SPARKLE + "version")
        require(re.fullmatch("[1-9][0-9]*", version.text or ""), "bad Sparkle build")
        yield version.text, item


def _downloads(feeds, tag, build):
    require(set(feeds) == set(NAMES) and re.fullmatch(r"v[0-9]+(?:\.[0-9]+){2,3}", tag), "bad release or feed set")
    base = RELEASES + "download/" + tag + "/"
    # Sparkle 2.8.1 cannot filter items by architecture.
    _, first = next(_items(feeds["appcast.xml"]))
    require(first.find("enclosure").get("url") == base + "cmux-macos.dmg", "universal must be first")
    sizes = {}
    for data in feeds.values():
        for version, item in _items(data):
            enclosure, = item.findall("enclosure")
            url, size = enclosure.attrib["url"], enclosure.attrib["length"]
            require(version == str(build) and re.fullmatch(re.escape(base) + r"cmux-macos(?:-arm64|-x86_64)?\.dmg", url)
                    and re.fullmatch("[1-9][0-9]*", size) and sizes.setdefault(url, size) == size,
                    "unexpected Stable build, DMG URL or length")
    return sizes


def _plan(feeds, expected, build):
    def check(name):
        live, etag = _origin(name)
        if live == feeds[name]:
            return None
        require(etag and etag != "*" and hashlib.sha256(live).hexdigest() == expected.get(name),
                f"missing or changed R2 pin for {name}")
        require(max(int(v) for v, _ in _items(live)) < int(build), f"not newer than R2 {name}")
        return etag

    with ThreadPoolExecutor(max_workers=3) as pool:
        return dict(zip(NAMES, pool.map(check, NAMES)))


def preflight(feeds, expected, tag, build):
    """Read-only. Check the current GitHub release and all origin pins before finalization."""
    _downloads(feeds, tag, build)
    current = _public(LATEST + "appcast.xml")
    require(current == feeds["appcast.xml"] or max(int(v) for v, _ in _items(current)) < int(build),
            "not newer than GitHub latest")
    _plan(feeds, expected or {}, build)


def verify_downloads(feeds, tag, build):
    """Check tag-specific DMG URLs before switching GitHub Latest."""
    downloads = _downloads(feeds, tag, build)
    with ThreadPoolExecutor(max_workers=3) as pool:
        list(pool.map(_public, downloads, downloads.values()))


def publish(feeds, expected, tag, build):
    """After finalizing the draft, verify external URLs and publish only changed feeds."""
    start = time.monotonic()
    downloads = _downloads(feeds, tag, build)

    def verify(url):
        if url in downloads:
            _public(url, downloads[url])
        else:
            require(_public(url) == feeds[url.rsplit("/", 1)[1]], f"wrong public feed at {url}")

    with ThreadPoolExecutor(max_workers=6) as pool:
        list(pool.map(verify, [LATEST + name for name in NAMES] + list(downloads)))
        checked = time.monotonic()
        plan = _plan(feeds, expected or {}, build)
        for name, etag in plan.items():
            if etag:
                _origin(name, feeds[name], etag)
        written = time.monotonic()
        list(pool.map(verify, [PUBLIC + name for name in NAMES]))
    return {"github_verify_seconds": checked - start, "r2_cas_seconds": written - checked,
            "r2_verify_seconds": time.monotonic() - written, "feeds_written": sum(map(bool, plan.values()))}
