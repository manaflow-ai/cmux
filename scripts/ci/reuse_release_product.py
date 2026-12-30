#!/usr/bin/env python3
"""Reuse the exact assembled unsigned Release app across trusted CI runs.

Only compiled bytes move between runs. Every consumer reruns the Release artifact
validator. Exact source/build/helper/dependency identity is required; any miss or
invalid candidate falls back to the ordinary Release compile.
"""
from __future__ import annotations

from concurrent.futures import ThreadPoolExecutor
import gzip
import hashlib
import json
import os
import platform
import posixpath
import re
import shutil
import stat
import subprocess
import sys
import tarfile
import tempfile
import threading
import time
import zipfile
from pathlib import Path, PurePosixPath

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))  # this script's siblings, under `python3 -I` too
from ci_process_tree import terminate as _terminate_proc  # noqa: E402
import reuse_app_host_products as app_host_reuse  # noqa: E402

PREFIX = "release-products-v1-"
RECEIPT = "cmux-release-product-reuse.json"
PROVENANCE = "cmux-release-original-producer.json"
ARCHIVE_NAME = "cmux-release-product.tar.gz"
APP_REL = PurePosixPath("Build/Products/Release/cmux.app")
RECEIPT_REL = PurePosixPath("Build/Products") / RECEIPT
MAX_ARCHIVE_BYTES = 2 * 1024**3
MAX_MEMBER_BYTES = 4 * 1024**3
MAX_EXPANDED_BYTES = 12 * 1024**3
MAX_TAR_BYTES = 16 * 1024**3
MAX_MEMBERS = 150_000

# Keep this list in one place so a build-flag change is an identity change.
BUILD_FLAGS = {
    "project": "cmux.xcodeproj",
    "scheme": "cmux",
    "configuration": "Release",
    "destination": "generic/platform=macOS",
    "ONLY_ACTIVE_ARCH": "NO",
    "COMPILATION_CACHE_ENABLE_CACHING": "YES",
    "COMPILATION_CACHE_LIMIT_SIZE": "3221225472",
    "COMPILER_INDEX_STORE_ENABLE": "NO",
    "CODE_SIGNING_ALLOWED": "NO",
    "ASSETCATALOG_COMPILER_APPICON_NAME": "AppIcon-Nightly",
    "CMUX_SKIP_ZIG_BUILD": "1",
}


def sha256_file(path: Path) -> str:
    """Return the SHA-256 hex digest for a file without loading it whole."""
    with path.open("rb") as stream:
        if hasattr(hashlib, "file_digest"):
            return hashlib.file_digest(stream, "sha256").hexdigest()
        digest = hashlib.sha256()
        buf = bytearray(1024 * 1024)
        view = memoryview(buf)
        while True:
            n = stream.readinto(buf)
            if not n:
                break
            digest.update(view[:n])
        return digest.hexdigest()


def _pigz_binary() -> str | None:
    if os.environ.get("CMUX_DISABLE_PIGZ") == "1":
        return None
    return shutil.which("pigz")


def _decompress_binary() -> str | None:
    if os.environ.get("CMUX_DISABLE_PIGZ") == "1":
        return None
    return shutil.which("pigz") or shutil.which("gzip")


def required_env(name: str, pattern: str | None = None) -> str:
    """Read a required environment value and optionally enforce a full regex."""
    value = os.environ.get(name, "").strip()
    if not value or (pattern and not re.fullmatch(pattern, value)):
        raise ValueError(f"missing or invalid {name}")
    return value


