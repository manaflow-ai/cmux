#!/usr/bin/env python3
"""Fail closed when a shipped macOS app carries a non-production auth origin.

Release, RC, nightly, and NEXT Stable apps are all production-auth artifacts.
Their Rust resolver is the authoritative source of defaults, while this check
guards the bundle metadata against an accidental staging/local override during
packaging or identity rewriting.
"""

from __future__ import annotations

import argparse
import plistlib
import sys
from pathlib import Path
from urllib.parse import urlparse

FORBIDDEN_HOSTS = {"cmux-staging.vercel.app", "localhost", "127.0.0.1", "::1"}
# Web sign-in must be the public production site. Other production services
# intentionally use their own cmux.dev origins, so the gate only constrains
# the auth-page keys and rejects the known staging/local hosts globally.
AUTH_ORIGIN_KEYS = {"CMUX_AUTH_WWW_ORIGIN", "CMUX_WWW_ORIGIN"}


def walk(value: object, path: str = ""):
    if isinstance(value, dict):
        for key, child in value.items():
            yield from walk(child, f"{path}.{key}" if path else str(key))
    elif isinstance(value, (list, tuple)):
        for index, child in enumerate(value):
            yield from walk(child, f"{path}[{index}]")
    elif isinstance(value, str):
        yield path, value


def verify(app: Path) -> list[str]:
    plist_path = app / "Contents" / "Info.plist"
    if not plist_path.is_file():
        return [f"missing {plist_path}"]
    try:
        plist = plistlib.loads(plist_path.read_bytes())
    except Exception as error:  # pragma: no cover - plistlib supplies platform-specific errors
        return [f"cannot read {plist_path}: {error}"]

    errors: list[str] = []
    for path, value in walk(plist):
        parsed = urlparse(value)
        host = (parsed.hostname or "").lower()
        if host in FORBIDDEN_HOSTS or "cmux-staging.vercel.app" in value.lower():
            errors.append(f"{path} contains non-production auth origin {value!r}")
        key = path.rsplit(".", 1)[-1]
        if key in AUTH_ORIGIN_KEYS and value.rstrip("/") != "https://cmux.com":
            errors.append(f"{path} must be https://cmux.com, got {value!r}")
    return errors


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("app", type=Path)
    args = parser.parse_args()
    errors = verify(args.app)
    if errors:
        for error in errors:
            print(f"error: {error}", file=sys.stderr)
        return 1
    print(f"release auth origins: {args.app}: OK")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
