#!/usr/bin/env python3
"""Download the newest immutable nightly DMGs of one track for Sparkle delta generation.

    fetch-previous-nightly-dmgs.py --repo manaflow-ai/cmux --release-tag nightly \
        --variant arm64 --exclude-build 3371353821401 --count 2 --out previous-nightlies

Assets are matched by name (cmux-nightly-macos-<variant>-<build>.dmg), ordered by
build number, and the newest <count> below --exclude-build are chosen. Each
--older-than-hours H adds the newest build uploaded at least H hours ago (when
it is not chosen yet), so a Mac that was offline for a day still finds a delta.
The chosen builds are downloaded by the asset API URL from that same listing,
then checked against the listed digest. An existing output or a read-only --reuse-dir
object named <sha256>.dmg can supply the exact same bytes without a download.
Trusted self-hosted cmux release jobs automatically retain verified DMGs in a
bounded private local cache; NIGHTLY_DELTA_BASE_CACHE=off disables this cache.
--dates-out FILE writes {"<build>": "<upload time, ISO 8601>"} for every fetched
build, and each DMG's modification time is set to that upload time:
generate_appcast dates an item by its archive's mtime, so without this every
earlier item would get the time of this delta run (scripts/ci/appcast_keep_pubdates.py).
`gh release download --pattern` is not used: it resolves names against the REST
release object, whose embedded asset list is incomplete on a release holding
~1000 assets, so a DMG present in the paginated listing could be "not found".

Deltas are optional. No matching asset, a failed download, or a digest mismatch
skips that build with a warning; the publish ships without that delta.
"""
from __future__ import annotations

import argparse
import concurrent.futures
from contextlib import contextmanager
import fcntl
from datetime import datetime, timedelta, timezone
import hashlib
import json
import os
import re
import shutil
import stat
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path

DEFAULT_FETCH_ATTEMPTS = 3
DEFAULT_FETCH_RETRY_DELAY_S = 2.0
RELEASE_VIEW_TIMEOUT_S = 120
_STREAM_CHUNK_BYTES = 256 << 10
_HAS_FILE_DIGEST = hasattr(hashlib, "file_digest")
_ORIG_SUBPROCESS_RUN = subprocess.run
_sleep = time.sleep


def fetch_attempts() -> int:
    raw = os.environ.get("NIGHTLY_DELTA_FETCH_ATTEMPTS", "").strip()
    if not raw:
        return DEFAULT_FETCH_ATTEMPTS
    try:
        return max(1, min(5, int(raw)))
    except ValueError:
        return DEFAULT_FETCH_ATTEMPTS


def fetch_retry_delay_s() -> float:
    raw = os.environ.get("NIGHTLY_DELTA_FETCH_RETRY_DELAY_S", "").strip()
    if not raw:
        return DEFAULT_FETCH_RETRY_DELAY_S
    try:
        return max(0.0, min(30.0, float(raw)))
    except ValueError:
        return DEFAULT_FETCH_RETRY_DELAY_S


