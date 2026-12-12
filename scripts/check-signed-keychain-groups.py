#!/usr/bin/env python3
"""Fail when a signed app lacks a keychain access group its entitlements request.

    scripts/check-signed-keychain-groups.py <requested.entitlements> <signed.entitlements> [--require GROUP ...]

The cmux, RC and NIGHTLY sign-in session is shared through
7WLXT3NR37.com.cmuxterm.app.shared (cmux-cloud-config SHARED_ACCESS_GROUP). A
signature without that group cannot read the shared item, so an update would
sign the person out. Release signing runs this on the app it just signed; the
check reads both plists itself (XML or binary).
"""
import argparse
import plistlib
import sys

KEY = "keychain-access-groups"


def groups(path):
    with open(path, "rb") as handle:
        data = handle.read()
    # `codesign -d --entitlements :-` may prefix a blob header on old macOS.
    start = data.find(b"<?xml")
    if start > 0:
        data = data[start:]
    if not data.strip():
        return []
    value = plistlib.loads(data).get(KEY) or []
    return [group for group in value if isinstance(group, str)]


def main(argv=None):
    parser = argparse.ArgumentParser()
    parser.add_argument("requested")
    parser.add_argument("signed")
    parser.add_argument("--require", action="append", default=[])
    args = parser.parse_args(argv)
    wanted = groups(args.requested) + args.require
    signed = set(groups(args.signed))
    missing = [group for group in dict.fromkeys(wanted) if group not in signed]
    if missing:
        for group in missing:
            print(f"error: signed app lacks keychain access group {group}; "
                  "the shared sign-in session would not survive an update", file=sys.stderr)
        return 1
    print(f"keychain access groups present: {', '.join(sorted(signed)) or '(none requested)'}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