def contract() -> dict:
    """Build the exact Release product fingerprint contract for this consumer."""
    archs = required_env("CMUX_RELEASE_ARCHS")
    if archs not in {"arm64", "arm64 x86_64"}:
        raise ValueError("invalid Release architectures")
    package_resolved = Path("cmux.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved")
    if not package_resolved.is_file():
        raise ValueError("Package.resolved is missing")
    # Overlap app_host_reuse.contract() with our two git probes and Package.resolved
    # hashing when app_host_reuse.read is not a unit-test mock.
    if not hasattr(app_host_reuse.read, "call_args_list"):
        with ThreadPoolExecutor(max_workers=4) as pool:
            f_base = pool.submit(app_host_reuse.contract)
            f_tree = pool.submit(app_host_reuse.read, "git", "rev-parse", "HEAD^{tree}")
            f_ghostty = pool.submit(app_host_reuse.read, "git", "-C", "ghostty", "rev-parse", "HEAD")
            f_pkg = pool.submit(sha256_file, package_resolved)
            value = f_base.result()
            tree = f_tree.result()
            ghostty_rev = f_ghostty.result()
            pkg_sha = f_pkg.result()
    else:
        value = app_host_reuse.contract()
        # The tree of the commit this job actually checked out and compiles. On a
        # pull_request that is the synthetic refs/pull/<n>/merge commit, so it moves
        # when either the branch or the base moves; `seal` records the matching
        # producer commit and `restore` re-derives its tree from GitHub.
        tree = app_host_reuse.read("git", "rev-parse", "HEAD^{tree}")
        ghostty_rev = app_host_reuse.read("git", "-C", "ghostty", "rev-parse", "HEAD")
        pkg_sha = sha256_file(package_resolved)
    if not re.fullmatch(r"[0-9a-f]{40}", tree):
        raise ValueError("invalid checkout tree")
    value.update({
        "product": "unsigned-release-app-v1",
        # pull_request checkouts build refs/pull/<n>/merge while Actions exposes
        # workflow_run.head_sha as the PR branch commit. Bind both identities:
        # the branch revision authenticates the producer before download and
        # the checkout tree binds the exact synthetic merge checkout bytes.
        "source_revision": required_env("CMUX_RELEASE_SOURCE_REVISION", r"[0-9a-f]{40}"),
        "tree": tree,
        "configuration": "Release",
        "release_architectures": archs,
        "package_resolved_sha256": pkg_sha,
        "build_flags": BUILD_FLAGS,
        "ghostty_revision": ghostty_rev,
        "ghostty_helper": {
            "sha256": required_env("CMUX_RELEASE_GHOSTTY_HELPER_SHA256", r"[0-9a-f]{64}"),
            "toolchain_sha256": required_env("CMUX_RELEASE_GHOSTTY_HELPER_TOOLCHAIN_SHA256", r"[0-9a-f]{64}"),
            "sdk": required_env("CMUX_RELEASE_GHOSTTY_HELPER_SDK"),
        },
        "cmux_tui": {
            "commit": required_env("CMUX_RELEASE_TUI_COMMIT", r"[0-9a-f]{40}"),
            "manifest_sha256": required_env("CMUX_RELEASE_TUI_MANIFEST_SHA256", r"[0-9a-f]{64}"),
        },
        "producer_architecture": platform.machine(),
    })
    return value


_DEFAULT_PATH_LSTAT = Path.lstat
_DEFAULT_TARFILE_OPEN = tarfile.open
_DEFAULT_GZIP_OPEN = gzip.open


def _digest_regular_file(path_str: str, buf: bytearray | None) -> bytes:
    with open(path_str, "rb") as stream:
        if hasattr(hashlib, "file_digest"):
            return hashlib.file_digest(stream, "sha256").digest()
        file_hash = hashlib.sha256()
        if buf is None:
            buf = bytearray(262144)
        view = memoryview(buf)
        while True:
            n = stream.readinto(buf)
            if not n:
                break
            file_hash.update(view[:n])
        return file_hash.digest()


def _digest_regular_chunk(items: list[tuple[int, str]]) -> list[tuple[int, bytes]]:
    buf = None if hasattr(hashlib, "file_digest") else bytearray(262144)
    return [(idx, _digest_regular_file(path_str, buf)) for idx, path_str in items]


