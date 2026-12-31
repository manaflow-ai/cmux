#!/usr/bin/env python3
"""Fail-open Prism CAS (prism-artifact) + prismd L1 Action Cache adapter for ios_ffi_cache.py.

Adds a fast local NVMe Prism CAS + ``prismd`` L1 Action Cache tier (with Buck2
zero-copy output-digest early cutoff) ahead of fleet HTTP / seed downloads for
~157 MiB iOS FFI xcframework + Swift bindings entries in ``scripts/ci/ios_ffi_cache.py``:

  - Strict content-addressed key: keyed directly by ``ios_ffi_cache.py``\x27s
    64-hex cryptographic input key (covering all ~45 input trees, ``rustc``,
    ``cargo``, ``xcodebuild``, iOS/simulator SDK builds, deployment target, and
    host arch). Every restored entry is still verified by ``ios_ffi_cache.verify()``
    against ``manifest.json`` before installation.
  - Buck2 zero-copy early cutoff (zero dotfiles inside ``CACHE/ios-ffi/<key>``):
    - ``restore_entry`` checks an external stat+sample stamp in
      ``<store>/.ios-ffi-stamps/``; if ``dest_entry`` already holds the verified
      tree unmodified, returns ``early_cutoff=True, bytes_restored=0``.
    - ``store_entry`` checks ``prismd`` AC + ``prism-artifact has --manifest <mh>
      --check-blobs`` to skip re-packing immutable keys already intact in CAS.
  - Hermetic activation guard: activates only when ``CMUX_IOS_FFI_PRISM_STORE``
    or ``PRISM_ARTIFACT_STORE`` is set OR a live ``prismd`` socket is reachable.

Strict fail-open & Rule #0 invariants:
  - Honors Yield-If-Set on ``PRISM_DAEMON_SOCKET`` and ``PRISM_ARTIFACT_BIN``
    (including ``""``).
  - Honors ``CMUX_PRISMD_DISABLE=1``, ``CMUX_PRISM_DAEMON=0|off|false|no``, and
    ``CMUX_IOS_FFI_NO_PRISM_CACHE=1``.
"""
from __future__ import annotations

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
import tempfile
import time

try:
    import pwd
except ImportError:  # Windows
    pwd = None

PRISM_AC_SCOPE = "ci-ios-ffi"
PRISM_AC_SCHEMA = "cmux-ios-ffi-cas/v1"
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
    if (e.get("CMUX_IOS_FFI_NO_PRISM_CACHE") or "").strip().lower() in ("1", "true", "yes", "on"):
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
    if explicit_store:
        return explicit_store
    e = os.environ if env is None else env
    for var in ("CMUX_IOS_FFI_PRISM_STORE", "PRISM_ARTIFACT_STORE"):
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


def sha256_file(path: Path) -> str:
    if hasattr(hashlib, "file_digest"):
        with path.open("rb") as fh:
            return hashlib.file_digest(fh, "sha256").hexdigest()
    h = hashlib.sha256()
    with path.open("rb") as fh:
        for chunk in iter(lambda: fh.read(1048576), b""):
            h.update(chunk)
    return h.hexdigest()


def artifact_key_for(ffi_key: str) -> str:
    return f"ios-ffi-{ffi_key[:32]}"


def ac_digest_for(ffi_key: str) -> str:
    payload = {"ffi_key": ffi_key, "schema": PRISM_AC_SCHEMA}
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
        proc = subprocess.run([bin_path, *args], capture_output=True, text=True, timeout=timeout_s, check=False)
    except (OSError, subprocess.SubprocessError) as exc:
        return 1, None, str(exc)
    return proc.returncode, _parse_json(proc.stdout), proc.stderr.strip()


def ac_get_receipt(sock_path: str, digest: str, *, ffi_key: str, art_key: str) -> dict | None:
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
            or data.get("ffi_key") != ffi_key
            or data.get("artifact_key") != art_key
        ):
            return None
        for hfield in ("manifest_hash", "content_digest", "manifest_json_sha256"):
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


