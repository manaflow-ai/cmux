#!/usr/bin/env python3
"""Fetch and verify the signed cmux RPM repository cache.

The repository pointer is an Ed25519 envelope made by
``scripts/cmux-next/web-ota-pointer.py``.  The pointer names the exact
``repomd.xml`` and every metadata file that a local dnf repository may read.
Nothing is installed from a repository until all of those hashes have been
checked and the complete cache has been swapped into place atomically.
"""

import argparse
import hashlib
import importlib.util
import os
import pathlib
import re
import shutil
import sys
import tempfile
import time
import urllib.error
import urllib.parse
import urllib.request

_STDLIB_URLOPEN = urllib.request.urlopen
_HTTP_POOL = None


def _http_pool():
    global _HTTP_POOL
    if _HTTP_POOL is None:
        try:
            ci_dir = os.path.dirname(os.path.abspath(__file__))
            if ci_dir not in sys.path:
                sys.path.insert(0, ci_dir)
            import deadline_http  # noqa: PLC0415
            _HTTP_POOL = deadline_http.ConnectionPool(max_per_host=4)
        except ImportError:
            return None
    return _HTTP_POOL
import xml.etree.ElementTree as ET


ROOT = pathlib.Path(__file__).resolve().parents[2]
POINTER_PATH = ROOT / "scripts" / "cmux-next" / "web-ota-pointer.py"
PURPOSE = "cmux-linux-repository"
CHANNELS = ("stable", "nightly", "feat-cmux-next")
FILES_HOST = "files.cmux.com"
MAX_POINTER_BYTES = 128 * 1024
MAX_REPOMD_BYTES = 4 * 1024 * 1024
MAX_METADATA_BYTES = 256 * 1024 * 1024
SEQUENCE_RE = re.compile(r"^[0-9]{14}$")
SHA256_RE = re.compile(r"^[0-9a-f]{64}$")
CHANNEL_RE = re.compile(r"^[a-z0-9][a-z0-9-]*$")


_pointer_spec = importlib.util.spec_from_file_location("cmux_web_ota_pointer", POINTER_PATH)
if _pointer_spec is None or _pointer_spec.loader is None:  # pragma: no cover - repository invariant
    raise RuntimeError(f"cannot load {POINTER_PATH}")
pointer = importlib.util.module_from_spec(_pointer_spec)
_pointer_spec.loader.exec_module(pointer)


class SyncError(Exception):
    """A user-actionable refusal; the command turns it into a ``next:`` line."""


def _is_int(value):
    return isinstance(value, int) and not isinstance(value, bool)


def _sha256(data):
    return hashlib.sha256(data).hexdigest()


def _read(path, limit):
    try:
        with open(path, "rb") as source:
            data = source.read(limit + 1)
    except OSError as error:
        raise SyncError(f"cannot read {path}: {error}") from error
    if len(data) > limit:
        raise SyncError(f"{path} is larger than the {limit} byte safety limit")
    return data


def _download(url, limit):
    request = urllib.request.Request(url, headers={"User-Agent": "cmux-repo-sync/1"})
    try:
        opener = urllib.request.urlopen
        pool = _http_pool() if opener is _STDLIB_URLOPEN else None
        cm = pool.stream(request, 60, raise_errors=True) if pool is not None else opener(request, timeout=60)
        with cm as response:
            chunks = []
            total = 0
            while True:
                block = response.read(min(1024 * 1024, limit + 1 - total))
                if not block:
                    break
                chunks.append(block)
                total += len(block)
                if total > limit:
                    raise SyncError(f"{url} is larger than the {limit} byte safety limit")
    except SyncError:
        raise
    except (OSError, urllib.error.URLError, urllib.error.HTTPError) as error:
        raise SyncError(f"could not download {url}: {error}") from error
    return b"".join(chunks)


def _write(path, data):
    path.parent.mkdir(parents=True, exist_ok=True)
    try:
        with open(path, "wb") as target:
            target.write(data)
            target.flush()
            os.fsync(target.fileno())
    except OSError as error:
        raise SyncError(f"could not write {path}: {error}") from error


