#!/usr/bin/env python3
"""Puts the three stable update feeds at files.cmux.com/stable/ back to 0.65.2.2, or back again to 2.0.0.

Only the six files next to this script, each held to the checksum below, and only over the bytes this was planned
from: any other live file stops the run before a write. `check` (the default) writes nothing.
"""
import argparse
import datetime as dt
import hashlib
import importlib.util
from pathlib import Path
import sys
import urllib.request
import xml.etree.ElementTree as ET

HERE = Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location("r2_upload", HERE.parent / "ci/upload-r2-object.py")
uploader = importlib.util.module_from_spec(spec)
spec.loader.exec_module(uploader)

# In release.yml's order: the per-architecture feeds first, the legacy feed last.
FEEDS = ("appcast-arm64.xml", "appcast-x86_64.xml", "appcast.xml")
SHA256 = {
    "0.65.2.2": {
        "appcast-arm64.xml": "3c9f03fc090b8d998083e0d955acdb029d4aecb71aa7f79cd0ec7d78739a8a9e",
        "appcast-x86_64.xml": "d41a0daf6939e6aaa7c4efede9a0019eb17c3d87d89f03be763cda28290e1b2b",
        "appcast.xml": "201aaa85bdbaaab80150c099ef8e3c7fb8e13f058858029207ed0dc182e29198",
    },
    "2.0.0": {
        "appcast-arm64.xml": "74aa5457e769117375d3e96b927d10dfad24047ac748a259a4a204ac8f03ac5e",
        "appcast-x86_64.xml": "252fec43b4baaa9a2b1b08468a0c5399523ddfd2cb2871408a3eb1c48f1245f2",
        "appcast.xml": "2f523f93fba1a4f81559d20e819e9e1a1b37cbd30090e3ea1ccf19cd2712108b",
    },
}
CACHE_CONTROL = "no-cache, no-store, must-revalidate"


def planned(version, feed):
    body = (HERE / version / feed).read_bytes()
    if hashlib.sha256(body).hexdigest() != SHA256[version][feed]:
        raise RuntimeError(f"scripts/stable-feed/{version}/{feed} is not the planned file")
    return body


def request(endpoint_url, feed, method, body=b"", headers=None):
    args = argparse.Namespace(endpoint_url=endpoint_url, bucket="cmux-binaries", key=f"stable/{feed}",
                              content_type="application/xml", cache_control=CACHE_CONTROL if method == "PUT" else "")
    date = dt.datetime.now(dt.timezone.utc).strftime("%Y%m%dT%H%M%SZ")
    signed = uploader._build_signed_request(args, body, date, method=method, extra_headers=headers)
    with uploader._open_signed_request(signed, timeout=30) as response:
        return response.read(), {k.lower(): v for k, v in response.headers.items()}


def status(url):
    # user-agent: a plain client name, the default urllib one is refused by some CDNs
    with urllib.request.urlopen(urllib.request.Request(url, method="HEAD", headers={"User-Agent": "cmux-ci"}), timeout=30) as response:
        return response.status


def run(endpoint_url, action):
    old, new = ("0.65.2.2", "2.0.0") if action == "undo" else ("2.0.0", "0.65.2.2")
    writes = []
    for feed in FEEDS:
        body = planned(new, feed)
        live, headers = request(endpoint_url, feed, "GET")
        if live == body:
            print(f"stable/{feed}: already {new}")
            continue
        if live != planned(old, feed) or not headers.get("etag"):
            raise RuntimeError(f"stable/{feed}: the live file is neither {old} nor {new}; nothing written")
        print(f"stable/{feed}: {old}, to become {new}")
        writes.append((feed, body, headers["etag"]))
    if action != "undo":
        # Every download the restored feeds name must be there; the 2.0.0 ones are known to be gone.
        for url in sorted({node.get("url") for feed in FEEDS for node in ET.fromstring(planned(new, feed)).iter("enclosure")}):
            print(f"download {url}: HTTP {status(url)}")
    if action == "check":
        print("check only: nothing written")
        return
    for feed, body, etag in writes:
        # A publication in between answers 412: stop, never write over it.
        request(endpoint_url, feed, "PUT", body, {"if-match": etag})
        if request(endpoint_url, feed, "GET")[0] != body:
            raise RuntimeError(f"stable/{feed}: read back something else")
        print(f"stable/{feed}: now {new}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--endpoint-url", required=True)
    parser.add_argument("--action", choices=("check", "restore", "undo"), default="check")
    args = parser.parse_args()
    try:
        run(args.endpoint_url, args.action)
    except (OSError, RuntimeError, ET.ParseError) as error:
        # Never print request headers or signed requests: they carry credentials.
        sys.stderr.write(f"Stable feed {args.action} stopped: {error}\n")
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
