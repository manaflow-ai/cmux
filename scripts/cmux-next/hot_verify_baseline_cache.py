#!/usr/bin/env python3
"""Persistent local (and optional remote hook) cache for NIGHTLY `before` baselines in hot-verify.py.

When multiple PR looks run against the same NIGHTLY build, the `before` side (NIGHTLY.app before the
PR change goes in) captures the exact same baseline screenshots, paired step shots, and flow video/shots.
Caching verified `before` baselines keyed by `(nightly_sha, app_version, flow/suite/route/steps,
theme_mode, engine, kit_mode, display_scale/geometry, window_size, schema_version)` lets subsequent
looks skip launching/driving the `before` NIGHTLY copy and run `after` ONLY.

Safety guarantees:
- Never reuses a baseline if `nightly_sha` is missing, unknown, dirty, or non-40-hex.
- Never reuses a baseline when `--fresh-before`, `CMUX_HOT_VERIFY_BASELINE_CACHE=0`, `--readback`,
  or a mutated base (`ffi_baseline` / custom base) is active.
- Only populates the cache when `before` completely succeeded with zero errors/load failures,
  valid non-empty PNGs (IHDR + IDAT + IEND), distinct light/dark theme pixels, and valid flow artifacts.
- Writes atomically via temp staging directory + atomic rename under advisory flock so concurrent or
  crashed looks never corrupt the cache.
- Verifies every expected file's existence, size, SHA-256, and PNG structure before restoring; any
  corruption or incomplete entry triggers safe removal and automatic fallback to a fresh `before` run.
- Bounds disk usage via TTL + LRU pruning over entries and distinct NIGHTLY SHAs.
"""

from __future__ import annotations

import contextlib
import ctypes
import ctypes.util
import dataclasses
import fcntl
import hashlib
import json
import os
import re
import shlex
import shutil
import struct
import subprocess
import sys
import tempfile
import time
from pathlib import Path
from typing import Any, Callable, Mapping, Sequence

SCHEMA_VERSION = 1

ENV_ENABLED = "CMUX_HOT_VERIFY_BASELINE_CACHE"
ENV_CACHE_DIR = "CMUX_HOT_VERIFY_BASELINE_CACHE_DIR"
ENV_MAX_NIGHTLIES = "CMUX_HOT_VERIFY_BASELINE_CACHE_MAX_NIGHTLIES"
ENV_MAX_ENTRIES = "CMUX_HOT_VERIFY_BASELINE_CACHE_MAX_ENTRIES"
ENV_TTL_SECONDS = "CMUX_HOT_VERIFY_BASELINE_CACHE_TTL_S"
ENV_WINDOW_SIZE = "CMUX_HOT_VERIFY_BASELINE_WINDOW_SIZE"
ENV_REMOTE_PULL_CMD = "CMUX_HOT_VERIFY_BASELINE_CACHE_PULL_CMD"
ENV_REMOTE_PUSH_CMD = "CMUX_HOT_VERIFY_BASELINE_CACHE_PUSH_CMD"

DEFAULT_MAX_NIGHTLIES = 6
DEFAULT_MAX_ENTRIES = 64
DEFAULT_TTL_SECONDS = 7 * 86400
STALE_TMP_SECONDS = 3600
REMOTE_HOOK_TIMEOUT_S = 60

SHA40_RE = re.compile(r"^[0-9a-f]{40}$")
PNG_MAGIC = b"\x89PNG\r\n\x1a\n"
MANIFEST_FILE = "manifest.json"
LAST_USED_FILE = "last_used.json"
FILES_SUBDIR = "files"

_FALSEY = frozenset({"0", "false", "no", "off", "disable", "disabled"})


def cache_enabled(env: Mapping[str, str] | None = None) -> bool:
    """Whether the NIGHTLY baseline cache is enabled by environment (default True)."""
    source = os.environ if env is None else env
    raw = str(source.get(ENV_ENABLED, "")).strip().lower()
    if not raw:
        return True
    return raw not in _FALSEY


def _env_int(name: str, default: int, env: Mapping[str, str] | None = None, *, minimum: int = 0) -> int:
    source = os.environ if env is None else env
    raw = str(source.get(name, "")).strip()
    if not raw:
        return default
    try:
        parsed = int(raw)
    except ValueError:
        return default
    return max(minimum, parsed)


def default_cache_dir(env: Mapping[str, str] | None = None) -> Path:
    """Resolve the persistent NIGHTLY baseline cache directory."""
    source = os.environ if env is None else env
    override = str(source.get(ENV_CACHE_DIR, "")).strip()
    if override:
        return Path(override).expanduser()
    return Path.home() / ".cache" / "cmux-hot-verify" / "baselines"


def validate_nightly_sha(raw: str | None) -> tuple[str | None, str | None]:
    """Validate that RAW is a clean, full 40-char hex git SHA.

    Returns (normalized_sha, None) when valid, or (None, bypass_reason) when invalid/missing/dirty.
    """
    if raw is None:
        return None, "missing-nightly-sha"
    text = str(raw).strip()
    if not text:
        return None, "missing-nightly-sha"
    lowered = text.lower()
    if "dirty" in lowered or "+" in lowered or lowered == "unknown":
        return None, "dirty-nightly-sha" if "dirty" in lowered else "invalid-nightly-sha"
    if not SHA40_RE.fullmatch(lowered):
        return None, "invalid-nightly-sha"
    return lowered, None


