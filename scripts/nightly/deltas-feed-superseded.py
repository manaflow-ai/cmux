#!/usr/bin/env python3
"""Pre-check whether the live nightly-next appcast already serves a newer build.

build-nightly-deltas runs post-publish on nightly-only Macs: it downloads the ~700 MB
variant DMG, runs BinaryDelta (~4-5 min), uploads ~90 MB of prebuilt deltas, and only
then runs nightly_deltas_yield.py, which skips the deltas whenever the live feed already
serves a newer build. Running this 1-second check right after sparse checkout skips all
download/build/upload work when the build is already superseded on the live feed.

Fails open (superseded=false) on any network, parse, or argument issue so valid deltas
are never dropped. Writes superseded=true|false to $GITHUB_OUTPUT.
"""
from __future__ import annotations

import argparse
import os
import sys
import urllib.error
import urllib.request
import xml.etree.ElementTree as ET


def newest_build(feed_xml: str) -> int | None:
    """Return the first <item> sparkle:version as an int, or None when unreadable."""
    try:
        root = ET.fromstring(feed_xml)
    except ET.ParseError:
        return None
    for item in root.iter():
        if item.tag.rsplit("}", 1)[-1] != "item":
            continue
        for child in item:
            if child.tag.rsplit("}", 1)[-1] == "version":
                text = (child.text or "").strip()
                if text.isdigit():
                    return int(text)
        return None
    return None


def fetch_feed(url: str, timeout: float = 15.0) -> str | None:
    req = urllib.request.Request(url, headers={"User-Agent": "cmux-nightly-deltas/1"})
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            return resp.read().decode("utf-8", errors="replace")
    except (OSError, urllib.error.URLError, ValueError):
        return None


def is_superseded(build: int, feed_xml: str | None) -> tuple[bool, int | None]:
    if not feed_xml:
        return False, None
    live = newest_build(feed_xml)
    if live is not None and live > build:
        return True, live
    return False, live


def write_output(superseded: bool) -> None:
    out_path = os.environ.get("GITHUB_OUTPUT", "")
    line = f"superseded={'true' if superseded else 'false'}\n"
    if out_path:
        with open(out_path, "a", encoding="utf-8") as fh:
            fh.write(line)
    else:
        sys.stdout.write(line)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Check if a newer build is already on the live Sparkle feed.")
    parser.add_argument("--build", required=True, help="Numeric Sparkle build version of this run")
    parser.add_argument("--feed", required=True, help="Live appcast XML URL")
    parser.add_argument("--timeout", type=float, default=15.0, help="HTTP timeout in seconds")
    args = parser.parse_args(argv)

    if not args.build.strip().isdigit():
        print(f"deltas-feed-superseded: non-numeric build {args.build!r}; continuing", flush=True)
        write_output(False)
        return 0

    build = int(args.build.strip())
    xml_text = fetch_feed(args.feed, timeout=args.timeout)
    superseded, live = is_superseded(build, xml_text)
    if superseded:
        print(
            f"deltas-feed-superseded: live feed already serves build {live} (> {build}); "
            "skipping variant download and delta prebuild",
            flush=True,
        )
    elif live is None:
        print(f"deltas-feed-superseded: could not read live feed {args.feed}; continuing", flush=True)
    else:
        print(f"deltas-feed-superseded: live feed serves build {live} (<= {build}); continuing", flush=True)
    write_output(superseded)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