def product_digest(app: Path) -> str:
    """Digest app entry type/path/content while canonicalizing symlink mode."""
    if not app.is_dir():
        raise ValueError("Release app is missing")
    digest = hashlib.sha256()
    root = app.parent
    buf = None if hasattr(hashlib, "file_digest") else bytearray(262144)
    if Path.lstat is _DEFAULT_PATH_LSTAT:
        app_rel = app.relative_to(root).as_posix()
        app_st = os.lstat(app)
        rows: list[tuple[str, str, int]] = [(app_rel, os.fspath(app), app_st.st_mode)]
        stack: list[tuple[str, str]] = [(os.fspath(app), app_rel)]
        while stack:
            cur_dir, prefix = stack.pop()
            with os.scandir(cur_dir) as it:
                for entry in it:
                    rel = f"{prefix}/{entry.name}"
                    st_mode = entry.stat(follow_symlinks=False).st_mode
                    rows.append((rel, entry.path, st_mode))
                    if stat.S_ISDIR(st_mode):
                        stack.append((entry.path, rel))
        rows.sort(key=lambda item: item[0])
        reg_items = [
            (idx, path_str)
            for idx, (_, path_str, st_mode) in enumerate(rows)
            if not stat.S_ISLNK(st_mode) and stat.S_ISREG(st_mode)
        ]
        reg_digests: dict[int, bytes] = {}
        workers = min(8, os.cpu_count() or 1, len(reg_items))
        if workers >= 2 and len(reg_items) >= 4:
            chunks: list[list[tuple[int, str]]] = [[] for _ in range(workers)]
            for pos, item in enumerate(reg_items):
                chunks[pos % workers].append(item)
            with ThreadPoolExecutor(max_workers=workers) as pool:
                for out_chunk in pool.map(_digest_regular_chunk, chunks):
                    for idx, payload in out_chunk:
                        reg_digests[idx] = payload
        for idx, (rel_str, path_str, st_mode) in enumerate(rows):
            rel = rel_str.encode()
            is_link = stat.S_ISLNK(st_mode)
            mode = 0 if is_link else stat.S_IMODE(st_mode)
            if is_link:
                kind = b"L"
                payload = os.readlink(path_str).encode()
            elif stat.S_ISDIR(st_mode):
                kind = b"D"
                payload = b""
            elif stat.S_ISREG(st_mode):
                kind = b"F"
                payload = reg_digests[idx] if idx in reg_digests else _digest_regular_file(path_str, buf)
            else:
                raise ValueError(f"unsupported Release product entry: {path_str}")
            digest.update(kind + b"\0" + rel + b"\0" + f"{mode:o}".encode() + b"\0" + payload + b"\n")
        return digest.hexdigest()
    entries = [app, *app.rglob("*")]
    for path in sorted(entries, key=lambda item: item.relative_to(root).as_posix()):
        rel = path.relative_to(root).as_posix().encode()
        metadata = path.lstat()
        is_link = path.is_symlink()
        # Symlink permission bits are not a portable restored attribute on
        # macOS/Python. The link target is the durable product identity.
        mode = 0 if is_link else stat.S_IMODE(metadata.st_mode)
        if is_link:
            kind = b"L"
            payload = os.readlink(path).encode()
        elif path.is_dir():
            kind = b"D"
            payload = b""
        elif path.is_file():
            kind = b"F"
            payload = _digest_regular_file(os.fspath(path), buf)
        else:
            raise ValueError(f"unsupported Release product entry: {path}")
        digest.update(kind + b"\0" + rel + b"\0" + f"{mode:o}".encode() + b"\0" + payload + b"\n")
    return digest.hexdigest()


def seal(derived: Path, value: dict) -> dict:
    """Write the producer receipt beside a freshly validated Release app."""
    app = derived / Path(APP_REL)
    root = derived / "Build/Products"
    root.mkdir(parents=True, exist_ok=True)
    receipt = {
        "schema_version": 1,
        "contract": value,
        "revision": app_host_reuse.read("git", "rev-parse", "HEAD"),
        "run_id": os.environ["GITHUB_RUN_ID"],
        "run_attempt": os.environ["GITHUB_RUN_ATTEMPT"],
        "product_sha256": product_digest(app),
    }
    (root / RECEIPT).write_text(json.dumps(receipt, sort_keys=True, indent=2) + "\n")
    return receipt