def bypass_reason(
    *,
    nightly_sha: str | None,
    fresh_before: bool = False,
    readback: bool = False,
    ffi_baseline: Any = False,
    custom_base: bool = False,
    env: Mapping[str, str] | None = None,
) -> str | None:
    """Return a short bypass reason if this look must NOT use the baseline cache, else None."""
    if fresh_before:
        return "fresh-before"
    if not cache_enabled(env):
        return "disabled"
    if readback:
        return "readback"
    if ffi_baseline:
        return "ffi-baseline"
    if custom_base:
        return "custom-base"
    _, sha_err = validate_nightly_sha(nightly_sha)
    if sha_err is not None:
        return sha_err
    return None


def canonical_json(obj: Any) -> str:
    """Deterministic compact JSON encoding for hashing."""
    return json.dumps(obj, sort_keys=True, separators=(",", ":"), ensure_ascii=True, default=str)


def canonical_hash(obj: Any) -> str:
    """SHA-256 hex digest of OBJ's canonical JSON representation."""
    return hashlib.sha256(canonical_json(obj).encode("utf-8")).hexdigest()


def file_sha256(path: Path) -> str:
    """Compute SHA-256 hex digest of a file on disk."""
    digest = hashlib.sha256()
    with open(path, "rb") as handle:
        while True:
            chunk = handle.read(65536)
            if not chunk:
                break
            digest.update(chunk)
    return digest.hexdigest()


def png_info(path: Path) -> dict[str, Any] | None:
    """Verify PATH is a structurally valid non-empty PNG (IHDR + IDAT + IEND) and return metrics.

    Returns {"width", "height", "size", "pixel_sha256"} or None if invalid/corrupt/unreadable.
    """
    try:
        data = path.read_bytes()
    except OSError:
        return None
    if len(data) < 33 or not data.startswith(PNG_MAGIC):
        return None
    at = 8
    ihdr_size: tuple[int, int] | None = None
    has_idat = False
    has_iend = False
    pixel_digest = hashlib.sha256()
    total = len(data)
    while at + 12 <= total:
        length = int.from_bytes(data[at:at + 4], "big")
        tag = data[at + 4:at + 8]
        chunk_start = at + 8
        chunk_end = chunk_start + length
        next_at = chunk_end + 4  # include CRC
        if next_at > total:
            return None
        chunk = data[chunk_start:chunk_end]
        if tag == b"IHDR":
            if length != 13:
                return None
            width, height = struct.unpack(">II", chunk[:8])
            if width <= 0 or height <= 0:
                return None
            ihdr_size = (width, height)
        elif tag == b"IDAT":
            has_idat = True
            pixel_digest.update(chunk)
        elif tag == b"IEND":
            has_iend = True
            break
        at = next_at
    if ihdr_size is None or not has_idat or not has_iend:
        return None
    return {
        "width": ihdr_size[0],
        "height": ihdr_size[1],
        "size": total,
        "pixel_sha256": pixel_digest.hexdigest(),
    }


def _parse_window_size(raw: str | Sequence[int] | None) -> list[int] | str:
    if isinstance(raw, (list, tuple)) and len(raw) == 2:
        try:
            w, h = int(raw[0]), int(raw[1])
            if w > 0 and h > 0:
                return [w, h]
        except (TypeError, ValueError):
            pass
        return "default"
    if isinstance(raw, str):
        text = raw.strip().lower()
        match = re.fullmatch(r"(\d+)\s*x\s*(\d+)", text)
        if match:
            w, h = int(match.group(1)), int(match.group(2))
            if w > 0 and h > 0:
                return [w, h]
        if text:
            return text
    return "default"


def _macos_display_scale() -> float | None:
    """Query main display backing scale factor via CoreGraphics on macOS, or None when unavailable."""
    if sys.platform != "darwin":
        return None
    found = ctypes.util.find_library("CoreGraphics")
    if not found:
        return None
    try:
        cg = ctypes.CDLL(found)
        cg.CGMainDisplayID.restype = ctypes.c_uint32
        cg.CGDisplayCopyDisplayMode.argtypes = [ctypes.c_uint32]
        cg.CGDisplayCopyDisplayMode.restype = ctypes.c_void_p
        cg.CGDisplayModeGetPixelWidth.argtypes = [ctypes.c_void_p]
        cg.CGDisplayModeGetPixelWidth.restype = ctypes.c_size_t
        cg.CGDisplayModeGetWidth.argtypes = [ctypes.c_void_p]
        cg.CGDisplayModeGetWidth.restype = ctypes.c_size_t
        cg.CGDisplayModeRelease.argtypes = [ctypes.c_void_p]
        cg.CGDisplayModeRelease.restype = None
        did = cg.CGMainDisplayID()
        mode = cg.CGDisplayCopyDisplayMode(did)
        if not mode:
            return None
        try:
            px_w = int(cg.CGDisplayModeGetPixelWidth(mode))
            pt_w = int(cg.CGDisplayModeGetWidth(mode))
        finally:
            cg.CGDisplayModeRelease(mode)
        if px_w > 0 and pt_w > 0:
            return round(px_w / pt_w, 2)
    except (OSError, AttributeError, ValueError):
        return None
    return None


