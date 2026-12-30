#!/usr/bin/env python3
"""Fail-open Prism CAS (prism-artifact) + prismd L1 Action Cache adapter for r2-cache.sh.

Adds a fast local NVMe Prism CAS + prismd L1 Action Cache tier (with Buck2
zero-copy output-digest early cutoff) ahead of Cloudflare R2 HTTPS + tar.zst
downloads in ``scripts/ci/r2-cache.sh`` (invoked across 45+ CI workflow steps):

  - ``restore``: probes ``prismd`` L1 AC (``ci-r2-cache`` scope) +
    ``prism-artifact has --check-blobs`` for exact ``(namespace, key)`` hits.
    Checks an external zero-pollution stamp in ``<store>/.r2-prism-stamps/``
    (never writing dotfiles inside ``<dest>``) to short-circuit via Buck2
    zero-copy early cutoff (``bytes_restored=0``) when ``<dest>`` already holds
    the verified tree unmodified; otherwise materializes into a same-filesystem
    staging dir and swaps into ``<dest>`` strictly via ``rename(2)`` (never
    copy-and-delete, safe on overlayfs ``EXDEV``), verifying ``--parent-pid``
    is still alive before swapping.
  - ``store``: checks whether ``prismd`` AC + CAS already hold an intact
    verified entry for the immutable ``(namespace, key)`` (output-digest early
    cutoff); otherwise runs ``prism-artifact store`` and writes a compact JSON
    receipt to ``prismd`` L1 AC.

Activation & hermeticity guard:
  - Activates only when an explicit Prism store (``CMUX_R2_CACHE_PRISM_STORE``
    or ``PRISM_ARTIFACT_STORE``) is configured OR a live ``prismd`` daemon
    socket is reachable, ensuring hermetic tests without ``prismd`` or explicit
    store configuration neither pollute ``$HOME`` nor intercept host-store tests.

Strict fail-open & Rule #0 invariants:
  - Honors Yield-If-Set on ``PRISM_DAEMON_SOCKET`` and ``PRISM_ARTIFACT_BIN``
    (including ``""``).
  - Honors ``CMUX_PRISMD_DISABLE=1``, ``CMUX_PRISM_DAEMON=0|off|false|no``,
    ``CMUX_R2_CACHE_NO_PRISM_CACHE=1``, and ``CI_CACHE_R2_NO_PRISM_CACHE=1``.
"""
from __future__ import annotations

import argparse
from collections.abc import Mapping
import hashlib
import http.client
import json
import os
from pathlib import Path
import re
import secrets
import shutil
import socket
import subprocess
import sys
import tempfile
import time

try:
    import pwd
except ImportError:  # Windows
    pwd = None

PRISM_AC_SCOPE = "ci-r2-cache"
PRISM_AC_SCHEMA = "cmux-r2-cache-cas/v1"
PRISM_AC_TTL_S = 14 * 24 * 3600
PRISM_CONNECT_TIMEOUT_S = 0.5
PRISM_IO_TIMEOUT_S = 2.0
PRISM_CMD_TIMEOUT_S = 120.0
PRISM_MAX_RECEIPT_BYTES = 16384
PRISM_DEFAULT_SOCKETS = (
    "/run/cmux-prismd/prismd.sock",
    "/run/prismd/prismd.sock",
    "/var/run/prismd/prismd.sock",
    "/tmp/prismd.sock",
)
PRISM_DEFAULT_BINS = ("/opt/cmux/prism/prism-artifact",)
_KEY_RE = re.compile(r"^[A-Za-z0-9._-]+$")
_NS_RE = re.compile(r"^[A-Za-z0-9._/-]+$")
_HEX64_RE = re.compile(r"^[0-9a-f]{64}$")
_STAMP_SAMPLE_LIMIT = 8
_STAMP_MAX_SCAN_ENTRIES = 20000


class _PrismUnixConn(http.client.HTTPConnection):
    def __init__(self, sock_path: str, timeout: float = PRISM_IO_TIMEOUT_S) -> None:
        super().__init__("localhost", timeout=timeout)
        self._sock_path = sock_path

    def connect(self) -> None:
        s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        s.settimeout(self.timeout)
        s.connect(self._sock_path)
        self.sock = s