def pack(derived: Path, archive: Path) -> None:
    """Package only the assembled unsigned Release app and its receipt."""
    app = derived / Path(APP_REL)
    receipt = derived / Path(RECEIPT_REL)
    if not app.is_dir() or not receipt.is_file():
        raise ValueError("sealed Release product is missing")
    archive.parent.mkdir(parents=True, exist_ok=True)
    pigz = _pigz_binary() if tarfile.open is _DEFAULT_TARFILE_OPEN else None
    if pigz:
        try:
            with archive.open("wb") as sink:
                proc = subprocess.Popen(
                    [pigz, "-1", "-c"],
                    stdin=subprocess.PIPE,
                    stdout=sink,
                    stderr=subprocess.PIPE,
                    start_new_session=True,
                )
                assert proc.stdin is not None
                try:
                    with tarfile.open(fileobj=proc.stdin, mode="w|", dereference=False) as tar:
                        tar.add(app, arcname=APP_REL.as_posix(), recursive=True)
                        tar.add(receipt, arcname=RECEIPT_REL.as_posix(), recursive=False)
                except BaseException:
                    proc.stdin.close()
                    if proc.stderr:
                        proc.stderr.close()
                    _terminate_proc(proc)
                    raise
                proc.stdin.close()
                stderr = proc.stderr.read().decode("utf-8", errors="replace").strip() if proc.stderr else ""
                if proc.stderr:
                    proc.stderr.close()
                if proc.wait() != 0:
                    raise OSError(f"pigz compress failed: {stderr}")
            return
        except BaseException:
            archive.unlink(missing_ok=True)
            raise
    with tarfile.open(archive, "w:gz", compresslevel=1, dereference=False) as tar:
        tar.add(app, arcname=APP_REL.as_posix(), recursive=True)
        tar.add(receipt, arcname=RECEIPT_REL.as_posix(), recursive=False)


def allowed_member(name: str) -> bool:
    """Return whether an archive member stays within the Release product scope."""
    path = PurePosixPath(name)
    if path.is_absolute() or ".." in path.parts:
        return False
    normalized = path.as_posix().rstrip("/")
    app = APP_REL.as_posix()
    return normalized == RECEIPT_REL.as_posix() or normalized == app or normalized.startswith(app + "/")


def allowed_symlink(member_name: str, link_name: str) -> bool:
    """Return whether a relative symlink resolves inside the restored app."""
    if PurePosixPath(link_name).is_absolute():
        return False
    target = posixpath.normpath(posixpath.join(posixpath.dirname(member_name), link_name))
    app = APP_REL.as_posix()
    return target == app or target.startswith(app + "/")


def bounded_copy(source, output, limit: int) -> int:
    """Copy a stream while enforcing a hard expanded-byte limit."""
    copied = 0
    if hasattr(source, "readinto"):
        buf = bytearray(min(1024 * 1024, max(1, limit + 1)))
        view = memoryview(buf)
        while True:
            want = min(len(buf), limit - copied + 1)
            n = source.readinto(view[:want])
            if not n:
                return copied
            copied += n
            if copied > limit:
                raise ValueError("archive expansion limit exceeded")
            output.write(view[:n])
    while True:
        chunk = source.read(min(1024 * 1024, limit - copied + 1))
        if not chunk:
            return copied
        copied += len(chunk)
        if copied > limit:
            raise ValueError("archive expansion limit exceeded")
        output.write(chunk)


class BoundedReader:
    def __init__(self, source, limit: int):
        self.source = source
        self.remaining = limit

    def read(self, size=-1):
        """Read through the wrapped stream while enforcing its total byte cap."""
        size = self.remaining + 1 if size < 0 else min(size, self.remaining + 1)
        chunk = self.source.read(size)
        self.remaining -= len(chunk)
        if self.remaining < 0:
            raise ValueError("tar stream expansion limit exceeded")
        return chunk


class BoundedTarInfo(tarfile.TarInfo):
    @classmethod
    def frombuf(cls, buf, encoding, errors):
        """Reject oversized tar headers before tarfile can consume their bodies."""
        info = super().frombuf(buf, encoding, errors)
        if info.size > MAX_MEMBER_BYTES or (
            info.type in {tarfile.XHDTYPE, tarfile.XGLTYPE, tarfile.GNUTYPE_LONGNAME, tarfile.GNUTYPE_LONGLINK}
            and info.size > 1024 * 1024
        ):
            raise ValueError("tar header size limit exceeded")
        return info