def _relative_path(url, base_url, label):
    """Return a safe repository-relative path, rejecting host/path escapes."""
    parsed = urllib.parse.urlsplit(url)
    base = urllib.parse.urlsplit(base_url)
    try:
        parsed_port = parsed.port
        base_port = base.port
    except ValueError as error:
        raise SyncError(f"{label} has an invalid repository authority: {url!r}") from error
    if (parsed.scheme, parsed.hostname, parsed_port, parsed.query, parsed.fragment,
            parsed.username, parsed.password) != (
        base.scheme,
        base.hostname,
        base_port,
        "",
        "",
        None,
        None,
    ):
        raise SyncError(f"{label} points outside the repository host: {url!r}")
    if parsed.scheme != "https" or parsed.hostname != FILES_HOST:
        raise SyncError(f"{label} must use https://{FILES_HOST}: {url!r}")
    base_path = base.path if base.path.endswith("/") else base.path + "/"
    if not parsed.path.startswith(base_path):
        raise SyncError(f"{label} is outside the channel repository: {url!r}")
    relative = urllib.parse.unquote(parsed.path[len(base_path):])
    if not relative or relative.startswith("/") or "\\" in relative:
        raise SyncError(f"{label} has an invalid repository path: {url!r}")
    parts = relative.split("/")
    if any(part in ("", ".", "..") for part in parts):
        raise SyncError(f"{label} has an invalid repository path: {url!r}")
    if not relative.startswith("repodata/"):
        raise SyncError(f"{label} is not under repodata/: {url!r}")
    return relative


def _url_for(raw, base_url, label):
    if isinstance(raw, str):
        if raw.startswith("https://"):
            url = raw
        else:
            if raw.startswith("/"):
                raise SyncError(f"{label} must be a relative repository path")
            url = urllib.parse.urljoin(base_url, raw)
    else:
        raise SyncError(f"{label} needs a URL or relative path")
    relative = _relative_path(url, base_url, label)
    return url, relative


def _entry(raw, base_url, label):
    if not isinstance(raw, dict):
        raise SyncError(f"{label} must be an object")
    raw_url = raw.get("url", raw.get("path"))
    url, relative = _url_for(raw_url, base_url, label)
    digest = raw.get("sha256")
    if not isinstance(digest, str) or not SHA256_RE.fullmatch(digest):
        raise SyncError(f"{label} has no canonical sha256")
    size = raw.get("size")
    if not _is_int(size) or size <= 0:
        raise SyncError(f"{label} has no positive size")
    return {"url": url, "path": relative, "sha256": digest, "size": size}


def _metadata_entries(raw, base_url):
    if isinstance(raw, dict):
        items = raw.items()
    elif isinstance(raw, list):
        items = ((str(index), entry) for index, entry in enumerate(raw))
    else:
        raise SyncError("repository metadata must be an object or list")
    entries = {}
    for name, value in items:
        entry = _entry(value, base_url, f"metadata {name!r}")
        if entry["path"] == "repodata/repomd.xml":
            raise SyncError("metadata must not repeat repomd.xml")
        if entry["path"] in entries:
            raise SyncError(f"metadata repeats {entry['path']}")
        entries[entry["path"]] = entry
    if not entries:
        raise SyncError("repository pointer names no metadata")
    return entries


def _repository_parts(value, channel):
    repository = value.get("repository")
    if not isinstance(repository, dict):
        raise SyncError("repository pointer has no repository object")
    expected_base = f"https://{FILES_HOST}/linux/rpm/{channel}/"
    base_url = repository.get("base_url", repository.get("url"))
    if not isinstance(base_url, str) or base_url != expected_base:
        raise SyncError(f"repository base_url must be {expected_base!r}")
    repomd_raw = repository.get("repomd")
    if repomd_raw is None:
        repomd_raw = {"path": repository.get("repomd_path"),
                      "sha256": repository.get("repomd_sha256"),
                      "size": repository.get("repomd_size")}
    repomd = _entry(repomd_raw, base_url, "repomd")
    if repomd["path"] != "repodata/repomd.xml":
        raise SyncError(f"repomd must be repodata/repomd.xml, not {repomd['path']!r}")
    metadata = repository.get("metadata", repository.get("metadata_hashes"))
    return base_url, repomd, _metadata_entries(metadata, base_url)


def validate_payload(value, channel, now=None, allow_expired=False):
    """Validate and normalize a signed repository pointer payload."""
    if not isinstance(value, dict) or value.get("schema") != 1:
        raise SyncError("repository pointer has an unknown schema")
    if value.get("purpose") != PURPOSE:
        raise SyncError(f"repository pointer purpose is {value.get('purpose')!r}, not {PURPOSE!r}")
    if channel not in CHANNELS or not CHANNEL_RE.fullmatch(channel):
        raise SyncError(f"unsupported channel {channel!r}")
    if value.get("channel") != channel:
        raise SyncError(f"repository pointer is for channel {value.get('channel')!r}, not {channel!r}")
    sequence = value.get("sequence")
    if not _is_int(sequence) or not SEQUENCE_RE.fullmatch(str(sequence)):
        raise SyncError(f"invalid repository sequence {sequence!r}")
    expires_at = value.get("expires_at")
    if not _is_int(expires_at) or expires_at <= 0:
        raise SyncError(f"invalid repository expires_at {expires_at!r}")
    if not allow_expired and (now if now is not None else int(time.time())) >= expires_at:
        raise SyncError(f"repository pointer expired at {expires_at}")
    base_url, repomd, metadata = _repository_parts(value, channel)
    return {"value": value, "base_url": base_url, "repomd": repomd, "metadata": metadata,
            "sequence": sequence, "expires_at": expires_at}