def _real_home(env: Mapping[str, str] | None = None) -> str:
    e = os.environ if env is None else env
    home = (e.get("HOME") or "").strip()
    if home:
        return home
    if pwd is not None:
        try:
            return pwd.getpwuid(os.getuid()).pw_dir
        except KeyError:
            pass
    return str(Path.home())


def is_cache_disabled(env: Mapping[str, str] | None = None) -> bool:
    e = os.environ if env is None else env
    for var in ("CMUX_R2_CACHE_NO_PRISM_CACHE", "CI_CACHE_R2_NO_PRISM_CACHE"):
        if (e.get(var) or "").strip().lower() in ("1", "true", "yes", "on"):
            return True
    if (e.get("CMUX_PRISMD_DISABLE") or "").strip().lower() in ("1", "true", "yes"):
        return True
    if (e.get("CMUX_PRISM_DAEMON") or "").strip().lower() in ("0", "off", "false", "no"):
        return True
    return False


def probe_socket(path: str, timeout_s: float = PRISM_CONNECT_TIMEOUT_S) -> bool:
    if not path or not hasattr(socket, "AF_UNIX") or not os.path.exists(path):
        return False
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    try:
        s.settimeout(timeout_s)
        s.connect(path)
        return True
    except OSError:
        return False
    finally:
        try:
            s.close()
        except OSError:
            pass


def resolve_prismd_socket(env: Mapping[str, str] | None = None) -> str:
    """Resolve prismd socket with strict Rule #0 Yield-If-Set semantics."""
    if not hasattr(socket, "AF_UNIX"):
        return ""
    e = os.environ if env is None else env
    if is_cache_disabled(e):
        return ""
    if "PRISM_DAEMON_SOCKET" in e:
        explicit = (e.get("PRISM_DAEMON_SOCKET") or "").strip()
        return explicit if (explicit and probe_socket(explicit)) else ""
    candidates: list[str] = []
    cmux_sock = (e.get("CMUX_PRISMD_SOCKET") or "").strip()
    if cmux_sock:
        candidates.append(cmux_sock)
    candidates.extend(PRISM_DEFAULT_SOCKETS)
    seen: set[str] = set()
    for cand in candidates:
        if not cand or cand in seen:
            continue
        seen.add(cand)
        if probe_socket(cand):
            return cand
    return ""


def _is_executable_file(path: str) -> bool:
    if not path:
        return False
    try:
        return os.path.isfile(path) and os.access(path, os.X_OK)
    except OSError:
        return False


def resolve_prism_artifact_bin(env: Mapping[str, str] | None = None) -> str:
    """Resolve prism-artifact binary with strict Rule #0 Yield-If-Set semantics."""
    e = os.environ if env is None else env
    if is_cache_disabled(e):
        return ""
    if "PRISM_ARTIFACT_BIN" in e:
        explicit = (e.get("PRISM_ARTIFACT_BIN") or "").strip()
        return explicit if _is_executable_file(explicit) else ""
    candidates: list[str] = list(PRISM_DEFAULT_BINS)
    which_bin = shutil.which("prism-artifact", path=e.get("PATH"))
    if which_bin:
        candidates.append(which_bin)
    for cand in candidates:
        if _is_executable_file(cand):
            return cand
    return ""


def resolve_artifact_store(
    *,
    explicit_store: str | None = None,
    sock_path: str = "",
    env: Mapping[str, str] | None = None,
) -> str:
    """Resolve Prism CAS store path, or "" if inactive (neither explicit store nor live prismd)."""
    if explicit_store:
        return explicit_store
    e = os.environ if env is None else env
    for var in ("CMUX_R2_CACHE_PRISM_STORE", "PRISM_ARTIFACT_STORE"):
        val = (e.get(var) or "").strip()
        if val:
            return val
    if not sock_path:
        return ""
    for cache_var in ("CMUX_CI_CACHE_DIR", "CMUX_CI_CACHE", "RUNNER_TOOL_CACHE"):
        base = (e.get(cache_var) or "").strip()
        if base:
            return os.path.join(base, "prism-artifacts")
    return os.path.join(_real_home(e), ".cache", "cmux-ci", "prism-artifacts")