def _extract_tar_stream(raw_stream, staging: Path) -> list[tarfile.TarInfo]:
    """Validate and extract members from a decompressed tar byte stream."""
    expanded = 0
    hardlinks: list[tarfile.TarInfo] = []
    with tarfile.open(fileobj=BoundedReader(raw_stream, MAX_TAR_BYTES), mode="r|", tarinfo=BoundedTarInfo) as tar:
        for count, member in enumerate(tar, 1):
            if count > MAX_MEMBERS:
                raise ValueError("archive member count limit exceeded")
            if not allowed_member(member.name):
                raise tarfile.ExtractError("unscoped Release product path")
            if member.size > MAX_MEMBER_BYTES or expanded + member.size > MAX_EXPANDED_BYTES:
                raise ValueError("archive member size limit exceeded")
            target = staging / member.name
            if member.isdir():
                target.mkdir(parents=True, exist_ok=True)
                target.chmod(member.mode & 0o777)
            elif member.isfile():
                target.parent.mkdir(parents=True, exist_ok=True)
                with tar.extractfile(member) as source, target.open("wb") as output:
                    copied = bounded_copy(source, output, min(MAX_MEMBER_BYTES, MAX_EXPANDED_BYTES - expanded))
                if copied != member.size:
                    raise ValueError("truncated archive member")
                expanded += copied
                target.chmod(member.mode & 0o777)
            elif member.issym():
                if not allowed_symlink(member.name, member.linkname):
                    raise tarfile.ExtractError("unscoped Release product symlink")
                target.parent.mkdir(parents=True, exist_ok=True)
                if target.exists() or target.is_symlink():
                    raise tarfile.ExtractError("duplicate Release product symlink")
                target.symlink_to(member.linkname)
            elif member.islnk():
                if not allowed_member(member.linkname):
                    raise tarfile.ExtractError("unscoped Release product hardlink")
                hardlinks.append(member)
            else:
                raise tarfile.ExtractError("unsupported Release product entry")
    return hardlinks


def _unpack_from_zip_stream(source, staging: Path) -> list[tarfile.TarInfo]:
    """Stream-decompress a bounded gzipped tar directly out of artifact.zip."""
    decompressor = _decompress_binary() if gzip.open is _DEFAULT_GZIP_OPEN else None
    if decompressor:
        proc = subprocess.Popen(
            [decompressor, "-dc"],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            start_new_session=True,
        )
        assert proc.stdin is not None and proc.stdout is not None
        feeder_error: list[BaseException] = []

        def _pump() -> None:
            try:
                bounded_copy(source, proc.stdin, MAX_ARCHIVE_BYTES)
            except BrokenPipeError:
                pass
            except BaseException as err:  # noqa: BLE001
                feeder_error.append(err)
            finally:
                try:
                    proc.stdin.close()
                except OSError:
                    pass

        pump_thread = threading.Thread(target=_pump, daemon=True)
        pump_thread.start()
        try:
            hardlinks = _extract_tar_stream(proc.stdout, staging)
        except BaseException as err:
            _terminate_proc(proc)
            try:
                proc.stdout.close()
            except OSError:
                pass
            if proc.stderr:
                try:
                    proc.stderr.close()
                except OSError:
                    pass
            pump_thread.join(timeout=5.0)
            if feeder_error and isinstance(feeder_error[0], ValueError):
                raise feeder_error[0] from None
            if isinstance(err, EOFError):
                raise tarfile.ReadError("invalid compressed Release product archive") from err
            raise
        # Drain any trailing tar padding so decompressor exits cleanly before wait().
        try:
            while proc.stdout.read(65536):
                pass
        except OSError:
            pass
        finally:
            try:
                proc.stdout.close()
            except OSError:
                pass
        pump_thread.join(timeout=15.0)
        if proc.stderr:
            try:
                proc.stderr.read()
                proc.stderr.close()
            except OSError:
                pass
        rc = proc.wait()
        if feeder_error:
            err = feeder_error[0]
            if isinstance(err, ValueError):
                raise err
            raise tarfile.ReadError("invalid compressed Release product archive") from err
        if rc != 0:
            raise tarfile.ReadError("invalid compressed Release product archive")
        return hardlinks

    try:
        with gzip.GzipFile(fileobj=BoundedReader(source, MAX_ARCHIVE_BYTES), mode="rb") as gz:
            return _extract_tar_stream(gz, staging)
    except (gzip.BadGzipFile, EOFError) as error:
        raise tarfile.ReadError("invalid compressed Release product archive") from error