def detect_display_geometry(
    *,
    main_display_points_fn: Callable[[], tuple[float, float] | None] | None = None,
    display_scale: float | None = None,
    window_size: str | Sequence[int] | None = None,
    env: Mapping[str, str] | None = None,
) -> dict[str, Any]:
    """Capture display dimensions, backing scale, and window size for cache keying."""
    points = None
    if main_display_points_fn is not None:
        with contextlib.suppress(Exception):
            raw_pts = main_display_points_fn()
            if raw_pts and len(raw_pts) == 2 and raw_pts[0] > 0 and raw_pts[1] > 0:
                points = [round(float(raw_pts[0]), 2), round(float(raw_pts[1]), 2)]
    scale = display_scale
    if scale is None:
        scale = _macos_display_scale()
    elif scale is not None:
        scale = round(float(scale), 2)
    source = os.environ if env is None else env
    effective_window = window_size if window_size is not None else source.get(ENV_WINDOW_SIZE)
    return {
        "display_points": points,
        "display_scale": scale,
        "window_size": _parse_window_size(effective_window),
    }


def _slugify(label: str | None) -> str:
    raw = re.sub(r"[^a-z0-9._-]+", "-", str(label or "").strip().lower()).strip("-._")
    return (raw[:32].rstrip("-._")) or "default"


def _safe_rel_path(rel: str) -> Path | None:
    """Validate that REL is a clean relative path with no traversal or absolute components."""
    if not isinstance(rel, str) or not rel or rel.startswith("/") or "\\" in rel:
        return None
    path = Path(rel)
    if path.is_absolute() or any(part in ("", ".", "..") for part in path.parts):
        return None
    return path


@dataclasses.dataclass(frozen=True)
class BaselineCacheKey:
    """Deterministic key identifying a reusable NIGHTLY `before` baseline."""

    key: str
    nightly_sha: str
    digest: str
    payload: dict[str, Any]

    def entry_dir(self, cache_root: Path) -> Path:
        return cache_root / self.nightly_sha / self.key


def build_cache_key(
    *,
    nightly_sha: str,
    app_version: str = "",
    flow_id: str | None = None,
    suite_name: str | None = None,
    fixture_digest: str | None = None,
    route_id: str | None = None,
    route_steps: Sequence[Any] = (),
    paired: bool = False,
    paired_steps: Sequence[Any] = (),
    flow_steps: Sequence[Any] = (),
    flow_cleanup: Sequence[Any] = (),
    want_flow_video: bool = False,
    kit_mode: bool = False,
    state_sha: str = "",
    engine: str = "webkit",
    theme_mode: str = "light+dark",
    themes: Mapping[str, str] | None = None,
    display_scale: float | None = None,
    display_points: Sequence[float] | None = None,
    window_size: str | Sequence[int] | None = None,
    schema_version: int = SCHEMA_VERSION,
) -> BaselineCacheKey:
    """Build a deterministic cache key from all inputs that influence `before` screenshots/video."""
    clean_sha, err = validate_nightly_sha(nightly_sha)
    if err is not None or clean_sha is None:
        raise ValueError(f"cannot build baseline cache key: {err} ({nightly_sha!r})")
    norm_points = (
        [round(float(display_points[0]), 2), round(float(display_points[1]), 2)]
        if display_points and len(display_points) == 2
        else None
    )
    norm_scale = round(float(display_scale), 2) if display_scale is not None else None
    payload: dict[str, Any] = {
        "schema_version": int(schema_version),
        "nightly_sha": clean_sha,
        "app_version": str(app_version or ""),
        "flow_id": str(flow_id or ""),
        "suite_name": str(suite_name or ""),
        "fixture_digest": str(fixture_digest or ""),
        "route_id": str(route_id or ""),
        "route_steps_sha": canonical_hash(list(route_steps)) if route_steps else "",
        "paired": bool(paired),
        "paired_steps_sha": canonical_hash(list(paired_steps)) if paired and paired_steps else "",
        "flow_steps_sha": canonical_hash(list(flow_steps)) if flow_steps else "",
        "flow_cleanup_sha": canonical_hash(list(flow_cleanup)) if flow_cleanup else "",
        "want_flow_video": bool(want_flow_video),
        "kit_mode": bool(kit_mode),
        "state_sha": str(state_sha or ""),
        "engine": str(engine or "webkit"),
        "theme_mode": str(theme_mode or "light+dark"),
        "themes": {str(k): str(v) for k, v in sorted((themes or {}).items())},
        "display_scale": norm_scale,
        "display_points": norm_points,
        "window_size": _parse_window_size(window_size),
    }
    digest = canonical_hash(payload)
    slug = _slugify(flow_id or suite_name or route_id or "default")
    return BaselineCacheKey(
        key=f"{slug}-{digest[:32]}",
        nightly_sha=clean_sha,
        digest=digest,
        payload=payload,
    )


