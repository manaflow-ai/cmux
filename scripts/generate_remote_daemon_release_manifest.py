#!/usr/bin/env python3
"""Generate the release manifest after parallel remote-daemon builds finish."""

import json
import os
import re
import sys
import urllib.parse
from pathlib import Path


def main() -> None:
    (
        version,
        release_tag,
        repo,
        checksums_asset_name,
        checksums_path,
        manifest_path,
        entries_file,
    ) = sys.argv[1:]

    quoted_tag = urllib.parse.quote(release_tag, safe="")
    # CMUXD_REMOTE_RELEASE_BASE_URL (e.g. https://files-next.cmux.com/nightly-next) names our own feed host as
    # the download base, so a build published there needs no GitHub release (RFD 0265, GitHub Zero). Every
    # entry stays pinned by sha256 in this signed manifest, so the host is not trusted for content. Unset: the
    # GitHub release, as before. A `{build}` in it becomes the build suffix of the asset names (the feed host keeps
    # each build's set under cmuxd-remote/<build>/), so one static setting serves every build.
    base_override = os.environ.get("CMUXD_REMOTE_RELEASE_BASE_URL", "").strip().rstrip("/")
    if base_override and not base_override.startswith("https://"):
        raise SystemExit("CMUXD_REMOTE_RELEASE_BASE_URL must be an https:// URL")
    if "{build}" in base_override:
        m = re.fullmatch(r"cmuxd-remote-checksums-([0-9]+)\.txt", checksums_asset_name)
        if not m:
            raise SystemExit(f"CMUXD_REMOTE_RELEASE_BASE_URL has {{build}} but {checksums_asset_name} has no build suffix")
        base_override = base_override.replace("{build}", m.group(1))
    release_url = base_override or f"https://github.com/{repo}/releases/download/{quoted_tag}"
    checksums_url = (
        f"{release_url}/{urllib.parse.quote(checksums_asset_name, safe='')}"
    )

    entries = []
    for line in Path(entries_file).read_text(encoding="utf-8").splitlines():
        if not line.strip():
            continue
        go_os, go_arch, asset_name, sha256 = line.split("\t")
        entries.append(
            {
                "goOS": go_os,
                "goArch": go_arch,
                "assetName": asset_name,
                "downloadURL": (
                    f"{release_url}/{urllib.parse.quote(asset_name, safe='')}"
                ),
                "sha256": sha256,
            }
        )

    manifest = {
        "schemaVersion": 1,
        "appVersion": version,
        "releaseTag": release_tag,
        "releaseURL": release_url,
        "checksumsAssetName": checksums_asset_name,
        "checksumsURL": checksums_url,
        "entries": entries,
    }
    Path(manifest_path).write_text(
        json.dumps(manifest, indent=2, sort_keys=True) + "\n",
        encoding="utf-8",
    )


if __name__ == "__main__":
    if len(sys.argv) != 8:
        raise SystemExit(
            "usage: generate_remote_daemon_release_manifest.py "
            "<version> <release-tag> <repo> <checksums-asset-name> "
            "<checksums-path> <manifest-path> <entries-file>"
        )
    main()
