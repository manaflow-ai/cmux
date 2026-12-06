#!/usr/bin/env python3
"""Warns when cmux-next's pinned Chromium is more than one stable release behind Chrome.

cmux-next ships its own Chromium (the CEF fork pinned in
scripts/cmux-next/cef-manifest.json, field "chromium"). Chrome's stable channel
gets a new major release every two weeks (starting Chrome 153, September 2026),
with weekly security point releases in between, and most security fixes ship
only on the newest one. This check compares the pinned major (and reports
same-major security patch lag) with the newest Chrome stable for macOS (Google's
Version History API) and fails when the pin is more than ``--max-behind`` majors
behind (default 1: the newest stable or the one before it passes), or when
``--fail-on-patch-lag`` is passed and a same-major security patch is missing.

    python3 scripts/cmux-next/chromium_staleness.py [--manifest PATH]
        [--max-behind N] [--fail-on-patch-lag] [--stable-json PATH]

Exit codes: 0 current enough, 1 stale (report on stdout), 3 the stable version
could not be read (network; reported, the workflow treats it as no verdict).
The workflow (.github/workflows/cmux-next-chromium-staleness.yml) keeps one
issue up to date instead of a red check. The fix is a fork rebase and a new
pin (plans/cmux-next/browser.md, "Chromium security updates"), never a change
here.
"""
from __future__ import annotations

import argparse
import json
import re
import sys
import urllib.request
from pathlib import Path

STABLE_URL = (
    "https://versionhistory.googleapis.com/v1/chrome/platforms/mac/channels/stable/versions"
    "?pageSize=20"
)
DEFAULT_MANIFEST = Path(__file__).resolve().parent / "cef-manifest.json"
CEF_MAJOR_RE = re.compile(r"^cef-(\d+)\.")


def parse_version(text: str) -> tuple[int, int, int, int]:
    if not isinstance(text, str):
        raise ValueError(f"not a Chromium version: {text!r}")
    parts = text.strip().split(".")
    if len(parts) != 4 or not all(p.isascii() and p.isdigit() for p in parts):
        raise ValueError(f"not a Chromium version: {text!r}")
    return tuple(int(p) for p in parts)  # type: ignore[return-value]


def parse_cef_major(text: str) -> int | None:
    if not isinstance(text, str):
        return None
    match = CEF_MAJOR_RE.match(text.strip())
    return int(match.group(1)) if match else None


def newest_stable(payload: dict) -> str:
    """The highest version in a Version History API answer."""
    versions = [v["version"] for v in payload.get("versions", []) if "version" in v]
    if not versions:
        raise ValueError("the stable channel lists no versions")
    return max(versions, key=parse_version)


def verdict(
    pinned: str, stable: str, max_behind: int = 1, fail_on_patch_lag: bool = False
) -> tuple[bool, str]:
    """(stale, report) for a pinned Chromium against the newest Chrome stable."""
    pin, top = parse_version(pinned), parse_version(stable)
    behind = top[0] - pin[0]
    if behind > max_behind:
        return True, (
            f"cmux-next pins Chromium {pinned}, {behind} stable releases behind Chrome "
            f"{stable} (allowed: {max_behind}). Security fixes since Chromium {pin[0]} "
            f"are not in cmux-next's browser."
        )
    if behind == 0 and pin < top:
        return fail_on_patch_lag, (
            f"cmux-next pins Chromium {pinned}: same stable major as Chrome {stable}, "
            f"but behind on security patch releases ({pinned} < {stable})."
        )
    if behind > 0 and fail_on_patch_lag:
        return True, (
            f"cmux-next pins Chromium {pinned}, {behind} stable release behind Chrome "
            f"{stable} (strict patch-lag check failed)."
        )
    if behind <= 0:
        note = "the newest stable major"
    else:
        note = f"{behind} stable release behind Chrome {stable}, within the allowed {max_behind}"
    return False, f"cmux-next pins Chromium {pinned}: {note}."


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--manifest", type=Path, default=DEFAULT_MANIFEST)
    parser.add_argument("--max-behind", type=int, default=1)
    parser.add_argument(
        "--fail-on-patch-lag",
        action="store_true",
        help="report stale whenever the pinned Chromium is older than latest Chrome stable (major or patch)",
    )
    parser.add_argument("--stable-json", type=Path, help="a saved API answer (tests)")
    args = parser.parse_args(argv)

    try:
        manifest = json.loads(args.manifest.read_text())
        if not isinstance(manifest, dict):
            raise ValueError("manifest is not a JSON object")
        pinned = manifest["chromium"]
        parse_version(pinned)
        x86 = manifest.get("x86_64")
        if x86 is not None and not isinstance(x86, dict):
            raise ValueError("manifest x86_64 entry is not a JSON object")
        x86_pinned = None
        x86_major = None
        if x86 is not None:
            if "chromium" in x86 and x86["chromium"] is not None:
                x86_pinned = x86["chromium"]
                parse_version(x86_pinned)
            elif x86.get("version"):
                x86_major = parse_cef_major(x86["version"])
        if args.stable_json:
            payload = json.loads(args.stable_json.read_text())
        else:
            req = urllib.request.Request(STABLE_URL, headers={"User-Agent": "cmux-chromium-staleness"})
            with urllib.request.urlopen(req, timeout=30) as resp:
                payload = json.load(resp)
        stable = newest_stable(payload)
    except Exception as error:  # noqa: BLE001: any failure here is "no verdict"
        print(f"cannot read the Chrome stable version: {error}")
        return 3
    stale, report = verdict(pinned, stable, args.max_behind, fail_on_patch_lag=args.fail_on_patch_lag)
    parts = [report]
    if x86 is not None:
        x86_ver = x86.get("version")
        if x86_ver and manifest.get("version") and x86_ver != manifest.get("version"):
            parts.append(f"x86_64 pin {x86_ver} differs from arm64 pin {manifest.get('version')}.")
        if x86_pinned is not None:
            x86_stale, x86_report = verdict(
                x86_pinned, stable, args.max_behind, fail_on_patch_lag=args.fail_on_patch_lag
            )
            parts.append(f"x86_64: {x86_report}")
            stale = stale or x86_stale
        elif x86_major is not None:
            top = parse_version(stable)
            x86_behind = top[0] - x86_major
            if x86_behind > args.max_behind or (args.fail_on_patch_lag and x86_behind > 0):
                parts.append(
                    f"x86_64 pin {x86_ver} (M{x86_major}) is {x86_behind} stable releases behind Chrome {stable}."
                )
                stale = True
    # Keep stdout single-line so GitHub Actions ::warning annotations never truncate later lines.
    print(" ".join(parts))
    return 1 if stale else 0


if __name__ == "__main__":
    sys.exit(main())
