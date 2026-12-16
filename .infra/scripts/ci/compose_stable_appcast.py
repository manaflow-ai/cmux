#!/usr/bin/env python3
"""Compose the stable Sparkle feeds from three single-item appcasts.

Every stable install reads the legacy `appcast.xml`. Since stable ships thin
arm64 and x86_64 DMGs next to the universal one, that feed carries all three
items at one version, ordered so each installed Sparkle picks the right one:

1. universal, with `sparkle:minimumUpdateVersion` set past any real build.
   Sparkle 2.9+ drops the item; Sparkle 2.8.1 (cmux builds from June to
   August 2026) ignores the element and takes it because it comes first, so
   those installs stay universal instead of guessing an architecture.
2. arm64, with `sparkle:hardwareRequirements` arm64. Sparkle 2.9+ drops it
   only in a native Intel process; Apple silicon, Rosetta included, takes it.
3. x86_64, which a Sparkle 2.9+ Intel Mac takes once item 2 is dropped.

Sparkle selects the first item among equal versions, so the order is part of
the contract. The per-architecture feeds (`appcast-arm64.xml`,
`appcast-x86_64.xml`) keep their single item; the arm64 one also carries the
hardware requirement so an Intel process can never install it.

Usage:
  compose_stable_appcast.py --universal appcast-universal.xml \
      --arm64 appcast-arm64.xml --x86_64 appcast-x86_64.xml --out appcast.xml
"""

from __future__ import annotations

import argparse
import re
import sys
from pathlib import Path

# Higher than any CFBundleVersion cmux will ship, so Sparkle 2.9+ never offers
# the universal item to an installed app.
UNIVERSAL_MINIMUM_UPDATE_VERSION = "999999999"
SPARKLE_NS = "http://www.andymatuschak.org/xml-namespaces/sparkle"
ITEM = re.compile(r"(?P<indent>[ \t]*)<item>(?P<body>.*?)</item>", re.S)
VERSION = re.compile(r"<sparkle:version>([^<]+)</sparkle:version>")
DELTAS_BLOCK = re.compile(r"<sparkle:deltas\b[^>]*>.*?</sparkle:deltas>", re.S)
ENCLOSURE_TAG = re.compile(r"<enclosure\b[^>]*/>")
ENCLOSURE_URL = re.compile(r'<enclosure[^>]*\burl="([^"]+)"')
ED_SIGNATURE = re.compile(r'\bsparkle:edSignature="([^"]+)"')
DELTA_FROM = re.compile(r'\bsparkle:deltaFrom="([^"]+)"')


class AppcastError(Exception):
    pass


def _main_enclosure_pos(body: str) -> int:
    """Returns the index of the top-level `<enclosure` outside `<sparkle:deltas>`."""
    delta_spans = [m.span() for m in DELTAS_BLOCK.finditer(body)]
    for match in ENCLOSURE_TAG.finditer(body):
        pos = match.start()
        if not any(start <= pos < end for start, end in delta_spans):
            return pos
    raise AppcastError("appcast item has no top-level enclosure")


def single_item(xml: str, expected_dmg: str, label: str) -> re.Match[str]:
    items = list(ITEM.finditer(xml))
    if len(items) != 1:
        raise AppcastError(f"{label} appcast must hold exactly one item, found {len(items)}")
    body = items[0].group("body")
    deltas_blocks = DELTAS_BLOCK.findall(body)
    if len(deltas_blocks) > 1:
        raise AppcastError(f"{label} appcast item must hold at most one sparkle:deltas block, found {len(deltas_blocks)}")
    body_without_deltas = DELTAS_BLOCK.sub("", body)
    main_enclosures = ENCLOSURE_TAG.findall(body_without_deltas)
    urls = ENCLOSURE_URL.findall(body_without_deltas)
    if len(main_enclosures) != 1 or len(urls) != 1 or not urls[0].endswith("/" + expected_dmg):
        raise AppcastError(f"{label} appcast must enclose {expected_dmg}, found {urls}")
    if not ED_SIGNATURE.search(main_enclosures[0]):
        raise AppcastError(f"{label} appcast item has no sparkle:edSignature")
    if deltas_blocks:
        delta_enclosures = ENCLOSURE_TAG.findall(deltas_blocks[0])
        if not delta_enclosures:
            raise AppcastError(f"{label} appcast sparkle:deltas block has no enclosures")
        for delta_tag in delta_enclosures:
            delta_urls = ENCLOSURE_URL.findall(delta_tag)
            if len(delta_urls) != 1 or not delta_urls[0].endswith(".delta"):
                raise AppcastError(f"{label} appcast delta enclosure must reference a .delta asset, found {delta_urls}")
            if not DELTA_FROM.search(delta_tag):
                raise AppcastError(f"{label} appcast delta enclosure {delta_urls[0]} has no sparkle:deltaFrom")
            if not ED_SIGNATURE.search(delta_tag):
                raise AppcastError(f"{label} appcast delta enclosure {delta_urls[0]} has no sparkle:edSignature")
    if not VERSION.search(body):
        raise AppcastError(f"{label} appcast item has no sparkle:version")
    return items[0]