def list_release_assets(
    repo: str,
    release_tag: str,
    *,
    attempts: int | None = None,
    retry_delay_s: float | None = None,
    timeout_s: float = RELEASE_VIEW_TIMEOUT_S,
) -> list[dict] | None:
    """List release assets via gh release view with bounded timeout and retry on transient failures."""
    max_tries = fetch_attempts() if attempts is None else max(1, attempts)
    delay = fetch_retry_delay_s() if retry_delay_s is None else max(0.0, retry_delay_s)
    last_detail = ""
    for attempt in range(1, max_tries + 1):
        try:
            proc = subprocess.run(
                ["gh", "release", "view", release_tag, "--repo", repo, "--json", "assets"],
                capture_output=True,
                text=True,
                timeout=timeout_s,
            )
        except (OSError, subprocess.SubprocessError) as error:
            last_detail = str(error)
        else:
            if proc.returncode == 0:
                try:
                    parsed = json.loads(proc.stdout or "{}")
                    assets = parsed.get("assets", []) if isinstance(parsed, dict) else None
                except ValueError as error:
                    last_detail = f"invalid JSON: {error}"
                else:
                    if isinstance(assets, list):
                        return assets
                    last_detail = "assets field is not a list"
            else:
                last_detail = (proc.stderr or proc.stdout or f"exit {proc.returncode}").strip()
        if attempt < max_tries:
            wait_s = delay * (2 ** (attempt - 1))
            print(
                f"warning: could not list release assets (attempt {attempt}/{max_tries}): "
                f"{last_detail}; retrying in {wait_s:g}s",
                file=sys.stderr,
            )
            if wait_s > 0:
                _sleep(wait_s)
    print(f"warning: could not list release assets: {last_detail}", file=sys.stderr)
    return None


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    parser.add_argument("--repo", required=True)
    parser.add_argument("--release-tag", required=True)
    parser.add_argument("--variant", required=True)
    parser.add_argument(
        "--name-prefix",
        default="cmux-nightly-macos-",
        help="Immutable DMG name prefix before <variant>-<build>.dmg (e.g. cmux-rc-macos-)",
    )
    parser.add_argument("--exclude-build", type=int, default=0)
    parser.add_argument("--count", type=int, default=2)
    parser.add_argument("--download-workers", type=int, choices=range(1, 5), default=2,
                        help="Maximum concurrent missing DMG downloads (default: 2)")
    parser.add_argument("--older-than-hours", type=float, action="append", default=[])
    parser.add_argument("--target-size", type=int, default=0,
                        help="Byte size of the new DMG; when positive, skip bases smaller than --min-size-ratio of it")
    parser.add_argument("--min-size-ratio", type=float, default=0.5,
                        help="Minimum old/new DMG byte-size ratio when --target-size is set (default: 0.5)")
    parser.add_argument("--out", required=True)
    parser.add_argument("--dates-out", help="JSON file mapping each fetched build to its upload time")
    parser.add_argument("--reuse-dir", type=Path, help="read existing <sha256>.dmg objects without writing to the cache")
    args = parser.parse_args()
    if not (0.0 < args.min_size_ratio <= 1.0):
        parser.error("--min-size-ratio must be in (0, 1]")

    pattern = re.compile(
        rf"^{re.escape(args.name_prefix)}{re.escape(args.variant)}-(?P<build>\d+)\.dmg$"
    )
    assets = list_release_assets(args.repo, args.release_tag)
    if assets is None:
        return 0
    candidates: list[tuple[int, dict]] = []
    for asset in assets:
        match = pattern.match(asset["name"])
        if not match or asset.get("state", "uploaded") != "uploaded":
            continue
        build = int(match.group("build"))
        if args.exclude_build and build >= args.exclude_build:
            continue
        candidates.append((build, asset))
    candidates, ambiguous = unique_candidates(candidates)
    if args.target_size > 0:
        candidates = filter_size_compatible(candidates, args.variant, args.target_size, args.min_size_ratio)
    candidates.sort(key=lambda item: item[0], reverse=True)
    chosen = candidates[: args.count]
    now = datetime.now(timezone.utc)
    for hours in sorted(args.older_than_hours):
        cutoff = now - timedelta(hours=hours)
        older = next((c for c in candidates if uploaded_at(c[1]) and uploaded_at(c[1]) <= cutoff), None)
        if older and older not in chosen:
            chosen.append(older)
    out = Path(args.out)
    out.mkdir(parents=True, exist_ok=True)
    for name in sorted(ambiguous):
        # The listing no longer proves which bytes belong to this name.
        (out / name).unlink(missing_ok=True)
        print(f"warning: skipping {name}: conflicting release asset identities", file=sys.stderr)
    cache = default_local_cache(args.repo) if args.reuse_dir is None else None
    fetched = 0
    dates: dict[str, str] = {}
    # Probe local sources serially: the cache uses a nonblocking lock, so
    # parallel cache reads would turn valid hits into avoidable downloads.
    work = []
    for build, asset in chosen:
        name = asset["name"]
        destination = out / name
        local = reuse_asset(asset, destination, args.reuse_dir)
        cache_hit = False
        if not local and cache is not None:
            cache_hit = read_local_cache(cache, asset, destination)
            local = cache_hit
        if local:
            print(f"reused previous {args.variant} build {build}: {name} ({destination.stat().st_size} bytes not downloaded)")
        else:
            # A failed fallback must not leave an old unverified archive in the output.
            destination.unlink(missing_ok=True)
            print(f"downloading previous {args.variant} build {build}: {name}")
        work.append((build, asset, destination, local, cache_hit))

    # Only actual network misses run in parallel. Publish cache entries and
    # dates on the caller thread, in the original newest-first order.
    missing = [(asset, dest) for _, asset, dest, local, _ in work if not local]
    downloaded = fetch_missing(missing, args.download_workers)
    for build, asset, destination, local, cache_hit in work:
        if local or downloaded.get(destination, False):
            fetched += 1
            if cache is not None and not cache_hit:
                remember_local_asset(cache, asset, destination)
            uploaded = uploaded_at(asset)
            if uploaded:
                os.utime(destination, (uploaded.timestamp(), uploaded.timestamp()))
                dates[str(build)] = uploaded.isoformat()
    if args.dates_out:
        Path(args.dates_out).write_text(json.dumps(dates, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    print(f"fetched {fetched} of {len(chosen)} previous {args.variant} build(s) into {out}")
    return 0


def unique_candidates(candidates: list[tuple[int, dict]]) -> tuple[list[tuple[int, dict]], set[str]]:
    """Coalesce identical listings; exclude a name with conflicting identities."""
    by_name = {}
    ambiguous = set()
    for build, asset in candidates:
        name = asset["name"]
        if name in ambiguous:
            continue
        prior = by_name.get(name)
        if prior is None:
            by_name[name] = (build, asset)
        elif prior != (build, asset):
            ambiguous.add(name)
            del by_name[name]
    return list(by_name.values()), ambiguous


def filter_size_compatible(
    candidates: list[tuple[int, dict]],
    variant: str,
    target_size: int,
    min_size_ratio: float,
) -> list[tuple[int, dict]]:
    """Skip bases far smaller than the target DMG: their delta cannot beat a near-full download.

    When a release adds a large payload (e.g., Chromium Embedded Framework jumping a universal RC DMG from
    165 MB to 650 MB), diffing from a pre-payload base guarantees a >=75% (empirically ~94%) delta while
    burning 20-35 minutes of CPU and hundreds of MB of upload. Assets without a listed positive size pass
    through untouched.
    """
    min_bytes = int(target_size * min_size_ratio)
    kept: list[tuple[int, dict]] = []
    for build, asset in candidates:
        size = asset.get("size")
        if isinstance(size, int) and size > 0 and size < min_bytes:
            pct = int(round(min_size_ratio * 100))
            print(
                f"skipping previous {variant} build {build}: {asset['name']} "
                f"({size} bytes < {pct}% of target {target_size} bytes; delta would be near full DMG)"
            )
            continue
        kept.append((build, asset))
    return kept


def uploaded_at(asset: dict) -> datetime | None:
    try:
        return datetime.fromisoformat(asset["createdAt"].replace("Z", "+00:00"))
    except (KeyError, AttributeError, ValueError):
        return None


def digest_of(path: Path) -> str:
    if _HAS_FILE_DIGEST:
        with path.open("rb") as stream:
            return "sha256:" + hashlib.file_digest(stream, "sha256").hexdigest()
    hasher = hashlib.sha256()
    buf = bytearray(_STREAM_CHUNK_BYTES)
    view = memoryview(buf)
    with path.open("rb") as stream:
        while True:
            n = stream.readinto(buf)
            if not n:
                break
            hasher.update(view[:n])
    return "sha256:" + hasher.hexdigest()


def _copy_and_digest(src: Path, dst: Path) -> str:
    """Copy src to dst and compute SHA-256 of the exact written bytes in one pass (zero double-read)."""
    hasher = hashlib.sha256()
    buf = bytearray(_STREAM_CHUNK_BYTES)
    view = memoryview(buf)
    with src.open("rb") as reader, dst.open("wb") as writer:
        while True:
            n = reader.readinto(buf)
            if not n:
                break
            chunk = view[:n]
            writer.write(chunk)
            hasher.update(chunk)
    return "sha256:" + hasher.hexdigest()


def reuse_asset(asset: dict, destination: Path, reuse_dir: Path | None) -> bool:
    expected = asset.get("digest") or ""
    match = re.fullmatch(r"sha256:([0-9a-f]{64})", expected)
    if not match:
        return False
    partial = destination.with_name(f".{destination.name}.reuse.{os.getpid()}")
    try:
        if not destination.is_symlink() and destination.is_file() and digest_of(destination) == expected:
            return True
        if reuse_dir is None:
            return False
        cached = reuse_dir / (match.group(1) + ".dmg")
        if cached.is_symlink() or not cached.is_file():
            return False
        # Verify the exact copied bytes in one pass; keep the cache inode and its mtime untouched.
        if _copy_and_digest(cached, partial) != expected:
            return False
        partial.replace(destination)
        return True
    except OSError:
        return False
    finally:
        partial.unlink(missing_ok=True)


# Keep only a small bounded history on each release runner. This is a local
# disposable cache of the public repository's listed, verified release DMGs,
# not a shared artifact writer or a source of release selection/authorization.
CACHE_LIMIT_BYTES = 4 << 30
CACHE_RESERVE_BYTES = 10 << 30
CACHE_OBJECT = re.compile(r"[0-9a-f]{64}\.dmg")
CACHE_STAGE = re.compile(r"\.incoming-[A-Za-z0-9_]+\.tmp")


def cache_warning(message: str) -> None:
    print(f"delta-base cache: {message}; using normal release path", file=sys.stderr)


def default_local_cache(repo: str) -> Path | None:
    if os.environ.get("NIGHTLY_DELTA_BASE_CACHE") == "off":
        return None
    if (repo != "manaflow-ai/cmux" or os.environ.get("GITHUB_REPOSITORY") != repo
            or os.environ.get("GITHUB_ACTIONS") != "true"
            or os.environ.get("RUNNER_ENVIRONMENT") != "self-hosted"
            or os.environ.get("GITHUB_EVENT_NAME") not in {"push", "schedule", "workflow_dispatch"}):
        return None
    root = Path.home() / ".cache" / "cmux-nightly-delta-bases-v1"
    try:
        root.mkdir(mode=0o700, parents=True, exist_ok=True)
        info = root.lstat()
        if not stat.S_ISDIR(info.st_mode) or info.st_uid != os.geteuid() or info.st_mode & 0o077:
            cache_warning("directory is not private and owned by this runner")
            return None
        return root
    except OSError as error:
        cache_warning(f"unavailable: {error}")
        return None


@contextmanager
def local_cache_lock(root: Path):
    # No waiting on another delta job; a busy cache is an ordinary miss.
    fd = os.open(root / ".lock", os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW | os.O_NONBLOCK, 0o600)
    locked = False
    try:
        info = os.fstat(fd)
        if not stat.S_ISREG(info.st_mode) or info.st_uid != os.geteuid() or info.st_mode & 0o077:
            raise OSError("unsafe local cache lock")
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        locked = True
        yield
    finally:
        try:
            if locked:
                fcntl.flock(fd, fcntl.LOCK_UN)
        finally:
            os.close(fd)


def cache_key(asset: dict) -> str | None:
    match = re.fullmatch(r"sha256:([0-9a-f]{64})", asset.get("digest") or "")
    return match.group(1) + ".dmg" if match else None


def owned_regular(path: Path):
    info = path.lstat()
    if stat.S_ISREG(info.st_mode) and info.st_uid == os.geteuid() and not info.st_mode & 0o077:
        return info
    return None


def read_local_cache(root: Path, asset: dict, destination: Path) -> bool:
    key = cache_key(asset)
    if key is None:
        return False
    try:
        with local_cache_lock(root):
            cached = root / key
            if not owned_regular(cached):
                cache_warning("cached object is not an owner-only regular file")
                return False
            if not reuse_asset(asset, destination, root):
                cache_warning(f"cached object {key} failed verified restore")
                return False
            # The output's publication mtime is applied by the existing caller.
            # Cache mtime tracks recency independently of the output.
            try:
                os.utime(cached, None)
            except OSError:
                pass
            print(f"delta-base cache: local hit {key}")
            return True
    except FileNotFoundError:
        return False
    except OSError as error:
        cache_warning(f"read unavailable: {error}")
        return False


def remember_local_asset(root: Path, asset: dict, destination: Path) -> None:
    key = cache_key(asset)
    if key is None:
        return
    try:
        with local_cache_lock(root):
            target = root / key
            if target.exists() or target.is_symlink():
                info = owned_regular(target)
                if not info:
                    return
                if digest_of(target) == asset["digest"]:
                    os.utime(target, None)
                    return
                target.unlink()
            size = destination.stat().st_size
            if size > CACHE_LIMIT_BYTES:
                cache_warning("archive exceeds local byte cap")
                return
            # Only this directory's own canonical objects and interrupted
            # staging files are managed. No recursive deletion.
            objects = []
            for path in root.iterdir():
                if not (CACHE_OBJECT.fullmatch(path.name) or CACHE_STAGE.fullmatch(path.name)):
                    continue
                info = owned_regular(path)
                if not info:
                    continue
                if CACHE_STAGE.fullmatch(path.name):
                    path.unlink()
                else:
                    objects.append((info.st_mtime_ns, info.st_size, path))
            total = sum(entry[1] for entry in objects)
            free = shutil.disk_usage(root).free
            # Evict for the byte cap only when this insertion can actually fit
            # while retaining the reserve. A low-space runner must keep useful
            # verified objects available for ordinary recovery.
            evictions = []
            for entry in sorted(objects):
                if total + size <= CACHE_LIMIT_BYTES:
                    break
                evictions.append(entry)
                total -= entry[1]
                free += entry[1]
            if free < size + CACHE_RESERVE_BYTES:
                cache_warning("insufficient disk reserve")
                return
            for _, _, path in evictions:
                path.unlink()
            if shutil.disk_usage(root).free < size + CACHE_RESERVE_BYTES:
                cache_warning("insufficient disk reserve after eviction")
                return
            with tempfile.NamedTemporaryFile(prefix=".incoming-", suffix=".tmp", dir=root, delete=False) as handle:
                staging = Path(handle.name)
            try:
                if _copy_and_digest(destination, staging) != asset["digest"]:
                    cache_warning("staged digest mismatch")
                    return
                staging.replace(target)
                print(f"delta-base cache: retained {key} ({size} bytes)")
            finally:
                staging.unlink(missing_ok=True)
    except OSError as error:
        cache_warning(f"write unavailable: {error}")


def fetch_missing(missing: list[tuple[dict, Path]], workers: int) -> dict[Path, bool]:
    """Download distinct missing assets with bounded parallelism.

    A duplicate listing must never send two workers to the same staging path.
    As with the original serial path, a failed asset leaves no usable output.
    """
    unique = {}
    for asset, destination in missing:
        unique.setdefault(destination, asset)
    if not unique:
        return {}

    def get(item: tuple[Path, dict]) -> tuple[Path, bool]:
        destination, asset = item
        try:
            return destination, download_asset(asset, destination)
        except (OSError, subprocess.SubprocessError) as error:
            print(f"warning: skipping {asset['name']}: download failed: {error}", file=sys.stderr)
            return destination, False

    if workers == 1 or len(unique) == 1:
        return dict(map(get, unique.items()))
    with concurrent.futures.ThreadPoolExecutor(max_workers=min(workers, len(unique))) as pool:
        return dict(pool.map(get, unique.items()))


def _stream_download_and_digest(
    cmd: list[str],
    partial: Path,
    *,
    need_digest: bool,
    timeout: float = 900.0,
) -> tuple[int, bytes, str | None]:
    """Stream subprocess stdout directly to partial while computing SHA-256 in-flight."""
    proc = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    assert proc.stdout is not None and proc.stderr is not None
    stderr_chunks: list[bytes] = []

    def _drain_stderr() -> None:
        try:
            stderr_chunks.append(proc.stderr.read())
        except OSError:
            pass

    err_thread = threading.Thread(target=_drain_stderr, daemon=True)
    err_thread.start()
    timed_out = threading.Event()

    def _kill_on_timeout() -> None:
        timed_out.set()
        try:
            proc.kill()
        except OSError:
            pass

    timer = threading.Timer(timeout, _kill_on_timeout)
    timer.daemon = True
    timer.start()
    hasher = hashlib.sha256() if need_digest else None
    buf = bytearray(_STREAM_CHUNK_BYTES)
    view = memoryview(buf)
    try:
        with partial.open("wb") as out:
            while True:
                n = proc.stdout.readinto(buf)
                if not n:
                    break
                chunk = view[:n]
                out.write(chunk)
                if hasher is not None:
                    hasher.update(chunk)
        returncode = proc.wait()
    except BaseException:
        try:
            proc.kill()
        except OSError:
            pass
        proc.wait()
        raise
    finally:
        timer.cancel()
        err_thread.join(timeout=5.0)
        proc.stdout.close()
        proc.stderr.close()
    if timed_out.is_set():
        raise subprocess.TimeoutExpired(cmd, timeout, stderr=b"".join(stderr_chunks))
    digest = ("sha256:" + hasher.hexdigest()) if hasher is not None else None
    return returncode, b"".join(stderr_chunks), digest


def download_asset(
    asset: dict,
    destination: Path,
    *,
    attempts: int | None = None,
    retry_delay_s: float | None = None,
) -> bool:
    """Download one listed asset by its API URL; retry transient transfer failures and verify digest."""
    name = asset["name"]
    api_url = asset.get("apiUrl")
    if not api_url:
        print(f"warning: skipping {name}: the listing has no asset API URL", file=sys.stderr)
        return False
    max_tries = fetch_attempts() if attempts is None else max(1, attempts)
    delay = fetch_retry_delay_s() if retry_delay_s is None else max(0.0, retry_delay_s)
    partial = destination.with_name(f".{destination.name}.partial")
    cmd = ["gh", "api", "-H", "Accept: application/octet-stream", api_url]
    expected = asset.get("digest") or ""
    check_digest = expected.startswith("sha256:")
    for attempt in range(1, max_tries + 1):
        try:
            if subprocess.run is _ORIG_SUBPROCESS_RUN:
                returncode, stderr_bytes, actual = _stream_download_and_digest(
                    cmd, partial, need_digest=check_digest, timeout=900.0,
                )
            else:
                with partial.open("wb") as stream:
                    proc = subprocess.run(
                        cmd,
                        stdout=stream,
                        stderr=subprocess.PIPE,
                        text=False,
                        timeout=900,
                    )
                returncode = proc.returncode
                stderr_bytes = proc.stderr or b""
                actual = digest_of(partial) if (returncode == 0 and check_digest) else None
            if returncode != 0:
                detail = stderr_bytes.decode("utf-8", errors="replace").strip()
                if attempt < max_tries:
                    wait_s = delay * (2 ** (attempt - 1))
                    print(
                        f"warning: {name}: download attempt {attempt}/{max_tries} failed ({detail}); "
                        f"retrying in {wait_s:g}s",
                        file=sys.stderr,
                    )
                    if wait_s > 0:
                        _sleep(wait_s)
                    continue
                print(f"warning: skipping {name}: download failed: {detail}", file=sys.stderr)
                return False
            if check_digest:
                if actual != expected:
                    print(f"warning: skipping {name}: digest {actual} does not match listed {expected}", file=sys.stderr)
                    return False
            partial.replace(destination)
            return True
        except (OSError, subprocess.SubprocessError) as error:
            if attempt < max_tries:
                wait_s = delay * (2 ** (attempt - 1))
                print(
                    f"warning: {name}: download attempt {attempt}/{max_tries} failed ({error}); "
                    f"retrying in {wait_s:g}s",
                    file=sys.stderr,
                )
                if wait_s > 0:
                    _sleep(wait_s)
                continue
            print(f"warning: skipping {name}: download failed: {error}", file=sys.stderr)
            return False
        finally:
            partial.unlink(missing_ok=True)
    return False


if __name__ == "__main__":
    sys.exit(main())