def _valid_coords(namespace: str, key: str) -> bool:
    if not namespace or not key or ".." in namespace or ".." in key:
        return False
    return bool(_NS_RE.match(namespace) and _KEY_RE.match(key))


def artifact_key_for(namespace: str, key: str) -> str:
    digest = hashlib.sha256(
        f"{PRISM_AC_SCHEMA}\0{namespace}\0{key}".encode("utf-8")
    ).hexdigest()
    safe_key = key[:48]
    return f"r2cache-{safe_key}-{digest[:16]}"


def ac_digest_for(namespace: str, key: str) -> str:
    payload = {
        "key": key,
        "namespace": namespace,
        "schema": PRISM_AC_SCHEMA,
    }
    raw = json.dumps(payload, sort_keys=True, separators=(",", ":")).encode("utf-8")
    return hashlib.sha256(raw).hexdigest()


def _parse_json(stdout: str) -> dict | None:
    text = stdout.strip()
    if not text:
        return None
    try:
        data = json.loads(text)
    except json.JSONDecodeError:
        return None
    return data if isinstance(data, dict) else None


def _run_prism_artifact(
    bin_path: str,
    args: list[str],
    timeout_s: float = PRISM_CMD_TIMEOUT_S,
) -> tuple[int, dict | None, str]:
    try:
        proc = subprocess.run(
            [bin_path, *args],
            capture_output=True,
            text=True,
            timeout=timeout_s,
            check=False,
        )
    except (OSError, subprocess.SubprocessError) as exc:
        return 1, None, str(exc)
    return proc.returncode, _parse_json(proc.stdout), proc.stderr.strip()


def ac_get_receipt(
    sock_path: str,
    digest: str,
    *,
    namespace: str,
    key: str,
    art_key: str,
) -> dict | None:
    if not sock_path or not _HEX64_RE.match(digest):
        return None
    conn = _PrismUnixConn(sock_path, timeout=PRISM_IO_TIMEOUT_S)
    try:
        conn.request("GET", f"/v1/ac/{PRISM_AC_SCOPE}/{digest}")
        resp = conn.getresponse()
        body = resp.read(PRISM_MAX_RECEIPT_BYTES + 1)
        if resp.status != 200 or len(body) > PRISM_MAX_RECEIPT_BYTES:
            return None
        data = json.loads(body.decode("utf-8"))
        if not isinstance(data, dict):
            return None
        if (
            data.get("schema") != PRISM_AC_SCHEMA
            or data.get("namespace") != namespace
            or data.get("key") != key
            or data.get("artifact_key") != art_key
        ):
            return None
        for hfield in ("manifest_hash", "content_digest"):
            val = data.get(hfield)
            if not isinstance(val, str) or not _HEX64_RE.match(val):
                return None
        return data
    except Exception:
        return None
    finally:
        try:
            conn.close()
        except Exception:
            pass


def ac_put_receipt(sock_path: str, digest: str, receipt: dict) -> bool:
    if not sock_path or not _HEX64_RE.match(digest):
        return False
    body = json.dumps(receipt, sort_keys=True, separators=(",", ":")).encode("utf-8")
    if len(body) > PRISM_MAX_RECEIPT_BYTES:
        return False
    conn = _PrismUnixConn(sock_path, timeout=PRISM_IO_TIMEOUT_S)
    try:
        conn.request(
            "PUT",
            f"/v1/ac/{PRISM_AC_SCOPE}/{digest}",
            body=body,
            headers={
                "Content-Type": "application/json",
                "Content-Length": str(len(body)),
                "X-Prism-TTL-Seconds": str(PRISM_AC_TTL_S),
            },
        )
        resp = conn.getresponse()
        resp.read(4096)
        return 200 <= resp.status < 300
    except Exception:
        return False
    finally:
        try:
            conn.close()
        except Exception:
            pass


