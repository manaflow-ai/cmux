#!/usr/bin/env python3
"""The DMGs of the last N stable releases before this one, the bases of a stable release's Sparkle deltas.

    previous_stable_dmgs.py --repo OWNER/REPO --tag TAG --count N --asset cmux-macos.dmg --out DIR

release.yml's "Generate Sparkle appcast" used to build every stable appcast from the new DMG alone, so every
stable update downloaded the whole DMG. This picks the published, non-prerelease `v*` releases older than TAG
(by version; a dry run's TAG is a branch name, so it takes the newest N), downloads each one's ASSET in
parallel as DIR/<stem>-<tag>.dmg (every stable release names its DMG the same, and generate_appcast needs one
file per version), and prints how many it kept. A release without the asset is skipped and filled from older
candidates. The caller treats any failure as "no deltas": a stable release never fails for want of one.
"""
from __future__ import annotations

import argparse
from concurrent.futures import ThreadPoolExecutor
import json
import re
import subprocess
import sys
from pathlib import Path

STABLE_TAG = re.compile(r"^v(\d+(?:\.\d+)*)$")
DEFAULT_WORKERS = 4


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


def download_release_asset(repo: str, tag: str, asset: str, target: Path) -> tuple[bool, int, str]:
    """Download one release's ASSET to TARGET. Returns (ok, byte_size, error_message)."""
    try:
        subprocess.run(
            ["gh", "release", "download", tag, "--repo", repo, "--pattern", asset,
             "--output", str(target), "--clobber"],
            check=True,
            capture_output=True,
            text=True,
        )
    except subprocess.CalledProcessError as error:
        target.unlink(missing_ok=True)
        return False, 0, (error.stderr or "").strip()
    return True, target.stat().st_size, ""


def fetch_dmgs(
    repo: str,
    candidates: list[str],
    count: int,
    asset: str,
    out: Path,
    workers: int = DEFAULT_WORKERS,
    downloader=download_release_asset,
) -> int:
    """Download up to COUNT DMGs in parallel waves, preserving newest-first priority on misses."""
    out.mkdir(parents=True, exist_ok=True)
    stem = asset.removesuffix(".dmg")
    kept = 0
    cursor = 0
    max_workers = max(1, workers)
    while kept < count and cursor < len(candidates):
        needed = count - kept
        wave = candidates[cursor : cursor + needed]
        cursor += len(wave)
        wave_workers = min(max_workers, len(wave))
        if wave_workers == 1:
            results = [
                (tag, out / f"{stem}-{tag}.dmg", downloader(repo, tag, asset, out / f"{stem}-{tag}.dmg"))
                for tag in wave
            ]
        else:
            with ThreadPoolExecutor(max_workers=wave_workers) as pool:
                futures = [
                    (tag, out / f"{stem}-{tag}.dmg", pool.submit(downloader, repo, tag, asset, out / f"{stem}-{tag}.dmg"))
                    for tag in wave
                ]
                results = [(tag, target, future.result()) for tag, target, future in futures]
        for tag, target, (ok, size, err) in results:
            if not ok:
                print(f"previous_stable_dmgs: {tag} has no {asset} ({err}); skipped", file=sys.stderr)
                continue
            print(f"previous_stable_dmgs: {tag} -> {target} ({size} bytes)", file=sys.stderr)
            kept += 1
    return kept


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("--repo", required=True)
    parser.add_argument("--tag", required=True)
    parser.add_argument("--count", type=int, default=3)
    parser.add_argument("--asset", default="cmux-macos.dmg")
    parser.add_argument("--out", type=Path, required=True)
    parser.add_argument("--workers", type=int, default=DEFAULT_WORKERS)
    args = parser.parse_args(argv)
    if args.count <= 0:
        print(0)
        return 0
    releases = json.loads(gh("release", "list", "--repo", args.repo, "--exclude-drafts", "--exclude-pre-releases",
                             "--limit", "100", "--json", "tagName,isDraft,isPrerelease"))
    # Older releases first fill the gap left by one missing its asset, up to COUNT.
    candidates = select(releases, args.tag, args.count + 3)
    kept = fetch_dmgs(args.repo, candidates, args.count, args.asset, args.out, workers=args.workers)
    print(kept)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