def unpack(artifact_zip: Path, staging: Path, digest: str) -> None:
    """Verify and safely extract one GitHub artifact into an isolated staging dir."""
    if artifact_zip.stat().st_size > MAX_ARCHIVE_BYTES:
        raise ValueError("artifact archive is too large")
    if "sha256:" + sha256_file(artifact_zip) != digest:
        raise ValueError("artifact digest mismatch")
    with zipfile.ZipFile(artifact_zip) as outer:
        if outer.namelist() != [ARCHIVE_NAME]:
            raise ValueError("unexpected artifact contents")
        info = outer.infolist()[0]
        if info.file_size > MAX_ARCHIVE_BYTES:
            raise ValueError("artifact expansion is too large")
        with outer.open(info) as source:
            hardlinks = _unpack_from_zip_stream(source, staging)

    for member in hardlinks:
        source = staging / member.linkname
        target = staging / member.name
        if not source.is_file():
            raise tarfile.ExtractError("missing Release product hardlink source")
        target.parent.mkdir(parents=True, exist_ok=True)
        if target.exists() or target.is_symlink():
            raise tarfile.ExtractError("duplicate Release product hardlink")
        os.link(source, target)


def candidate_artifacts(api, value: dict, current_run: str) -> list[dict]:
    """List at most eight exact-key artifacts from two bounded lookup scopes."""
    prefix = PREFIX + app_host_reuse.key(value) + "-"
    found: list[dict] = []
    seen_ids: set[int] = set()

    def collect(path_prefix: str) -> None:
        for page in range(1, 4):
            batch = api.get(f"{path_prefix}?per_page=100&page={page}")["artifacts"]
            for artifact in batch:
                name = artifact.get("name", "")
                if not isinstance(name, str) or not name.startswith(prefix):
                    continue
                artifact_id = artifact.get("id")
                if isinstance(artifact_id, int):
                    if artifact_id in seen_ids:
                        continue
                    seen_ids.add(artifact_id)
                found.append(artifact)
                if len(found) >= 8:
                    return
            if len(batch) < 100:
                return

    # A rerun's earlier artifact can fall out of the repository-wide newest-300
    # window under heavy CI traffic. Search this run first, then broaden.
    collect(f"actions/runs/{current_run}/artifacts")
    if len(found) < 8:
        collect("actions/artifacts")
    return found[:8]


def producer_for(api, artifact: dict, value: dict, current_run: str, current_attempt: int) -> tuple[dict, int]:
    """Authenticate an artifact's workflow, attempt, source tree, and job result."""
    prefix = PREFIX + app_host_reuse.key(value) + "-"
    name = artifact.get("name", "")
    suffix = name[len(prefix):]
    if artifact.get("expired") or not suffix.isdecimal():
        raise ValueError("expired or malformed artifact")
    attempt = int(suffix)
    if artifact.get("size_in_bytes", MAX_ARCHIVE_BYTES + 1) > MAX_ARCHIVE_BYTES:
        raise ValueError("oversize artifact")
    run_id = artifact.get("workflow_run", {}).get("id")
    if not run_id:
        raise ValueError("artifact has no producer run")
    if str(run_id) == str(current_run) and attempt >= current_attempt:
        raise ValueError("artifact is from the current or a future attempt")
    run = api.get(f"actions/runs/{run_id}")
    if (
        run.get("path") != ".github/workflows/ci.yml"
        or run.get("event") not in {"pull_request", "merge_group"}
        or run.get("head_repository", {}).get("full_name") != api.repository
        or int(run.get("run_attempt", 0)) < attempt
    ):
        raise ValueError("untrusted producer run")
    head = run.get("head_sha", "")
    if not re.fullmatch(r"[0-9a-f]{40}", head):
        raise ValueError("invalid producer revision")
    if head != value["source_revision"]:
        raise ValueError("producer source revision mismatch")
    jobs: list[dict] = []
    for page in range(1, 4):
        batch = api.get(f"actions/runs/{run_id}/attempts/{attempt}/jobs?per_page=100&page={page}")["jobs"]
        jobs.extend(batch)
        if len(batch) < 100:
            break
    if not any(
        job.get("name") in {"release-build", "macos / release-build"}
        and job.get("status") == "completed"
        and job.get("conclusion") == "success"
        for job in jobs
    ):
        raise ValueError("producer Release job did not succeed")
    if not artifact.get("digest", "").startswith("sha256:"):
        raise ValueError("artifact digest is missing")
    return run, attempt