def _load_signed(path, keys, channel, allow_expired):
    try:
        value = pointer.verified_payload(path, pointer.load_keys(keys), channel, PURPOSE,
                                         check_expiry=not allow_expired)
    except Exception as error:
        raise SyncError(f"{path} is not a verified repository pointer: {error}") from error
    return value


def _pointer_bytes(source, downloader):
    if os.path.isfile(source):
        return _read(source, MAX_POINTER_BYTES)
    return downloader(source, MAX_POINTER_BYTES)


def _check_bytes(data, entry, label):
    if len(data) != entry["size"]:
        raise SyncError(f"{label} size {len(data)} differs from signed {entry['size']}")
    digest = _sha256(data)
    if digest != entry["sha256"]:
        raise SyncError(f"{label} sha256 {digest} differs from signed {entry['sha256']}")


def _parse_repomd(data, base_url, pointer_metadata):
    try:
        root = ET.fromstring(data)
    except ET.ParseError as error:
        raise SyncError(f"repomd.xml is not valid XML: {error}") from error
    found = {}
    for item in root.findall("{*}data"):
        checksum = item.find("{*}checksum")
        location = item.find("{*}location")
        if checksum is None or location is None:
            raise SyncError("repomd.xml has metadata without checksum and location")
        if checksum.get("type") != "sha256" or not SHA256_RE.fullmatch((checksum.text or "")):
            raise SyncError("repomd.xml metadata checksum is not canonical sha256")
        href = location.get("href")
        if not isinstance(href, str):
            raise SyncError("repomd.xml metadata location has no href")
        url, relative = _url_for(href, base_url, "repomd metadata location")
        if relative in found:
            raise SyncError(f"repomd.xml repeats metadata {relative}")
        expected = pointer_metadata.get(relative)
        if expected is None:
            raise SyncError(f"repomd.xml metadata {relative} is not named by the pointer")
        digest = checksum.text
        if digest != expected["sha256"]:
            raise SyncError(f"pointer hash for {relative} differs from repomd.xml")
        found[relative] = {"url": url, "path": relative, "sha256": digest, "size": expected["size"]}
    if set(found) != set(pointer_metadata):
        missing = sorted(set(pointer_metadata) - set(found))
        raise SyncError(f"pointer names metadata absent from repomd.xml: {', '.join(missing)}")
    return found


def _remove_cache(cache):
    path = pathlib.Path(cache)
    try:
        if path.is_dir() and not path.is_symlink():
            shutil.rmtree(path)
        elif path.exists() or path.is_symlink():
            path.unlink()
    except OSError as error:
        raise SyncError(f"could not remove invalid cache {path}: {error}") from error


def _cached_payload(cache, keys, channel, now, allow_expired=True):
    path = pathlib.Path(cache) / "pointer.json"
    if not path.is_file():
        raise SyncError(f"{cache} has no signed pointer.json")
    value = _load_signed(str(path), keys, channel, allow_expired=allow_expired)
    return validate_payload(value, channel, now=now, allow_expired=allow_expired)


def _verify_cache(cache, parts):
    root = pathlib.Path(cache)
    repomd_path = root / parts["repomd"]["path"]
    repomd = _read(repomd_path, MAX_REPOMD_BYTES)
    _check_bytes(repomd, parts["repomd"], "cached repomd.xml")
    metadata = _parse_repomd(repomd, parts["base_url"], parts["metadata"])
    for relative, entry in metadata.items():
        data = _read(root / relative, MAX_METADATA_BYTES)
        _check_bytes(data, entry, f"cached {relative}")