def _sha256_file(path: Path) -> str:
    if hasattr(hashlib, "file_digest"):
        with path.open("rb") as fh:
            return hashlib.file_digest(fh, "sha256").hexdigest()
    h = hashlib.sha256()
    with path.open("rb") as fh:
        for chunk in iter(lambda: fh.read(1048576), b""):
            h.update(chunk)
    return h.hexdigest()


def _dir_fingerprint(root: Path) -> dict | None:
    """Compute a fast deterministic tree stat+sample fingerprint without touching root."""
    if root.is_symlink() or not root.is_dir():
        return None
    file_count = 0
    dir_count = 0
    total_bytes = 0
    max_mtime_ns = 0
    tree_hasher = hashlib.sha256()
    sample_candidates: list[tuple[str, int, int, int]] = []
    entries_seen = 0
    try:
        for dirpath, dirnames, filenames in os.walk(root, followlinks=False):
            dirnames.sort()
            filenames.sort()
            rel_dir = os.path.relpath(dirpath, root)
            if rel_dir == ".":
                rel_dir = ""
            d_st = os.lstat(dirpath)
            dir_count += 1
            if d_st.st_mtime_ns > max_mtime_ns:
                max_mtime_ns = d_st.st_mtime_ns
            tree_hasher.update(f"D\0{rel_dir}\0{d_st.st_mtime_ns}\n".encode("utf-8"))
            for fname in filenames:
                entries_seen += 1
                if entries_seen > _STAMP_MAX_SCAN_ENTRIES:
                    return None
                fpath = os.path.join(dirpath, fname)
                st = os.lstat(fpath)
                rel = f"{rel_dir}/{fname}" if rel_dir else fname
                file_count += 1
                total_bytes += st.st_size
                if st.st_mtime_ns > max_mtime_ns:
                    max_mtime_ns = st.st_mtime_ns
                tree_hasher.update(
                    f"F\0{rel}\0{st.st_mode}\0{st.st_size}\0{st.st_mtime_ns}\0{st.st_ino}\n".encode("utf-8")
                )
                if not os.path.islink(fpath) and len(sample_candidates) < _STAMP_SAMPLE_LIMIT:
                    sample_candidates.append((rel, st.st_size, st.st_mtime_ns, st.st_ino))
        samples: list[list[object]] = []
        for rel, size, mtime_ns, ino in sample_candidates:
            samples.append([rel, size, mtime_ns, ino, _sha256_file(root / rel)])
        return {
            "dir_count": dir_count,
            "file_count": file_count,
            "max_mtime_ns": max_mtime_ns,
            "samples": samples,
            "total_bytes": total_bytes,
            "tree_stat_sha256": tree_hasher.hexdigest(),
        }
    except OSError:
        return None


def _stamp_path(store_dir: str, dest_dir: Path) -> Path:
    dest_key = hashlib.sha256(str(dest_dir.resolve()).encode("utf-8")).hexdigest()
    return Path(store_dir) / ".r2-prism-stamps" / f"{dest_key}.json"


def _write_stamp(
    store_dir: str,
    dest_dir: Path,
    *,
    namespace: str,
    key: str,
    manifest_hash: str,
    content_digest: str,
) -> None:
    fp = _dir_fingerprint(dest_dir)
    if fp is None:
        return
    sp = _stamp_path(store_dir, dest_dir)
    payload = {
        "content_digest": content_digest,
        "dest": str(dest_dir.resolve()),
        "fingerprint": fp,
        "key": key,
        "manifest_hash": manifest_hash,
        "namespace": namespace,
        "schema": PRISM_AC_SCHEMA,
    }
    try:
        sp.parent.mkdir(parents=True, exist_ok=True)
        tmp = sp.parent / f".{sp.name}.{os.getpid()}.{secrets.token_hex(4)}.tmp"
        tmp.write_text(json.dumps(payload, sort_keys=True, separators=(",", ":")), encoding="utf-8")
        os.replace(tmp, sp)
    except OSError:
        pass


