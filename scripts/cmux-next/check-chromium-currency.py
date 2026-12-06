#!/usr/bin/env python3
"""Fails when the Chromium cmux-next ships is too old.

Reads the pinned Chromium version from scripts/cmux-next/cef-manifest.json and
the latest Chrome stable version for macOS (Google's version history API, or
--stable for tests and offline runs). The pin may be at most one stable
milestone behind: Chrome stable 157 accepts Chromium 156 or newer. Chrome's
security fixes ship in stable first; a pin two milestones behind lacks them
(the pwn.ai GPU sandbox escape, CVE-2026-106378, was fixed in 155 while cmux
shipped 154).

A pin may also carry backported fixes ("backports": ["CVE-..."]) in the
manifest; they are printed, never counted as currency.

Exit 0: current enough. Exit 1: too old. Exit 2: the check could not run.
"""
import argparse
import json
import pathlib
import sys
import urllib.request

API = "https://versionhistory.googleapis.com/v1/chrome/platforms/mac/channels/stable/versions?pageSize=1"


def parse_version(version: str) -> tuple[int, int, int, int]:
    parts = version.strip().split(".")
    if len(parts) != 4 or not all(p.isdigit() for p in parts):
        raise ValueError(f"not a Chromium version: {version!r}")
    return tuple(int(p) for p in parts)  # type: ignore[return-value]


def major(version: str) -> int:
    return parse_version(version)[0]


def latest_stable(timeout: float) -> str:
    with urllib.request.urlopen(API, timeout=timeout) as response:
        data = json.load(response)
    return data["versions"][0]["version"]


def main() -> int:
    root = pathlib.Path(__file__).resolve().parent
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--manifest", default=str(root / "cef-manifest.json"))
    parser.add_argument("--stable", help="latest Chrome stable version (default: ask Google's API)")
    parser.add_argument("--allowed-behind", type=int, default=1)
    parser.add_argument(
        "--fail-on-patch-lag",
        action="store_true",
        help="also fail when pinned on the latest milestone but behind a security point release",
    )
    parser.add_argument("--timeout", type=float, default=20)
    args = parser.parse_args()

    try:
        manifest = json.loads(pathlib.Path(args.manifest).read_text())
        pinned = manifest["chromium"]
        stable = args.stable or latest_stable(args.timeout)
        pin_v = parse_version(pinned)
        top_v = parse_version(stable)
        behind = top_v[0] - pin_v[0]
        patch_behind = behind == 0 and pin_v < top_v
        x86 = manifest.get("x86_64") if isinstance(manifest.get("x86_64"), dict) else None
        x86_pinned = x86.get("chromium") if x86 else None
        x86_v = parse_version(x86_pinned) if x86_pinned else None
    except Exception as error:  # noqa: BLE001 - report any input failure the same way
        print(f"check-chromium-currency: cannot check: {error}", file=sys.stderr)
        return 2

    backports = manifest.get("backports") or []
    patch_note = f" (patch behind on M{pin_v[0]}: {pinned} < {stable})" if patch_behind else ""
    print(
        f"pinned Chromium {pinned} ({manifest.get('version', '?')}), Chrome stable {stable}: "
        f"{max(behind, 0)} milestone(s) behind{patch_note}"
    )
    if backports:
        print("backported fixes: " + ", ".join(backports))

    failures: list[str] = []
    if behind > args.allowed_behind:
        failures.append(
            f"Chromium {pinned} is {behind} milestones behind stable {stable} "
            f"(at most {args.allowed_behind} allowed). Move the CEF fork to a newer Chromium branch."
        )
    elif patch_behind and args.fail_on_patch_lag:
        failures.append(
            f"Chromium {pinned} is patch behind stable {stable} on M{pin_v[0]}. "
            "Roll the CEF fork to pick up point-release security fixes."
        )

    if x86:
        x86_version = x86.get("version")
        if x86_version and manifest.get("version") and x86_version != manifest.get("version"):
            print(f"x86_64 pin {x86_version} differs from arm64 pin {manifest.get('version')}")
        if x86_pinned and x86_v:
            x86_behind = top_v[0] - x86_v[0]
            x86_patch_behind = x86_behind == 0 and x86_v < top_v
            x86_patch_note = (
                f" (patch behind on M{x86_v[0]}: {x86_pinned} < {stable})" if x86_patch_behind else ""
            )
            print(
                f"x86_64 Chromium {x86_pinned} ({x86_version or '?'}), Chrome stable {stable}: "
                f"{max(x86_behind, 0)} milestone(s) behind{x86_patch_note}"
            )
            if x86_behind > args.allowed_behind:
                failures.append(
                    f"x86_64 Chromium {x86_pinned} is {x86_behind} milestones behind stable {stable} "
                    f"(at most {args.allowed_behind} allowed)."
                )
            elif x86_patch_behind and args.fail_on_patch_lag:
                failures.append(
                    f"x86_64 Chromium {x86_pinned} is patch behind stable {stable} on M{x86_v[0]}."
                )

    if failures:
        for msg in failures:
            print(f"FAIL: {msg}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