def _atomic_install(staged, cache):
    staged = pathlib.Path(staged)
    cache = pathlib.Path(cache)
    cache.parent.mkdir(parents=True, exist_ok=True)
    old = pathlib.Path(tempfile.mkdtemp(prefix=f".{cache.name}.old-", dir=cache.parent))
    old.rmdir()
    moved_old = False
    try:
        if cache.exists() or cache.is_symlink():
            os.replace(cache, old)
            moved_old = True
        os.replace(staged, cache)
    except OSError as error:
        if moved_old and not cache.exists():
            os.replace(old, cache)
        raise SyncError(f"could not atomically install repository cache: {error}") from error
    finally:
        if old.exists():
            shutil.rmtree(old)


def sync_repo(channel, keys, cache, pointer_source, now=None, downloader=None):
    """Perform one complete online sync, removing an unusable cache on refusal."""
    now = int(time.time()) if now is None else int(now)
    downloader = _download if downloader is None else downloader
    cache_path = pathlib.Path(cache)
    work = None
    try:
        try:
            cache_path.parent.mkdir(parents=True, exist_ok=True)
            work = pathlib.Path(tempfile.mkdtemp(prefix="cmux-repo-sync-", dir=cache_path.parent))
        except OSError as error:
            raise SyncError(f"could not create repository staging directory: {error}") from error
        pointer_bytes = _pointer_bytes(pointer_source, downloader)
        pointer_file = work / "pointer.json"
        _write(pointer_file, pointer_bytes)
        value = _load_signed(str(pointer_file), keys, channel, allow_expired=False)
        parts = validate_payload(value, channel, now=now)
        current = None
        if (cache_path / "pointer.json").is_file():
            try:
                current = _cached_payload(cache_path, keys, channel, now, allow_expired=True)
            except SyncError:
                current = None
        if current is not None:
            if parts["sequence"] < current["sequence"]:
                raise SyncError(f"repository sequence {parts['sequence']} is older than cached {current['sequence']}")
            if parts["sequence"] == current["sequence"] and value != current["value"]:
                raise SyncError(f"repository sequence {parts['sequence']} changed its signed contents")
        repomd = downloader(parts["repomd"]["url"], MAX_REPOMD_BYTES)
        _check_bytes(repomd, parts["repomd"], "downloaded repomd.xml")
        metadata = _parse_repomd(repomd, parts["base_url"], parts["metadata"])
        _write(work / parts["repomd"]["path"], repomd)
        for relative, entry in metadata.items():
            data = downloader(entry["url"], MAX_METADATA_BYTES)
            _check_bytes(data, entry, f"downloaded {relative}")
            _write(work / relative, data)
        _atomic_install(work, cache_path)
        work = None
        return parts
    except SyncError:
        _remove_cache(cache_path)
        raise
    finally:
        if work is not None and work.exists():
            shutil.rmtree(work)


def check_repo(channel, keys, cache, pointer_source=None, now=None, offline=False, downloader=None):
    """Verify the local cache; refresh once if its signed pointer is expired."""
    now = int(time.time()) if now is None else int(now)
    downloader = _download if downloader is None else downloader
    try:
        parts = _cached_payload(cache, keys, channel, now, allow_expired=True)
        if parts["expires_at"] <= now:
            if offline:
                raise SyncError(f"cached repository pointer expired at {parts['expires_at']}")
            if pointer_source is None:
                raise SyncError("cached repository pointer expired and no pointer URL was provided")
            return sync_repo(channel, keys, cache, pointer_source, now=now, downloader=downloader)
        _verify_cache(cache, parts)
        return parts
    except SyncError:
        _remove_cache(cache)
        raise


def _default_pointer(channel):
    return f"https://{FILES_HOST}/linux/rpm/{channel}/repository.json"


def _next_line(channel, cache):
    return f"run cmux-repo-sync.py --channel {channel} --cache {cache}"


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--channel", required=True, choices=CHANNELS)
    parser.add_argument("--keys", required=True, help="web-update-keys.json used for the Ed25519 pointer")
    parser.add_argument("--cache", default="/var/lib/cmux/rpm")
    parser.add_argument("--pointer", help="local pointer fixture or its URL")
    parser.add_argument("--check", action="store_true", help="verify the cached pointer and metadata")
    parser.add_argument("--offline", action="store_true", help="with --check, never refresh an expired pointer")
    args = parser.parse_args(argv)
    pointer_source = args.pointer or _default_pointer(args.channel)
    try:
        if args.check:
            check_repo(args.channel, args.keys, args.cache, pointer_source, offline=args.offline)
        else:
            sync_repo(args.channel, args.keys, args.cache, pointer_source)
        return 0
    except SyncError as error:
        print(f"cmux-repo-sync: {error}", file=sys.stderr)
        print(f"next: {_next_line(args.channel, args.cache)}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