def _matches_early_cutoff_stamp(
    store_dir: str,
    dest_dir: Path,
    *,
    namespace: str,
    key: str,
    expected_manifest: str,
    expected_digest: str,
) -> bool:
    if not expected_manifest or not expected_digest:
        return False
    sp = _stamp_path(store_dir, dest_dir)
    if not sp.is_file():
        return False
    try:
        data = json.loads(sp.read_text(encoding="utf-8"))
        if not isinstance(data, dict):
            return False
        if (
            data.get("schema") != PRISM_AC_SCHEMA
            or data.get("namespace") != namespace
            or data.get("key") != key
            or data.get("manifest_hash") != expected_manifest
            or data.get("content_digest") != expected_digest
            or data.get("dest") != str(dest_dir.resolve())
        ):
            return False
        saved_fp = data.get("fingerprint")
        if not isinstance(saved_fp, dict):
            return False
        current_fp = _dir_fingerprint(dest_dir)
        return current_fp == saved_fp
    except Exception:
        return False


def _pid_alive(pid: int | None) -> bool:
    if pid is None or pid <= 0:
        return True
    try:
        os.kill(pid, 0)
        return True
    except ProcessLookupError:
        return False
    except PermissionError:
        return True
    except OSError:
        return False


def _atomic_rename_swap_dir(staged: Path, dest: Path) -> None:
    """Swap staged into dest strictly using rename(2) (never copy-and-delete)."""
    if not dest.exists() and not dest.is_symlink():
        os.rename(staged, dest)
        return
    aside = dest.parent / f".{dest.name}.prism-old.{os.getpid()}.{secrets.token_hex(4)}"
    os.rename(dest, aside)
    try:
        os.rename(staged, dest)
    except Exception:
        try:
            os.rename(aside, dest)
        except OSError:
            pass
        raise
    shutil.rmtree(aside, ignore_errors=True)


def store_dir_entry(
    *,
    namespace: str,
    key: str,
    src_dir: Path,
    store_dir: str | None = None,
    env: Mapping[str, str] | None = None,
) -> dict:
    t0 = time.monotonic()
    res: dict = {
        "stored": False,
        "early_cutoff": False,
        "ac_written": False,
        "namespace": namespace,
        "key": key,
        "artifact_key": "",
        "ac_digest": "",
        "reason": "",
    }
    if not _valid_coords(namespace, key) or is_cache_disabled(env):
        res["reason"] = "disabled"
        return res
    art_key = artifact_key_for(namespace, key)
    digest = ac_digest_for(namespace, key)
    res["artifact_key"] = art_key
    res["ac_digest"] = digest
    if src_dir.is_symlink() or not src_dir.is_dir():
        res["reason"] = "missing_src_dir"
        return res
    bin_path = resolve_prism_artifact_bin(env)
    if not bin_path:
        res["reason"] = "no_prism_artifact"
        return res
    sock_path = resolve_prismd_socket(env)
    resolved_store = resolve_artifact_store(explicit_store=store_dir, sock_path=sock_path, env=env)
    if not resolved_store:
        res["reason"] = "inactive"
        return res
    try:
        os.makedirs(resolved_store, exist_ok=True)
    except OSError as exc:
        res["reason"] = f"store_mkdir_failed:{exc}"
        return res

    # Output-digest early cutoff for immutable (namespace, key): if prismd AC + CAS
    # already hold a verified intact manifest, skip re-packing.
    if sock_path:
        existing = ac_get_receipt(
            sock_path, digest, namespace=namespace, key=key, art_key=art_key
        )
        if existing:
            mh = str(existing["manifest_hash"])
            rc, cand, _ = _run_prism_artifact(
                bin_path, ["has", "--store", resolved_store, "--manifest", mh, "--check-blobs"]
            )
            if (
                rc == 0
                and cand
                and cand.get("present") is True
                and str(cand.get("content_digest") or "") == str(existing["content_digest"])
            ):
                res.update(
                    {
                        "stored": True,
                        "early_cutoff": True,
                        "store": resolved_store,
                        "manifest_hash": mh,
                        "content_digest": str(existing["content_digest"]),
                        "elapsed_ms": round((time.monotonic() - t0) * 1000.0, 2),
                    }
                )
                return res

    gen_id = f"{int(time.time())}-{os.getpid()}-{secrets.token_hex(4)}"
    rc, data, stderr = _run_prism_artifact(
        bin_path,
        [
            "store",
            "--store",
            resolved_store,
            "--target",
            str(src_dir),
            "--key",
            art_key,
            "--gen",
            gen_id,
        ],
    )
    if rc != 0 or not data:
        res["reason"] = f"store_failed:{stderr or rc}"
        return res

    manifest_hash = str(data.get("manifest_hash") or "")
    content_digest = str(data.get("content_digest") or "")
    if not _HEX64_RE.match(manifest_hash) or not _HEX64_RE.match(content_digest):
        res["reason"] = "invalid_store_metadata"
        return res

    res.update(
        {
            "stored": True,
            "store": resolved_store,
            "manifest_hash": manifest_hash,
            "content_digest": content_digest,
            "files": int(data.get("files") or 0),
            "logical_bytes": int(data.get("logical_bytes") or 0),
        }
    )

    if sock_path:
        receipt = {
            "artifact_key": art_key,
            "content_digest": content_digest,
            "key": key,
            "manifest_hash": manifest_hash,
            "namespace": namespace,
            "schema": PRISM_AC_SCHEMA,
        }
        res["ac_written"] = ac_put_receipt(sock_path, digest, receipt)

    res["elapsed_ms"] = round((time.monotonic() - t0) * 1000.0, 2)
    return res