def _dir_fingerprint(root: Path) -> dict | None:
    if root.is_symlink() or not root.is_dir() or not (root / "manifest.json").is_file():
        return None
    file_count = 0
    dir_count = 0
    total_bytes = 0
    tree_hasher = hashlib.sha256()
    samples_meta: list[tuple[str, int, int, int]] = []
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
            d_mtime = 0 if rel_dir == "" else d_st.st_mtime_ns
            tree_hasher.update(f"D\0{rel_dir}\0{d_mtime}\n".encode("utf-8"))
            for fname in filenames:
                if rel_dir == "" and fname == "used":
                    continue
                entries_seen += 1
                if entries_seen > _STAMP_MAX_SCAN_ENTRIES:
                    return None
                fpath = os.path.join(dirpath, fname)
                st = os.lstat(fpath)
                rel = f"{rel_dir}/{fname}" if rel_dir else fname
                file_count += 1
                total_bytes += st.st_size
                tree_hasher.update(
                    f"F\0{rel}\0{st.st_mode}\0{st.st_size}\0{st.st_mtime_ns}\0{st.st_ino}\n".encode("utf-8")
                )
                if not os.path.islink(fpath) and len(samples_meta) < _STAMP_SAMPLE_LIMIT:
                    samples_meta.append((rel, st.st_size, st.st_mtime_ns, st.st_ino))
        samples = [[rel, sz, mt, ino, sha256_file(root / rel)] for rel, sz, mt, ino in samples_meta]
        return {
            "dir_count": dir_count,
            "file_count": file_count,
            "samples": samples,
            "total_bytes": total_bytes,
            "tree_stat_sha256": tree_hasher.hexdigest(),
        }
    except OSError:
        return None


def _stamp_path(store_dir: str, dest_dir: Path) -> Path:
    dest_key = hashlib.sha256(str(dest_dir.resolve()).encode("utf-8")).hexdigest()
    return Path(store_dir) / ".ios-ffi-stamps" / f"{dest_key}.json"


def _write_stamp(store_dir: str, dest_dir: Path, *, art_key: str, manifest_hash: str, content_digest: str) -> None:
    fp = _dir_fingerprint(dest_dir)
    if fp is None:
        return
    sp = _stamp_path(store_dir, dest_dir)
    payload = {
        "artifact_key": art_key,
        "content_digest": content_digest,
        "dest": str(dest_dir.resolve()),
        "fingerprint": fp,
        "manifest_hash": manifest_hash,
        "schema": PRISM_AC_SCHEMA,
    }
    try:
        sp.parent.mkdir(parents=True, exist_ok=True)
        tmp = sp.parent / f".{sp.name}.{os.getpid()}.{secrets.token_hex(4)}.tmp"
        tmp.write_text(json.dumps(payload, sort_keys=True, separators=(",", ":")), encoding="utf-8")
        os.replace(tmp, sp)
    except OSError:
        pass


def _matches_stamp(store_dir: str, dest_dir: Path, *, art_key: str, manifest_hash: str, content_digest: str) -> bool:
    sp = _stamp_path(store_dir, dest_dir)
    if not sp.is_file():
        return False
    try:
        data = json.loads(sp.read_text(encoding="utf-8"))
        if not isinstance(data, dict):
            return False
        if (
            data.get("schema") != PRISM_AC_SCHEMA
            or data.get("artifact_key") != art_key
            or data.get("manifest_hash") != manifest_hash
            or data.get("content_digest") != content_digest
            or data.get("dest") != str(dest_dir.resolve())
        ):
            return False
        return _dir_fingerprint(dest_dir) == data.get("fingerprint")
    except Exception:
        return False


def store_entry(
    *,
    ffi_key: str,
    src_entry: Path,
    store_dir: str | None = None,
    env: Mapping[str, str] | None = None,
) -> dict:
    t0 = time.monotonic()
    res: dict = {"stored": False, "early_cutoff": False, "ac_written": False, "reason": ""}
    if not _HEX64_RE.match(ffi_key) or is_cache_disabled(env):
        res["reason"] = "disabled"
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
    manifest_file = src_entry / "manifest.json"
    if src_entry.is_symlink() or not src_entry.is_dir() or not manifest_file.is_file():
        res["reason"] = "missing_entry"
        return res
    art_key = artifact_key_for(ffi_key)
    digest = ac_digest_for(ffi_key)
    res["artifact_key"] = art_key
    res["ac_digest"] = digest
    try:
        manifest_sha = sha256_file(manifest_file)
        os.makedirs(resolved_store, exist_ok=True)
    except OSError as exc:
        res["reason"] = f"io_error:{exc}"
        return res

    if sock_path:
        existing = ac_get_receipt(sock_path, digest, ffi_key=ffi_key, art_key=art_key)
        if existing and existing.get("manifest_json_sha256") == manifest_sha:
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
        ["store", "--store", resolved_store, "--target", str(src_entry), "--key", art_key, "--gen", gen_id],
    )
    if rc != 0 or not data:
        res["reason"] = f"store_failed:{stderr or rc}"
        return res
    mh = str(data.get("manifest_hash") or "")
    cd = str(data.get("content_digest") or "")
    if not (_HEX64_RE.match(mh) and _HEX64_RE.match(cd)):
        res["reason"] = "invalid_store_metadata"
        return res
    res.update(
        {
            "stored": True,
            "store": resolved_store,
            "manifest_hash": mh,
            "content_digest": cd,
            "files": int(data.get("files") or 0),
            "logical_bytes": int(data.get("logical_bytes") or 0),
        }
    )
    if sock_path:
        receipt = {
            "artifact_key": art_key,
            "content_digest": cd,
            "ffi_key": ffi_key,
            "manifest_hash": mh,
            "manifest_json_sha256": manifest_sha,
            "schema": PRISM_AC_SCHEMA,
        }
        res["ac_written"] = ac_put_receipt(sock_path, digest, receipt)
    _write_stamp(resolved_store, src_entry, art_key=art_key, manifest_hash=mh, content_digest=cd)
    res["elapsed_ms"] = round((time.monotonic() - t0) * 1000.0, 2)
    return res