@dataclasses.dataclass
class RestoreResult:
    hit: bool
    source: str | None = None
    restored_files: list[str] = dataclasses.field(default_factory=list)
    metadata: dict[str, Any] = dataclasses.field(default_factory=dict)
    corrupt_reason: str | None = None
    restore_ms: float = 0.0


@dataclasses.dataclass
class StoreResult:
    stored: bool
    stored_files: list[str] = dataclasses.field(default_factory=list)
    skip_reason: str | None = None
    pruned: dict[str, int] | None = None


def _write_json_atomic(target: Path, payload: Mapping[str, Any]) -> None:
    target.parent.mkdir(parents=True, exist_ok=True)
    partial: Path | None = None
    try:
        with tempfile.NamedTemporaryFile(
            mode="w",
            encoding="utf-8",
            dir=target.parent,
            prefix=f".{target.name}.",
            delete=False,
        ) as handle:
            partial = Path(handle.name)
            handle.write(json.dumps(payload, indent=2, sort_keys=True) + "\n")
        os.replace(partial, target)
    finally:
        if partial is not None:
            partial.unlink(missing_ok=True)


def _read_json(path: Path) -> dict[str, Any] | None:
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return None
    return data if isinstance(data, dict) else None


def _quarantine_and_remove(entry_dir: Path) -> None:
    """Safely remove a broken/expired cache directory via atomic rename before rmtree."""
    if not entry_dir.exists():
        return
    try:
        trash = entry_dir.parent / f".trash-{entry_dir.name}-{os.getpid()}-{int(time.time() * 1000)}"
        os.rename(entry_dir, trash)
        shutil.rmtree(trash, ignore_errors=True)
    except OSError:
        shutil.rmtree(entry_dir, ignore_errors=True)


def _run_remote_hook(
    cmd_template: str,
    *,
    key: BaselineCacheKey,
    target_dir: Path,
    timeout: int = REMOTE_HOOK_TIMEOUT_S,
) -> bool:
    """Run an optional shell/argv remote pull/push hook; fail-open returning True on exit 0."""
    try:
        argv = [
            part.format(
                key=key.key,
                digest=key.digest,
                nightly_sha=key.nightly_sha,
                entry_dir=str(target_dir),
            )
            for part in shlex.split(cmd_template)
        ]
    except (ValueError, KeyError):
        return False
    if not argv:
        return False
    env = {
        **os.environ,
        "CMUX_BASELINE_CACHE_KEY": key.key,
        "CMUX_BASELINE_CACHE_DIGEST": key.digest,
        "CMUX_BASELINE_CACHE_NIGHTLY_SHA": key.nightly_sha,
        "CMUX_BASELINE_CACHE_ENTRY_DIR": str(target_dir),
    }
    try:
        done = subprocess.run(argv, env=env, capture_output=True, text=True, timeout=timeout)
        return done.returncode == 0
    except (OSError, subprocess.SubprocessError):
        return False


