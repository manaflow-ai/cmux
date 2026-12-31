#!/usr/bin/env python3
"""A CmuxMobileKit catalog sentence about this device has an iPad variant.

The app runs on iPad (TARGETED_DEVICE_FAMILY 1,2), but 2026-12-17 an iPad read "Studio hasn't approved this
iPhone", "This iPhone was removed from the Mac" and 15 more: those catalog entries had one English value. A
sentence that says "this iPhone", "This iPhone", "your iPhone", "from iPhone" or "On iPhone" gets a device
variation (`"variations": {"device": {"ipad": …, "other": …}}`), as `mobile.device.name` does; iOS picks it by
the device's idiom. Not checked: the Mac's own setting names ("Allow iPhone Connections", "Let iPhones Browse
Folders", "Share Cookies and Site Data on iPhone"), which keep the Mac's words, and terminal sizing's device
names, whose iPad entries the code picks.
"""
from __future__ import annotations

import json
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SOURCES = ROOT / "cmux-next-ios" / "CmuxMobileKit" / "Sources"
THIS_DEVICE = re.compile(r"this iPhone|This iPhone|your iPhone|from iPhone|On iPhone|on iPhone\b(?! must)(?! in cmux)(?! is off)")
MAC_SETTING = re.compile(r"Allow iPhone Connections|Let iPhones|Share Cookies and Site Data on iPhone|iPhone connections")
EXEMPT_KEYS = {"mobile.terminalSizing.device.thisIPhone", "mobile.terminalSizing.device.anIPhone"}


def missing(strings: dict) -> list[str]:
    """Keys whose English says this iPhone with no iPad device variation."""
    out = []
    for key, entry in strings.items():
        english = entry.get("localizations", {}).get("en", {})
        if key in EXEMPT_KEYS or "device" in english.get("variations", {}):
            continue
        value = english.get("stringUnit", {}).get("value", key)
        if THIS_DEVICE.search(value) and not MAC_SETTING.search(value):
            out.append(key)
    return out


def test_rule() -> None:
    plain = {"localizations": {"en": {"stringUnit": {"value": "This iPhone was removed from the Mac."}}}}
    varied = {"localizations": {"en": {"variations": {"device": {"ipad": {}, "other": {}}}}}}
    setting = {"localizations": {"en": {"stringUnit": {"value": "Turn on Allow iPhone Connections on this iPhone."}}}}
    assert missing({"a": plain}) == ["a"]
    assert missing({"a": varied}) == []
    assert missing({"a": setting}) == []
    assert missing({"Always on iPhone": {}}) == ["Always on iPhone"]
    assert missing({"Share Cookies and Site Data on iPhone is off": {}}) == []


def main() -> int:
    test_rule()
    found = []
    for catalog in sorted(SOURCES.glob("*/Resources/*.xcstrings")):
        for key in missing(json.loads(catalog.read_text(encoding="utf-8"))["strings"]):
            found.append(f"{catalog.relative_to(ROOT)}: {key}")
    if found:
        print("FAIL: a sentence about this device reads iPhone on an iPad (add a device variation with an ipad value):")
        for line in found:
            print(f"  {line}")
        return 1
    print("PASS: every catalog sentence about this iPhone has an iPad variant")
    return 0


if __name__ == "__main__":
    sys.exit(main())