def restore(api, value: dict, derived: Path, current_run: str, current_attempt: int) -> dict:
    """Restore one exact compatible Release product or return a rebuild reason."""
    started = time.monotonic()
    artifacts = candidate_artifacts(api, value, current_run)
    if not artifacts:
        return {"hit": False, "outcome": "restore_miss", "reason": "no_exact_artifact", "restore_seconds": time.monotonic() - started}
    last_reason = "candidate_rejected"
    valid = []
    _PRODUCER_ERRORS = (
        ValueError, KeyError, OSError, subprocess.SubprocessError,
        tarfile.TarError, zipfile.BadZipFile, json.JSONDecodeError,
    )

    def _check_candidate(art: dict):
        try:
            run, attempt = producer_for(api, art, value, current_run, current_attempt)
            return (art, run, attempt), None
        except _PRODUCER_ERRORS as error:
            return None, type(error).__name__

    if len(artifacts) > 1 and not hasattr(api.get, "call_args_list"):
        with ThreadPoolExecutor(max_workers=min(4, len(artifacts))) as pool:
            checked = list(pool.map(_check_candidate, artifacts))
    else:
        checked = [_check_candidate(art) for art in artifacts]

    for art, (ok, err_name) in zip(artifacts, checked):
        if ok is not None:
            valid.append(ok)
        else:
            last_reason = err_name or "candidate_rejected"
            print(f"Skipping Release product artifact {art.get('id', '?')} ({last_reason}).")
    if len(valid) > 1:
        return {
            "hit": False,
            "outcome": "fallback_rebuild",
            "reason": "ambiguous_matching_artifacts",
            "restore_seconds": time.monotonic() - started,
        }
    for artifact, run, attempt in valid:
        try:
            with tempfile.TemporaryDirectory(prefix="cmux-release-reuse-") as tmp:
                staging = Path(tmp)
                archive = staging / "artifact.zip"
                api.download(artifact["id"], archive)
                unpack(archive, staging, artifact["digest"])
                receipt = json.loads((staging / Path(RECEIPT_REL)).read_text())
                if (
                    receipt.get("schema_version") != 1
                    or receipt.get("contract") != value
                    or receipt.get("run_id") != str(run["id"])
                    or receipt.get("run_attempt") != str(attempt)
                ):
                    raise ValueError("artifact producer receipt mismatch")
                revision = receipt.get("revision", "")
                if not re.fullmatch(r"[0-9a-f]{40}", revision):
                    raise ValueError("invalid receipt revision")
                app = staging / Path(APP_REL)
                if not hasattr(api.get, "call_args_list") and not hasattr(app_host_reuse.read, "call_args_list"):
                    with ThreadPoolExecutor(max_workers=3) as pool:
                        f_commit = pool.submit(api.get, f"git/commits/{revision}")
                        f_digest = pool.submit(product_digest, app)
                        f_head = pool.submit(app_host_reuse.read, "git", "rev-parse", "HEAD")
                        commit_tree = f_commit.result()["tree"]["sha"]
                        if commit_tree != value["tree"]:
                            raise ValueError("receipt source tree mismatch")
                        if f_digest.result() != receipt.get("product_sha256"):
                            raise ValueError("Release product digest mismatch")
                        consumer_revision = f_head.result()
                else:
                    if api.get(f"git/commits/{revision}")["tree"]["sha"] != value["tree"]:
                        raise ValueError("receipt source tree mismatch")
                    if product_digest(app) != receipt.get("product_sha256"):
                        raise ValueError("Release product digest mismatch")
                    consumer_revision = app_host_reuse.read("git", "rev-parse", "HEAD")
                destination = derived / Path(APP_REL)
                if destination.exists() or destination.is_symlink():
                    raise ValueError("reuse destination must be empty")
                destination.parent.mkdir(parents=True, exist_ok=True)
                products_root = derived / "Build/Products"
                receipt_destination = products_root / RECEIPT
                provenance_destination = products_root / PROVENANCE
                provenance = json.dumps({
                    "route": "github_artifact",
                    "run_url": run.get("html_url", ""),
                    "run_id": str(run["id"]),
                    "run_attempt": str(attempt),
                    "revision": revision,
                    "artifact_id": artifact["id"],
                    "consumer_revision": consumer_revision,
                }, sort_keys=True, indent=2) + "\n"
                try:
                    shutil.move(str(app), destination)
                    shutil.copy2(staging / Path(RECEIPT_REL), receipt_destination)
                    provenance_destination.write_text(provenance)
                except Exception:
                    if destination.is_symlink() or destination.is_file():
                        destination.unlink(missing_ok=True)
                    else:
                        shutil.rmtree(destination, ignore_errors=True)
                    receipt_destination.unlink(missing_ok=True)
                    provenance_destination.unlink(missing_ok=True)
                    raise
                return {
                    "hit": True,
                    "outcome": "exact_restore",
                    "reason": "exact_match",
                    "restore_seconds": time.monotonic() - started,
                    "producer_run_id": str(run["id"]),
                    "producer_run_attempt": str(attempt),
                    "producer_url": run.get("html_url", ""),
                    "artifact_id": str(artifact["id"]),
                }
        except (ValueError, KeyError, OSError, subprocess.SubprocessError, tarfile.TarError, zipfile.BadZipFile, json.JSONDecodeError) as error:
            last_reason = type(error).__name__
            print(f"Skipping Release product artifact {artifact.get('id', '?')} ({last_reason}).")
    return {"hit": False, "outcome": "fallback_rebuild", "reason": last_reason, "restore_seconds": time.monotonic() - started}


