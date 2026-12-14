#!/usr/bin/env python3
"""The DMGs of the last N stable releases before this one, the bases of a stable release's Sparkle deltas.

    previous_stable_dmgs.py --repo OWNER/REPO --tag TAG --count N --asset cmux-macos.dmg --out DIR

release.yml's "Generate Sparkle appcast" used to build every stable appcast from the new DMG alone, so every
stable update downloaded the whole DMG (hq docs/design/ship-without-update.md, "Are updates incremental?").
NIGHTLY has carried deltas since hq#13299 (appcast-with-nearest-deltas.sh). This picks the published,
non-prerelease `v*` releases older than TAG (by version; a dry run's TAG is a branch name, so it takes the
newest N), downloads each one's ASSET as DIR/<stem>-<tag>.dmg (every stable release names its DMG the same, and
generate_appcast needs one file per version), and prints how many it kept. A release without the asset is
skipped. The caller treats any failure as "no deltas": a stable release never fails for want of one.
"""
from __future__ import annotations

import argparse
import json
import re
import subprocess
import sys
from pathlib import Path

STABLE_TAG = re.compile(r"^v(\d+(?:\.\d+)*)$")


def version(tag: str) -> tuple[int, ...] | None:
    match = STABLE_TAG.match(tag)
    return tuple(int(part) for part in match.group(1).split(".")) if match else None


def select(releases: list[dict], tag: str, count: int) -> list[str]:
    """The newest COUNT stable tags strictly older than TAG (all stable tags when TAG is not one)."""
    ceiling = version(tag)
    stable = []
    for release in releases:
        name = release.get("tagName", "")
        parsed = version(name)
        if parsed is None or release.get("isDraft") or release.get("isPrerelease"):
            continue
        if ceiling is not None and parsed >= ceiling:
            continue
        stable.append((parsed, name))
    stable.sort(reverse=True)
    return [name for _, name in stable[:count]]


def gh(*args: str) -> str:
    return subprocess.run(["gh", *args], check=True, capture_output=True, text=True).stdout


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("--repo", required=True)
    parser.add_argument("--tag", required=True)
    parser.add_argument("--count", type=int, default=3)
    parser.add_argument("--asset", default="cmux-macos.dmg")
    parser.add_argument("--out", type=Path, required=True)
    args = parser.parse_args(argv)
    if args.count <= 0:
        print(0)
        return 0
    releases = json.loads(gh("release", "list", "--repo", args.repo, "--exclude-drafts", "--exclude-pre-releases",
                             "--limit", "100", "--json", "tagName,isDraft,isPrerelease"))
    args.out.mkdir(parents=True, exist_ok=True)
    stem = args.asset.removesuffix(".dmg")
    kept = 0
    # Older releases first fill the gap left by one missing its asset, up to COUNT.
    for tag in select(releases, args.tag, args.count + 3):
        if kept == args.count:
            break
        target = args.out / f"{stem}-{tag}.dmg"
        try:
            subprocess.run(["gh", "release", "download", tag, "--repo", args.repo, "--pattern", args.asset,
                            "--output", str(target), "--clobber"], check=True, capture_output=True, text=True)
        except subprocess.CalledProcessError as error:
            print(f"previous_stable_dmgs: {tag} has no {args.asset} ({error.stderr.strip()}); skipped", file=sys.stderr)
            target.unlink(missing_ok=True)
            continue
        print(f"previous_stable_dmgs: {tag} -> {target} ({target.stat().st_size} bytes)", file=sys.stderr)
        kept += 1
    print(kept)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