def restore_dir_entry(
    *,
    namespace: str,
    key: str,
    dest_dir: Path,
    store_dir: str | None = None,
    parent_pid: int | None = None,
    env: Mapping[str, str] | None = None,
) -> dict:
    t0 = time.monotonic()
    res: dict = {
        "hit": False,
        "early_cutoff": False,
        "source": "miss",
        "namespace": namespace,
        "key": key,
        "artifact_key": "",
        "ac_digest": "",
        "reason": "",
    }
    if not _valid_coords(namespace, key) or is_cache_disabled(env):
        res["reason"] = "disabled"
        return res
    art_key = artifact_key_for(namespace, key)
    digest = ac_digest_for(namespace, key)
    res["artifact_key"] = art_key
    res["ac_digest"] = digest

    bin_path = resolve_prism_artifact_bin(env)
    if not bin_path:
        res["reason"] = "no_prism_artifact"
        return res
    sock_path = resolve_prismd_socket(env)
    resolved_store = resolve_artifact_store(explicit_store=store_dir, sock_path=sock_path, env=env)
    if not resolved_store or not os.path.isdir(resolved_store):
        res["reason"] = "store_missing"
        return res

    receipt = (
        ac_get_receipt(sock_path, digest, namespace=namespace, key=key, art_key=art_key)
        if sock_path
        else None
    )
    expected_manifest = str(receipt["manifest_hash"]) if receipt else ""
    expected_digest = str(receipt["content_digest"]) if receipt else ""

    # Buck2 zero-copy early cutoff: if dest_dir already matches the verified external
    # stamp (no files added/removed/modified), skip materialization completely.
    if expected_manifest and expected_digest and _matches_early_cutoff_stamp(
        resolved_store,
        dest_dir,
        namespace=namespace,
        key=key,
        expected_manifest=expected_manifest,
        expected_digest=expected_digest,
    ):
        res.update(
            {
                "hit": True,
                "early_cutoff": True,
                "source": "early_cutoff",
                "store": resolved_store,
                "manifest_hash": expected_manifest,
                "content_digest": expected_digest,
                "bytes_restored": 0,
                "elapsed_ms": round((time.monotonic() - t0) * 1000.0, 2),
            }
        )
        return res

    selector: list[str] | None = None
    has_data: dict | None = None
    source_kind = "cas_key"

    if receipt:
        rc, cand, _ = _run_prism_artifact(
            bin_path, ["has", "--store", resolved_store, "--manifest", expected_manifest, "--check-blobs"]
        )
        if rc == 0 and cand and cand.get("present") is True:
            if str(cand.get("content_digest") or "") != expected_digest:
                res["reason"] = "ac_digest_mismatch"
                return res
            selector = ["--manifest", expected_manifest]
            has_data = cand
            source_kind = "prismd_ac+cas"

    if selector is None:
        rc, cand, _ = _run_prism_artifact(
            bin_path, ["has", "--store", resolved_store, "--key", art_key, "--check-blobs"]
        )
        if rc != 0 or not cand or cand.get("present") is not True:
            res["reason"] = "cas_miss"
            return res
        if expected_digest and str(cand.get("content_digest") or "") != expected_digest:
            res["reason"] = "ac_digest_mismatch"
            return res
        selector = ["--key", art_key]
        has_data = cand
        source_kind = "prismd_verified+cas_key" if expected_digest else "cas_key"

    dest_dir.parent.mkdir(parents=True, exist_ok=True)
    tmp_dir: Path | None = Path(
        tempfile.mkdtemp(prefix=f".{dest_dir.name}.prism-tmp.", dir=str(dest_dir.parent))
    )
    try:
        rc, mat_data, stderr = _run_prism_artifact(
            bin_path,
            ["materialize", "--store", resolved_store, *selector, "--dest", str(tmp_dir)],
        )
        if rc != 0 or not mat_data:
            res["reason"] = f"materialize_failed:{stderr or rc}"
            return res
        if not _pid_alive(parent_pid):
            res["reason"] = "parent_gone"
            return res
        _atomic_rename_swap_dir(tmp_dir, dest_dir)
        tmp_dir = None
        mh = str((has_data or {}).get("manifest_hash") or expected_manifest)
        cd = str((has_data or {}).get("content_digest") or expected_digest)
        if mh and cd:
            _write_stamp(
                resolved_store,
                dest_dir,
                namespace=namespace,
                key=key,
                manifest_hash=mh,
                content_digest=cd,
            )
        res.update(
            {
                "hit": True,
                "source": source_kind,
                "store": resolved_store,
                "manifest_hash": mh,
                "content_digest": cd,
                "bytes_restored": int(mat_data.get("bytes_restored") or 0),
                "cloned_files": int(mat_data.get("cloned_files") or 0),
                "reused_files": int(mat_data.get("reused_files") or 0),
                "elapsed_ms": round((time.monotonic() - t0) * 1000.0, 2),
            }
        )
        return res
    except OSError as exc:
        res["reason"] = f"swap_failed:{exc}"
        return res
    finally:
        if tmp_dir is not None and tmp_dir.exists():
            shutil.rmtree(tmp_dir, ignore_errors=True)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        description="Prism CAS + prismd L1 AC cache tier for r2-cache.sh"
    )
    sub = parser.add_subparsers(dest="cmd", required=True)

    p_restore = sub.add_parser("restore", help="Restore directory for exact (namespace, key) from Prism CAS")
    p_restore.add_argument("--namespace", required=True)
    p_restore.add_argument("--key", required=True)
    p_restore.add_argument("--dest", type=Path, required=True)
    p_restore.add_argument("--store", default=None)
    p_restore.add_argument("--parent-pid", type=int, default=None)
    p_restore.add_argument("--json", action="store_true")

    p_store = sub.add_parser("store", help="Store directory for (namespace, key) into Prism CAS + prismd AC")
    p_store.add_argument("--namespace", required=True)
    p_store.add_argument("--key", required=True)
    p_store.add_argument("--src", type=Path, required=True)
    p_store.add_argument("--store", default=None)
    p_store.add_argument("--json", action="store_true")

    args = parser.parse_args(argv)
    if args.cmd == "restore":
        res = restore_dir_entry(
            namespace=args.namespace,
            key=args.key,
            dest_dir=args.dest,
            store_dir=args.store,
            parent_pid=args.parent_pid,
        )
        if args.json:
            print(json.dumps(res, sort_keys=True))
        return 0 if res.get("hit") else 1
    if args.cmd == "store":
        res = store_dir_entry(
            namespace=args.namespace,
            key=args.key,
            src_dir=args.src,
            store_dir=args.store,
        )
        if args.json:
            print(json.dumps(res, sort_keys=True))
        return 0 if res.get("stored") else 1
    return 2


if __name__ == "__main__":
    raise SystemExit(main())