class BaselineCache:
    """Persistent atomic cache of NIGHTLY `before` baselines with integrity verification and LRU pruning."""

    def __init__(
        self,
        cache_dir: Path | str | None = None,
        *,
        max_nightlies: int | None = None,
        max_entries: int | None = None,
        ttl_seconds: int | None = None,
        remote_pull: Callable[[BaselineCacheKey, Path], bool] | None = None,
        remote_push: Callable[[BaselineCacheKey, Path], bool] | None = None,
        now_fn: Callable[[], float] = time.time,
        env: Mapping[str, str] | None = None,
    ) -> None:
        source = os.environ if env is None else env
        self.cache_dir = Path(cache_dir).expanduser() if cache_dir is not None else default_cache_dir(source)
        self.max_nightlies = (
            max(1, int(max_nightlies))
            if max_nightlies is not None
            else _env_int(ENV_MAX_NIGHTLIES, DEFAULT_MAX_NIGHTLIES, source, minimum=1)
        )
        self.max_entries = (
            max(1, int(max_entries))
            if max_entries is not None
            else _env_int(ENV_MAX_ENTRIES, DEFAULT_MAX_ENTRIES, source, minimum=1)
        )
        self.ttl_seconds = (
            max(0, int(ttl_seconds))
            if ttl_seconds is not None
            else _env_int(ENV_TTL_SECONDS, DEFAULT_TTL_SECONDS, source, minimum=0)
        )
        self.now_fn = now_fn
        self._remote_pull = remote_pull
        self._remote_push = remote_push
        self._remote_pull_cmd = str(source.get(ENV_REMOTE_PULL_CMD, "")).strip() or None
        self._remote_push_cmd = str(source.get(ENV_REMOTE_PUSH_CMD, "")).strip() or None

    @contextlib.contextmanager
    def _nightly_lock(self, nightly_dir: Path):
        nightly_dir.mkdir(parents=True, exist_ok=True)
        lock_path = nightly_dir / ".lock"
        with open(lock_path, "a", encoding="utf-8") as handle:
            fcntl.flock(handle.fileno(), fcntl.LOCK_EX)
            try:
                yield
            finally:
                fcntl.flock(handle.fileno(), fcntl.LOCK_UN)

    def _entry_last_used(self, entry_dir: Path, manifest: dict[str, Any] | None = None) -> float:
        used = _read_json(entry_dir / LAST_USED_FILE)
        if used and isinstance(used.get("last_used_at"), (int, float)):
            return float(used["last_used_at"])
        if manifest and isinstance(manifest.get("created_at"), (int, float)):
            return float(manifest["created_at"])
        with contextlib.suppress(OSError):
            return entry_dir.stat().st_mtime
        return 0.0

    def _touch_last_used(self, entry_dir: Path) -> None:
        with contextlib.suppress(OSError):
            _write_json_atomic(entry_dir / LAST_USED_FILE, {"last_used_at": float(self.now_fn())})

    def _validate_entry(
        self,
        entry_dir: Path,
        key: BaselineCacheKey,
        *,
        expected_paired_shots: Sequence[str] = (),
        flow_active: bool = False,
        want_flow_video: bool = False,
    ) -> tuple[dict[str, Any] | None, str | None, bool]:
        """Validate an entry directory's manifest and all files on disk.

        Returns (manifest, error_reason, is_expired).
        """
        manifest = _read_json(entry_dir / MANIFEST_FILE)
        if manifest is None:
            return None, "missing or unreadable manifest.json", False
        if manifest.get("schema_version") != SCHEMA_VERSION:
            return None, f"schema_version mismatch ({manifest.get('schema_version')!r})", False
        if manifest.get("key") != key.key or manifest.get("nightly_sha") != key.nightly_sha:
            return None, "manifest key or nightly_sha mismatch", False
        if manifest.get("digest") != key.digest:
            return None, "manifest digest mismatch", False
        created_at = manifest.get("created_at")
        if not isinstance(created_at, (int, float)):
            return None, "manifest missing created_at", False
        if self.ttl_seconds > 0 and (float(self.now_fn()) - float(created_at)) > self.ttl_seconds:
            return None, "expired", True
        files_meta = manifest.get("files")
        if not isinstance(files_meta, dict) or not files_meta:
            return None, "manifest missing files map", False
        metadata = manifest.get("metadata")
        if metadata is not None and not isinstance(metadata, dict):
            return None, "manifest metadata is not a dict", False

        required_files = ["before/light.png", "before/dark.png"]
        for shot_name in expected_paired_shots:
            rel = shot_name if shot_name.startswith("before/") else f"before/steps/{shot_name}"
            if not rel.endswith(".png"):
                rel += ".png"
            required_files.append(rel)
        if flow_active and want_flow_video:
            required_files.append("flow/before.mp4")

        for req in required_files:
            if req not in files_meta:
                return None, f"missing required cached artifact {req}", False

        files_root = (entry_dir / FILES_SUBDIR).resolve()
        png_pixels_by_name: dict[str, str] = {}
        for rel, spec in files_meta.items():
            safe_rel = _safe_rel_path(rel)
            if safe_rel is None or not isinstance(spec, dict):
                return None, f"invalid manifest entry {rel!r}", False
            src = (files_root / safe_rel).resolve()
            try:
                src.relative_to(files_root)
            except ValueError:
                return None, f"path traversal in manifest entry {rel!r}", False
            if not src.is_file():
                return None, f"cached file missing on disk: {rel}", False
            try:
                size = src.stat().st_size
            except OSError:
                return None, f"cannot stat cached file: {rel}", False
            if size <= 0 or size != spec.get("size"):
                return None, f"size mismatch for {rel}", False
            if file_sha256(src) != spec.get("sha256"):
                return None, f"sha256 mismatch for {rel}", False
            if rel.endswith(".png"):
                info = png_info(src)
                if info is None:
                    return None, f"corrupt PNG in cache: {rel}", False
                if spec.get("pixel_sha256") and info["pixel_sha256"] != spec.get("pixel_sha256"):
                    return None, f"pixel digest mismatch for {rel}", False
                png_pixels_by_name[rel] = info["pixel_sha256"]

        if png_pixels_by_name.get("before/light.png") == png_pixels_by_name.get("before/dark.png"):
            return None, "cached before light and dark PNGs have identical pixels", False

        return manifest, None, False

    def _try_remote_pull(self, key: BaselineCacheKey, entry_dir: Path) -> bool:
        if self._remote_pull is None and not self._remote_pull_cmd:
            return False
        nightly_dir = entry_dir.parent
        nightly_dir.mkdir(parents=True, exist_ok=True)
        stage = Path(tempfile.mkdtemp(prefix=f".tmp-pull-{key.key[:16]}-", dir=nightly_dir))
        try:
            ok = False
            if self._remote_pull is not None:
                with contextlib.suppress(Exception):
                    ok = bool(self._remote_pull(key, stage))
            elif self._remote_pull_cmd:
                ok = _run_remote_hook(self._remote_pull_cmd, key=key, target_dir=stage)
            if not ok:
                return False
            manifest, err, expired = self._validate_entry(stage, key)
            if manifest is None or err is not None or expired:
                return False
            with self._nightly_lock(nightly_dir):
                if entry_dir.exists():
                    return True
                os.rename(stage, entry_dir)
                return True
        except OSError:
            return False
        finally:
            if stage.exists():
                shutil.rmtree(stage, ignore_errors=True)

    def _try_remote_push(self, key: BaselineCacheKey, entry_dir: Path) -> bool:
        if self._remote_push is not None:
            try:
                return bool(self._remote_push(key, entry_dir))
            except Exception:
                return False
        if self._remote_push_cmd:
            return _run_remote_hook(self._remote_push_cmd, key=key, target_dir=entry_dir)
        return False

    def restore(
        self,
        key: BaselineCacheKey,
        out_dir: Path,
        *,
        expected_paired_shots: Sequence[str] = (),
        flow_active: bool = False,
        want_flow_video: bool = False,
    ) -> RestoreResult:
        """Attempt to restore a cached `before` baseline into OUT_DIR after full integrity verification."""
        started = time.monotonic()
        entry_dir = key.entry_dir(self.cache_dir)
        source = "local"
        if not entry_dir.is_dir():
            if self._try_remote_pull(key, entry_dir):
                source = "remote"
            else:
                return RestoreResult(hit=False, restore_ms=round((time.monotonic() - started) * 1000, 2))

        manifest, err, expired = self._validate_entry(
            entry_dir,
            key,
            expected_paired_shots=expected_paired_shots,
            flow_active=flow_active,
            want_flow_video=want_flow_video,
        )
        if manifest is None or err is not None:
            _quarantine_and_remove(entry_dir)
            return RestoreResult(
                hit=False,
                corrupt_reason=None if expired else err,
                restore_ms=round((time.monotonic() - started) * 1000, 2),
            )

        files_meta: dict[str, Any] = manifest["files"]
        files_root = entry_dir / FILES_SUBDIR
        copied_dests: list[Path] = []
        restored_files: list[str] = []
        try:
            for rel in sorted(files_meta):
                src = files_root / rel
                dest = out_dir / rel
                dest.parent.mkdir(parents=True, exist_ok=True)
                shutil.copyfile(src, dest)
                copied_dests.append(dest)
                restored_files.append(rel)
        except OSError as error:
            for dest in copied_dests:
                with contextlib.suppress(OSError):
                    dest.unlink(missing_ok=True)
            return RestoreResult(
                hit=False,
                corrupt_reason=f"failed to restore cached files: {error}",
                restore_ms=round((time.monotonic() - started) * 1000, 2),
            )

        self._touch_last_used(entry_dir)
        return RestoreResult(
            hit=True,
            source=source,
            restored_files=restored_files,
            metadata=dict(manifest.get("metadata") or {}),
            restore_ms=round((time.monotonic() - started) * 1000, 2),
        )

    def store(
        self,
        key: BaselineCacheKey,
        out_dir: Path,
        *,
        metadata: Mapping[str, Any] | None = None,
        paired_shots: Sequence[str] = (),
        flow_active: bool = False,
        flow_shots: Sequence[str] = (),
        want_flow_video: bool = False,
        load_failures: Sequence[str] = (),
    ) -> StoreResult:
        """Atomically store verified `before` artifacts from OUT_DIR into the cache."""
        if load_failures:
            return StoreResult(stored=False, skip_reason="load-failures")

        rel_candidates: list[str] = ["before/light.png", "before/dark.png"]
        for shot_name in paired_shots:
            rel = shot_name if shot_name.startswith("before/") else f"before/steps/{shot_name}"
            if not rel.endswith(".png"):
                rel += ".png"
            if rel not in rel_candidates:
                rel_candidates.append(rel)

        if flow_active:
            for shot in flow_shots:
                rel = str(shot)
                if rel and rel not in rel_candidates:
                    rel_candidates.append(rel)
            flow_dir = out_dir / "flow"
            if flow_dir.is_dir():
                for png in sorted(flow_dir.glob("before-*.png")):
                    rel = f"flow/{png.name}"
                    if rel not in rel_candidates:
                        rel_candidates.append(rel)
            if want_flow_video:
                rel_candidates.append("flow/before.mp4")
                gif_path = out_dir / "flow" / "before.gif"
                if gif_path.is_file() and gif_path.stat().st_size > 0:
                    rel_candidates.append("flow/before.gif")

        # Validate all source files before staging.
        file_specs: dict[str, dict[str, Any]] = {}
        pixel_digests: dict[str, str] = {}
        for rel in rel_candidates:
            safe_rel = _safe_rel_path(rel)
            if safe_rel is None:
                return StoreResult(stored=False, skip_reason=f"unsafe-path:{rel}")
            src = out_dir / safe_rel
            if not src.is_file():
                return StoreResult(stored=False, skip_reason=f"missing-file:{rel}")
            try:
                size = src.stat().st_size
            except OSError:
                return StoreResult(stored=False, skip_reason=f"unreadable-file:{rel}")
            if size <= 0:
                return StoreResult(stored=False, skip_reason=f"empty-file:{rel}")
            spec: dict[str, Any] = {"size": size, "sha256": file_sha256(src)}
            if rel.endswith(".png"):
                info = png_info(src)
                if info is None:
                    return StoreResult(stored=False, skip_reason=f"invalid-png:{rel}")
                spec.update(width=info["width"], height=info["height"], pixel_sha256=info["pixel_sha256"])
                pixel_digests[rel] = info["pixel_sha256"]
            file_specs[rel] = spec

        if pixel_digests.get("before/light.png") == pixel_digests.get("before/dark.png"):
            return StoreResult(stored=False, skip_reason="identical-theme-pixels")

        entry_dir = key.entry_dir(self.cache_dir)
        nightly_dir = entry_dir.parent
        stage: Path | None = None
        try:
            nightly_dir.mkdir(parents=True, exist_ok=True)
            stage = Path(tempfile.mkdtemp(prefix=f".tmp-store-{key.key[:16]}-", dir=nightly_dir))
            files_root = stage / FILES_SUBDIR
            for rel in sorted(file_specs):
                dest = files_root / rel
                dest.parent.mkdir(parents=True, exist_ok=True)
                shutil.copyfile(out_dir / rel, dest)
            now = float(self.now_fn())
            manifest = {
                "schema_version": SCHEMA_VERSION,
                "key": key.key,
                "digest": key.digest,
                "nightly_sha": key.nightly_sha,
                "key_payload": key.payload,
                "created_at": now,
                "files": file_specs,
                "metadata": dict(metadata or {}),
            }
            _write_json_atomic(stage / MANIFEST_FILE, manifest)
            _write_json_atomic(stage / LAST_USED_FILE, {"last_used_at": now})

            with self._nightly_lock(nightly_dir):
                old_dir: Path | None = None
                if entry_dir.exists():
                    old_dir = nightly_dir / f".old-{entry_dir.name}-{os.getpid()}-{int(now * 1000)}"
                    os.rename(entry_dir, old_dir)
                try:
                    os.rename(stage, entry_dir)
                    stage = None
                except OSError:
                    if old_dir is not None and old_dir.exists() and not entry_dir.exists():
                        with contextlib.suppress(OSError):
                            os.rename(old_dir, entry_dir)
                    raise
                finally:
                    if old_dir is not None and old_dir.exists():
                        shutil.rmtree(old_dir, ignore_errors=True)
        except OSError as error:
            return StoreResult(stored=False, skip_reason=f"io-error:{error}")
        finally:
            if stage is not None and stage.exists():
                shutil.rmtree(stage, ignore_errors=True)

        self._try_remote_push(key, entry_dir)
        pruned = self.prune(protect_keys={key.key}, protect_nightly_sha=key.nightly_sha)
        return StoreResult(stored=True, stored_files=sorted(file_specs), pruned=pruned)

    def attach_file(
        self,
        key: BaselineCacheKey,
        out_dir: Path,
        rel_path: str,
        *,
        metadata_updates: Mapping[str, Any] | None = None,
    ) -> bool:
        """Atomically attach an extra artifact (e.g. `flow/before.gif`) to an existing cached entry."""
        safe_rel = _safe_rel_path(rel_path)
        if safe_rel is None:
            return False
        src = out_dir / safe_rel
        if not src.is_file():
            return False
        try:
            size = src.stat().st_size
        except OSError:
            return False
        if size <= 0:
            return False
        entry_dir = key.entry_dir(self.cache_dir)
        nightly_dir = entry_dir.parent
        if not entry_dir.is_dir():
            return False
        stage: Path | None = None
        try:
            with self._nightly_lock(nightly_dir):
                manifest = _read_json(entry_dir / MANIFEST_FILE)
                if manifest is None or manifest.get("key") != key.key:
                    return False
                stage = Path(tempfile.mkdtemp(prefix=f".tmp-attach-{key.key[:16]}-", dir=nightly_dir))
                shutil.copytree(entry_dir / FILES_SUBDIR, stage / FILES_SUBDIR)
                dest = stage / FILES_SUBDIR / safe_rel
                dest.parent.mkdir(parents=True, exist_ok=True)
                shutil.copyfile(src, dest)
                files_meta = dict(manifest.get("files") or {})
                spec: dict[str, Any] = {"size": size, "sha256": file_sha256(src)}
                if rel_path.endswith(".png"):
                    info = png_info(src)
                    if info is None:
                        return False
                    spec.update(width=info["width"], height=info["height"], pixel_sha256=info["pixel_sha256"])
                files_meta[rel_path] = spec
                metadata = dict(manifest.get("metadata") or {})
                if metadata_updates:
                    metadata.update(metadata_updates)
                manifest["files"] = files_meta
                manifest["metadata"] = metadata
                _write_json_atomic(stage / MANIFEST_FILE, manifest)
                now = float(self.now_fn())
                _write_json_atomic(stage / LAST_USED_FILE, {"last_used_at": now})
                old_dir = nightly_dir / f".old-{entry_dir.name}-{os.getpid()}-{int(now * 1000)}"
                os.rename(entry_dir, old_dir)
                try:
                    os.rename(stage, entry_dir)
                    stage = None
                except OSError:
                    if old_dir.exists() and not entry_dir.exists():
                        with contextlib.suppress(OSError):
                            os.rename(old_dir, entry_dir)
                    raise
                finally:
                    shutil.rmtree(old_dir, ignore_errors=True)
            self._try_remote_push(key, entry_dir)
            return True
        except OSError:
            return False
        finally:
            if stage is not None and stage.exists():
                shutil.rmtree(stage, ignore_errors=True)

    def prune(
        self,
        *,
        protect_keys: set[str] | None = None,
        protect_nightly_sha: str | None = None,
    ) -> dict[str, int]:
        """Enforce TTL, max_entries LRU, and max_nightlies LRU bounds safely under a non-blocking lock."""
        stats = {"removed_entries": 0, "removed_nightlies": 0, "kept_entries": 0, "kept_nightlies": 0}
        if not self.cache_dir.is_dir():
            return stats
        protected_keys = set(protect_keys or ())
        lock_path = self.cache_dir / ".prune.lock"
        try:
            lock_handle = open(lock_path, "a", encoding="utf-8")
        except OSError:
            return stats
        try:
            try:
                fcntl.flock(lock_handle.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                return stats
            now = float(self.now_fn())
            live_entries: list[tuple[float, str, str, Path]] = []  # (last_used, nightly_sha, key, path)
            nightly_dirs: dict[str, Path] = {}

            for child in sorted(self.cache_dir.iterdir()):
                if child.name.startswith(".") or not child.is_dir():
                    continue
                if not SHA40_RE.fullmatch(child.name):
                    continue
                nightly_sha = child.name
                nightly_dirs[nightly_sha] = child
                for item in sorted(child.iterdir()):
                    if item.name.startswith((".tmp-", ".trash-", ".old-")):
                        with contextlib.suppress(OSError):
                            if now - item.stat().st_mtime > STALE_TMP_SECONDS:
                                shutil.rmtree(item, ignore_errors=True)
                        continue
                    if item.name.startswith(".") or not item.is_dir():
                        continue
                    manifest = _read_json(item / MANIFEST_FILE)
                    created_at = manifest.get("created_at") if manifest else None
                    expired = (
                        self.ttl_seconds > 0
                        and isinstance(created_at, (int, float))
                        and (now - float(created_at)) > self.ttl_seconds
                    )
                    corrupt = manifest is None or manifest.get("schema_version") != SCHEMA_VERSION
                    if (expired or corrupt) and item.name not in protected_keys:
                        _quarantine_and_remove(item)
                        stats["removed_entries"] += 1
                        continue
                    last_used = self._entry_last_used(item, manifest)
                    live_entries.append((last_used, nightly_sha, item.name, item))

            # 1. Enforce max_entries LRU globally.
            if len(live_entries) > self.max_entries:
                live_entries.sort(key=lambda row: row[0])  # oldest first
                kept: list[tuple[float, str, str, Path]] = []
                excess = len(live_entries) - self.max_entries
                for row in live_entries:
                    _, _, entry_key, entry_path = row
                    if excess > 0 and entry_key not in protected_keys:
                        _quarantine_and_remove(entry_path)
                        stats["removed_entries"] += 1
                        excess -= 1
                    else:
                        kept.append(row)
                live_entries = kept

            # 2. Enforce max_nightlies LRU across distinct NIGHTLY SHAs.
            nightly_recency: dict[str, float] = {}
            entries_by_nightly: dict[str, list[tuple[float, str, str, Path]]] = {}
            for row in live_entries:
                last_used, nightly_sha, _, _ = row
                entries_by_nightly.setdefault(nightly_sha, []).append(row)
                prev = nightly_recency.get(nightly_sha, -1.0)
                if last_used > prev:
                    nightly_recency[nightly_sha] = last_used

            # Remove empty nightly directories immediately.
            for nightly_sha, ndir in list(nightly_dirs.items()):
                if nightly_sha not in entries_by_nightly and nightly_sha != protect_nightly_sha:
                    with contextlib.suppress(OSError):
                        shutil.rmtree(ndir, ignore_errors=True)
                    nightly_dirs.pop(nightly_sha, None)
                    stats["removed_nightlies"] += 1

            active_nightlies = sorted(
                nightly_recency.keys(),
                key=lambda sha: nightly_recency[sha],
            )  # oldest first
            if len(active_nightlies) > self.max_nightlies:
                excess_n = len(active_nightlies) - self.max_nightlies
                for nightly_sha in active_nightlies:
                    if excess_n <= 0:
                        break
                    if nightly_sha == protect_nightly_sha:
                        continue
                    if any(row[2] in protected_keys for row in entries_by_nightly.get(nightly_sha, [])):
                        continue
                    removed_here = len(entries_by_nightly.pop(nightly_sha, []))
                    stats["removed_entries"] += removed_here
                    ndir = nightly_dirs.pop(nightly_sha, None)
                    if ndir is not None:
                        _quarantine_and_remove(ndir)
                    stats["removed_nightlies"] += 1
                    excess_n -= 1

            stats["kept_nightlies"] = len(entries_by_nightly)
            stats["kept_entries"] = sum(len(rows) for rows in entries_by_nightly.values())
            return stats
        finally:
            with contextlib.suppress(OSError):
                fcntl.flock(lock_handle.fileno(), fcntl.LOCK_UN)
            lock_handle.close()