def with_element(item: re.Match[str], element: str) -> str:
    """Returns the item with `element` added before its top-level enclosure."""
    indent = item.group("indent")
    body = item.group("body")
    child_indent = indent + "    "
    position = _main_enclosure_pos(body)
    line_start = body.rfind("\n", 0, position) + 1
    body = body[:line_start] + f"{child_indent}{element}\n" + body[line_start:]
    return f"{indent}<item>{body}</item>"


def compose(universal: str | None, arm64: str, x86_64: str) -> tuple[str, str]:
    """Returns (legacy appcast.xml, arm64 appcast with its hardware requirement).

    When `universal` is provided, emits all three items (universal gated by
    `minimumUpdateVersion` for Sparkle 2.8.1, then arm64, then x86_64). When
    `universal` is None (split arm64 + x86_64 release), emits the two
    architecture items (arm64 with `hardwareRequirements`, then x86_64) so
    Sparkle 2.9+ selects the native DMG on every Mac.
    """
    arm64_item = single_item(arm64, "cmux-macos-arm64.dmg", "arm64")
    x86_64_item = single_item(x86_64, "cmux-macos-x86_64.dmg", "x86_64")
    requirement = "<sparkle:hardwareRequirements>arm64</sparkle:hardwareRequirements>"
    arm64_with_requirement = with_element(arm64_item, requirement)
    arm64_feed = arm64[: arm64_item.start()] + arm64_with_requirement + arm64[arm64_item.end():]

    if universal is None:
        versions = {VERSION.search(item.group("body")).group(1) for item in (arm64_item, x86_64_item)}
        if len(versions) != 1:
            raise AppcastError(f"both items must share one sparkle:version, found {sorted(versions)}")
        if SPARKLE_NS not in arm64:
            raise AppcastError("arm64 appcast does not declare the sparkle namespace")
        items = "\n".join([
            arm64_with_requirement,
            f"{x86_64_item.group('indent')}<item>{x86_64_item.group('body')}</item>",
        ])
        legacy = arm64[: arm64_item.start()] + items + arm64[arm64_item.end():]
        return legacy, arm64_feed

    universal_item = single_item(universal, "cmux-macos.dmg", "universal")
    versions = {VERSION.search(item.group("body")).group(1) for item in (universal_item, arm64_item, x86_64_item)}
    if len(versions) != 1:
        raise AppcastError(f"all three items must share one sparkle:version, found {sorted(versions)}")
    if SPARKLE_NS not in universal:
        raise AppcastError("universal appcast does not declare the sparkle namespace")

    items = "\n".join([
        with_element(
            universal_item,
            f"<sparkle:minimumUpdateVersion>{UNIVERSAL_MINIMUM_UPDATE_VERSION}</sparkle:minimumUpdateVersion>",
        ),
        arm64_with_requirement,
        f"{x86_64_item.group('indent')}<item>{x86_64_item.group('body')}</item>",
    ])
    legacy = universal[: universal_item.start()] + items + universal[universal_item.end():]
    return legacy, arm64_feed


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--universal", type=Path, required=False, default=None)
    parser.add_argument("--arm64", type=Path, required=True)
    parser.add_argument("--x86_64", type=Path, required=True)
    parser.add_argument("--out", type=Path, required=True)
    args = parser.parse_args(argv)
    try:
        legacy, arm64_feed = compose(
            args.universal.read_text(encoding="utf-8") if args.universal is not None else None,
            args.arm64.read_text(encoding="utf-8"),
            args.x86_64.read_text(encoding="utf-8"),
        )
    except AppcastError as error:
        print(f"error: {error}", file=sys.stderr)
        return 1
    args.out.write_text(legacy, encoding="utf-8")
    args.arm64.write_text(arm64_feed, encoding="utf-8")
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