def restore_entry(
    *,
    ffi_key: str,
    dest_entry: Path,
    store_dir: str | None = None,
    env: Mapping[str, str] | None = None,
) -> dict:
    t0 = time.monotonic()
    res: dict = {"hit": False, "early_cutoff": False, "source": "miss", "reason": ""}
    if not _HEX64_RE.match(ffi_key) or is_cache_disabled(env):
        res["reason"] = "disabled"
        return res
    bin_path = resolve_prism_artifact_bin(env)
    if not bin_path:
        res["reason"] = "no_prism_artifact"
        return res
    sock_path = resolve_prismd_socket(env)
    resolved_store = resolve_artifact_store(explicit_store=store_dir, sock_path=sock_path, env=env)
    if not resolved_store or not os.path.isdir(resolved_store):
        res["reason"] = "store_missing"
        return res

    art_key = artifact_key_for(ffi_key)
    digest = ac_digest_for(ffi_key)
    res["artifact_key"] = art_key
    res["ac_digest"] = digest
    receipt = ac_get_receipt(sock_path, digest, ffi_key=ffi_key, art_key=art_key) if sock_path else None
    expected_mh = str(receipt["manifest_hash"]) if receipt else ""
    expected_cd = str(receipt["content_digest"]) if receipt else ""
    expected_msha = str(receipt["manifest_json_sha256"]) if receipt else ""

    if expected_mh and expected_cd and _matches_stamp(
        resolved_store, dest_entry, art_key=art_key, manifest_hash=expected_mh, content_digest=expected_cd
    ):
        res.update(
            {
                "hit": True,
                "early_cutoff": True,
                "source": "early_cutoff",
                "store": resolved_store,
                "manifest_hash": expected_mh,
                "content_digest": expected_cd,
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
            bin_path, ["has", "--store", resolved_store, "--manifest", expected_mh, "--check-blobs"]
        )
        if rc == 0 and cand and cand.get("present") is True:
            if str(cand.get("content_digest") or "") != expected_cd:
                res["reason"] = "ac_digest_mismatch"
                return res
            selector = ["--manifest", expected_mh]
            has_data = cand
            source_kind = "prismd_ac+cas"

    if selector is None:
        rc, cand, _ = _run_prism_artifact(
            bin_path, ["has", "--store", resolved_store, "--key", art_key, "--check-blobs"]
        )
        if rc != 0 or not cand or cand.get("present") is not True:
            res["reason"] = "cas_miss"
            return res
        if expected_cd and str(cand.get("content_digest") or "") != expected_cd:
            res["reason"] = "ac_digest_mismatch"
            return res
        selector = ["--key", art_key]
        has_data = cand
        source_kind = "prismd_verified+cas_key" if expected_cd else "cas_key"

    dest_entry.parent.mkdir(parents=True, exist_ok=True)
    tmp_dir: Path | None = Path(tempfile.mkdtemp(prefix=".tmp.prism.", dir=str(dest_entry.parent)))
    try:
        rc, mat_data, stderr = _run_prism_artifact(
            bin_path, ["materialize", "--store", resolved_store, *selector, "--dest", str(tmp_dir)]
        )
        if rc != 0 or not mat_data or not (tmp_dir / "manifest.json").is_file():
            res["reason"] = f"materialize_failed:{stderr or rc}"
            return res
        if expected_msha and sha256_file(tmp_dir / "manifest.json") != expected_msha:
            res["reason"] = "manifest_sha256_mismatch"
            return res
        try:
            os.rename(tmp_dir, dest_entry)
            tmp_dir = None
        except OSError:
            if not dest_entry.is_dir():
                raise
        mh = str((has_data or {}).get("manifest_hash") or expected_mh)
        cd = str((has_data or {}).get("content_digest") or expected_cd)
        if mh and cd:
            _write_stamp(resolved_store, dest_entry, art_key=art_key, manifest_hash=mh, content_digest=cd)
        res.update(
            {
                "hit": True,
                "source": source_kind,
                "store": resolved_store,
                "manifest_hash": mh,
                "content_digest": cd,
                "bytes_restored": int(mat_data.get("bytes_restored") or 0),
                "cloned_files": int(mat_data.get("cloned_files") or 0),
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