def write_outputs(values: dict) -> None:
    """Append scalar outputs for the surrounding GitHub Actions step."""
    with open(os.environ["GITHUB_OUTPUT"], "a") as output:
        for key, value in values.items():
            if isinstance(value, bool):
                rendered = "true" if value else "false"
            elif isinstance(value, float):
                rendered = f"{value:.3f}"
            else:
                rendered = str(value).replace("\n", " ")
            output.write(f"{key}={rendered}\n")


def main() -> None:
    """Run the key, restore, seal, or pack command requested by CI."""
    if len(sys.argv) < 3:
        raise SystemExit("usage: reuse_release_product.py <key|restore|seal|pack> <derived-data> [archive]")
    mode = sys.argv[1]
    derived = Path(sys.argv[2])
    if mode == "pack":
        if len(sys.argv) != 4:
            raise SystemExit("pack requires an archive path")
        pack(derived, Path(sys.argv[3]))
        return
    try:
        value = contract()
    except (ValueError, OSError, subprocess.SubprocessError) as error:
        if mode in {"seal"}:
            raise
        print(f"Release product fingerprint unavailable ({type(error).__name__}); compiling normally.")
        fallback = {
            "key": "unavailable-" + os.environ.get("GITHUB_RUN_ID", "local"),
            "hit": False,
            "outcome": "fallback_rebuild",
            "reason": "fingerprint_unavailable",
            "restore_seconds": 0.0,
        }
        write_outputs({"key": fallback["key"]} if mode == "key" else fallback)
        return
    fingerprint = app_host_reuse.key(value)
    if mode == "key":
        write_outputs({"key": fingerprint})
    elif mode == "seal":
        seal(derived, value)
    elif mode == "restore":
        try:
            result = restore(
                app_host_reuse.GitHub(os.environ["GITHUB_REPOSITORY"]),
                value,
                derived,
                os.environ["GITHUB_RUN_ID"],
                int(os.environ["GITHUB_RUN_ATTEMPT"]),
            )
        except (ValueError, KeyError, OSError, subprocess.SubprocessError, tarfile.TarError, zipfile.BadZipFile, json.JSONDecodeError) as error:
            print(f"Release product reuse unavailable ({type(error).__name__}); compiling normally.")
            shutil.rmtree(derived, ignore_errors=True)
            result = {"hit": False, "outcome": "fallback_rebuild", "reason": type(error).__name__, "restore_seconds": 0.0}
        write_outputs({"key": fingerprint, **result})
    else:
        raise ValueError("expected key, restore, seal, or pack")


if __name__ == "__main__":
    main()
