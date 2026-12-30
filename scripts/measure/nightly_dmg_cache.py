#!/usr/bin/env python3
"""Shared host-level cache for immutable versioned NIGHTLY DMGs across Python measure harnesses.

Mirrors scripts/measure/nightly-dmg-cache.sh:
- Only caches versioned filenames matching ``^[A-Za-z0-9._-]+-macos-arm64-[0-9]+\\.dmg$``.
- Uses ``CMUX_NIGHTLY_DMG_CACHE_DIR``, else ``$CI_SHARED_CACHE_DIR/nightly-dmg-cache``,
  else ``/Users/Shared/cmux-build-fleet/cache/nightly-dmg-cache`` when writable.
- Downloads atomically via ``.<name>.part.<pid>`` + ``os.replace``, caps the directory at
  the 2 newest DMGs, and clones into ``dest`` with O(1) APFS ``cp -c`` (falling back to
  ``shutil.copy2``).
"""
from __future__ import annotations

import os
from pathlib import Path
import re
import shutil
import subprocess
from typing import Callable

VERSIONED_DMG_RE = re.compile(r"^[A-Za-z0-9._-]+-macos-arm64-[0-9]+\.dmg$")
FLEET_CACHE_PARENT = Path("/Users/Shared/cmux-build-fleet/cache")
DEFAULT_KEEP = 2


def resolve_cache_dir() -> Path | None:
    explicit = os.environ.get("CMUX_NIGHTLY_DMG_CACHE_DIR", "").strip()
    if explicit:
        return Path(explicit)
    shared = os.environ.get("CI_SHARED_CACHE_DIR", "").strip() or os.environ.get("CMUX_CI_CACHE_DIR", "").strip()
    if shared:
        return Path(shared) / "nightly-dmg-cache"
    if FLEET_CACHE_PARENT.is_dir() and os.access(FLEET_CACHE_PARENT, os.W_OK):
        return FLEET_CACHE_PARENT / "nightly-dmg-cache"
    return None


def _prune_old_dmgs(cache_dir: Path, keep: int) -> None:
    if keep < 1:
        return
    entries = []
    for entry in cache_dir.glob("*.dmg"):
        if entry.name.startswith("."):
            continue
        try:
            entries.append((entry.stat().st_mtime, entry))
        except FileNotFoundError:
            continue
    entries.sort(key=lambda item: item[0], reverse=True)
    for _, old in entries[keep:]:
        try:
            old.unlink()
        except FileNotFoundError:
            pass


def _copy_out(cached: Path, dest: Path) -> None:
    dest.parent.mkdir(parents=True, exist_ok=True)
    if dest.exists():
        dest.unlink()
    cp = subprocess.run(["cp", "-c", str(cached), str(dest)], capture_output=True)
    if cp.returncode != 0:
        if dest.exists():
            dest.unlink()
        shutil.copy2(cached, dest)


def download_cached_dmg(
    url: str,
    dest: Path | str,
    *,
    fetch: Callable[[str, Path], None],
    log_prefix: str = "",
    keep: int = DEFAULT_KEEP,
) -> Path:
    """Download ``url`` into ``dest``, sharing immutable versioned DMGs across runs on this host."""
    dest_path = Path(dest)
    base = Path(url.split("?", 1)[0]).name
    cache_dir = resolve_cache_dir()
    if cache_dir is not None and VERSIONED_DMG_RE.fullmatch(base):
        try:
            cache_dir.mkdir(parents=True, exist_ok=True)
            cached = cache_dir / base
            if cached.is_file() and cached.stat().st_size > 0:
                try:
                    os.utime(cached, None)
                except OSError:
                    pass
                if log_prefix:
                    print(f"{log_prefix}: dmg cache hit {cached}", flush=True)
            else:
                part = cache_dir / f".{base}.part.{os.getpid()}"
                try:
                    fetch(url, part)
                    if not (part.is_file() and part.stat().st_size > 0):
                        raise OSError(f"empty download for {base}")
                    os.replace(part, cached)
                finally:
                    try:
                        part.unlink()
                    except FileNotFoundError:
                        pass
                _prune_old_dmgs(cache_dir, keep)
            _copy_out(cached, dest_path)
            return dest_path
        except OSError:
            pass
    fetch(url, dest_path)
    return dest_path
