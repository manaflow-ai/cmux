#!/usr/bin/env python3
"""Fail-open Prism CAS (prism-artifact) + prismd L1 Action Cache adapter for SwiftPM binary artifacts.

Adds a fast local Prism CAS + prismd L1 Action Cache tier (with Buck2 zero-copy
output-digest early cutoff) ahead of GitHub Releases / curl downloads in
``scripts/ci/swiftpm_prefetch_binary_artifacts.py`` (covering ``GhosttyKit.xcframework``,
``CCmuxAppFFI.xcframework``, ``SwiftUIMacros``, Sparkle, Sentry, and every pinned
SwiftPM binary target zip across Linux Swift CI and fleet Macs):

  - ``restore_artifact``: probes ``prismd`` L1 AC (``ci-swiftpm-binary-artifact`` scope)
    + ``prism-artifact has --check-blobs``; if ``dest_blob`` already matches the
    manifest's pinned 64-hex ``checksum``, short-circuits via Buck2 zero-copy early
    cutoff (``bytes_restored=0``, inode/mtime preserved); otherwise materializes into
    a same-filesystem staging directory, verifies the zip bit-for-bit against
    ``checksum``, and atomically installs it at ``dest_blob``.
  - ``store_artifact``: verifies ``src_blob`` matches ``checksum``, zero-copy hardlinks
    (falling back to ``copy2``) into a staging directory, stores via
    ``prism-artifact store``, and publishes a compact JSON receipt to ``prismd`` L1 AC.

Store scoping note:
  - Resolves ``CMUX_SWIFTPM_BINARY_PRISM_STORE`` -> ``PRISM_ARTIFACT_STORE`` ->
    ``$CMUX_CI_CACHE_DIR/prism-artifacts`` -> ``$CMUX_CI_CACHE/prism-artifacts`` ->
    ``<swiftpm_store>/prism-artifacts`` (when ``swiftpm_store`` is provided) ->
    host cache directory, keeping hermetic temporary-store tests isolated while
    real runners share persistent caches.

Strict fail-open & Rule #0 invariants:
  - Honors Yield-If-Set on ``PRISM_DAEMON_SOCKET`` and ``PRISM_ARTIFACT_BIN`` (including ``""``).
  - Honors ``CMUX_PRISMD_DISABLE=1``, ``CMUX_PRISM_DAEMON=0|off|false|no``, and
    ``CMUX_SWIFTPM_BINARY_NO_PRISM_CACHE=1``.
"""
from __future__ import annotations

import argparse
from collections.abc import Mapping
import hashlib
import http.client
import json
import os
from pathlib import Path
import platform
import re
import secrets
import shutil
import socket
import stat
import subprocess
import sys
import tempfile
import time

try:
    import pwd
except ImportError:  # Windows
    pwd = None

PRISM_AC_SCOPE = "ci-swiftpm-binary-artifact"
PRISM_AC_SCHEMA = "cmux-swiftpm-binary-artifact-cas/v1"
PRISM_AC_TTL_S = 604800
PRISM_CONNECT_TIMEOUT_S = 0.5
PRISM_IO_TIMEOUT_S = 2.0
PRISM_CMD_TIMEOUT_S = 120.0
PRISM_MAX_RECEIPT_BYTES = 16384
PRISM_DEFAULT_SOCKET = "/run/cmux-prismd/prismd.sock"
PRISM_DEFAULT_BINS = ("/opt/cmux/prism/prism-artifact",)
ARTIFACT_FILENAME = "artifact.zip"
_HEX64_RE = re.compile(r"^[0-9a-f]{64}$")


class _PrismUnixConn(http.client.HTTPConnection):
    def __init__(self, sock_path: str, timeout: float = PRISM_IO_TIMEOUT_S) -> None:
        super().__init__("localhost", timeout=timeout)
        self._sock_path = sock_path

    def connect(self) -> None:
        sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        sock.settimeout(self.timeout)
        sock.connect(self._sock_path)
        self.sock = sock


def _real_home(env: Mapping[str, str] | None = None) -> str:
    e = os.environ if env is None else env
    if pwd is not None:
        try:
            return pwd.getpwuid(os.getuid()).pw_dir
        except KeyError:
            pass
    return (e.get("HOME") or "").strip()


def is_cache_disabled(env: Mapping[str, str] | None = None) -> bool:
    e = os.environ if env is None else env
    if (e.get("CMUX_SWIFTPM_BINARY_NO_PRISM_CACHE") or "").strip().lower() in (
        "1",
        "true",
        "yes",
        "on",
    ):
        return True
    if (e.get("CMUX_PRISMD_DISABLE") or "").strip() == "1":
        return True
    if (e.get("CMUX_PRISM_DAEMON") or "").strip().lower() in ("0", "off", "false", "no"):
        return True
    return False


def probe_socket(path: str, timeout_s: float = PRISM_CONNECT_TIMEOUT_S) -> bool:
    if not path or not hasattr(socket, "AF_UNIX"):
        return False
    try:
        st = os.stat(path)
    except OSError:
        return False
    if not stat.S_ISSOCK(st.st_mode):
        return False
    sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    sock.settimeout(timeout_s)
    try:
        sock.connect(path)
        return True
    except OSError:
        return False
    finally:
        try:
            sock.close()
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
    real_home = _real_home(e)
    if real_home:
        candidates.append(os.path.join(real_home, "Library", "Caches", "cmux-prismd", "prismd.sock"))
    env_home = (e.get("HOME") or "").strip()
    if env_home and env_home != real_home:
        candidates.append(os.path.join(env_home, "Library", "Caches", "cmux-prismd", "prismd.sock"))
    candidates.append(PRISM_DEFAULT_SOCKET)
    xdg_runtime = (e.get("XDG_RUNTIME_DIR") or "").strip()
    if xdg_runtime:
        candidates.append(os.path.join(xdg_runtime, "cmux-prismd", "prismd.sock"))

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
        st = os.stat(path)
    except OSError:
        return False
    return stat.S_ISREG(st.st_mode) and os.access(path, os.X_OK)


def resolve_prism_artifact_bin(env: Mapping[str, str] | None = None) -> str:
    e = os.environ if env is None else env
    if is_cache_disabled(e):
        return ""
    if "PRISM_ARTIFACT_BIN" in e:
        explicit = (e.get("PRISM_ARTIFACT_BIN") or "").strip()
        return explicit if _is_executable_file(explicit) else ""

    candidates: list[str] = list(PRISM_DEFAULT_BINS)
    real_home = _real_home(e)
    if real_home:
        candidates.append(os.path.join(real_home, ".local", "bin", "prism-artifact"))
    env_home = (e.get("HOME") or "").strip()
    if env_home and env_home != real_home:
        candidates.append(os.path.join(env_home, ".local", "bin", "prism-artifact"))
    found = shutil.which("prism-artifact", path=e.get("PATH"))
    if found:
        candidates.append(found)

    seen: set[str] = set()
    for cand in candidates:
        if not cand or cand in seen:
            continue
        seen.add(cand)
        if _is_executable_file(cand):
            return cand
    return ""


def resolve_artifact_store(
    *,
    explicit_store: str | None = None,
    swiftpm_store: Path | str | None = None,
    env: Mapping[str, str] | None = None,
) -> str:
    if explicit_store:
        return explicit_store
    e = os.environ if env is None else env
    for var in ("CMUX_SWIFTPM_BINARY_PRISM_STORE", "PRISM_ARTIFACT_STORE"):
        val = (e.get(var) or "").strip()
        if val:
            return val
    for var in ("CMUX_CI_CACHE_DIR", "CMUX_CI_CACHE"):
        ci_cache = (e.get(var) or "").strip()
        if ci_cache:
            return os.path.join(ci_cache, "prism-artifacts")
    if swiftpm_store is not None and str(swiftpm_store).strip():
        return os.path.join(str(swiftpm_store), "prism-artifacts")
    real_home = _real_home(e)
    if real_home:
        if platform.system() == "Darwin":
            return os.path.join(real_home, "Library", "Caches", "cmux-ci", "prism-artifacts")
        noindex = os.path.join(real_home, ".local", "state.noindex")
        if os.path.isdir(noindex):
            return os.path.join(noindex, "prism-artifacts")
        return os.path.join(real_home, ".local", "state", "prism-artifacts")
    return os.path.join(tempfile.gettempdir(), "cmux-prism-artifacts")


def sha256_file(path: Path) -> str:
    if hasattr(hashlib, "file_digest"):
        with path.open("rb") as fh:
            return hashlib.file_digest(fh, "sha256").hexdigest()
    h = hashlib.sha256()
    with path.open("rb") as fh:
        for chunk in iter(lambda: fh.read(1048576), b""):
            h.update(chunk)
    return h.hexdigest()


def artifact_key_for(checksum: str) -> str:
    return f"swiftpm-bin-{checksum}"


def ac_digest_for(checksum: str) -> str:
    payload = {
        "checksum": checksum,
        "schema": PRISM_AC_SCHEMA,
    }
    raw = json.dumps(payload, sort_keys=True, separators=(",", ":")).encode("utf-8")
    return hashlib.sha256(raw).hexdigest()


def _parse_json(stdout: str) -> dict | None:
    text = (stdout or "").strip()
    if not text:
        return None
    try:
        data = json.loads(text)
    except ValueError:
        return None
    return data if isinstance(data, dict) else None


def _run_prism_artifact(
    bin_path: str,
    args: list[str],
    *,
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
    return proc.returncode, _parse_json(proc.stdout), (proc.stderr or "").strip()


def ac_get_receipt(
    sock_path: str,
    digest: str,
    *,
    checksum: str,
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
            or data.get("checksum") != checksum
            or data.get("artifact_key") != art_key
        ):
            return None
        mh = data.get("manifest_hash")
        cd = data.get("content_digest")
        if not (
            isinstance(mh, str)
            and _HEX64_RE.match(mh)
            and isinstance(cd, str)
            and _HEX64_RE.match(cd)
        ):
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


def store_artifact(
    *,
    checksum: str,
    src_blob: Path,
    swiftpm_store: Path | str | None = None,
    store_dir: str | None = None,
    env: Mapping[str, str] | None = None,
) -> dict:
    t0 = time.monotonic()
    res: dict = {
        "stored": False,
        "ac_written": False,
        "checksum": checksum,
        "artifact_key": "",
        "ac_digest": "",
        "reason": "",
    }
    if not _HEX64_RE.match(checksum) or is_cache_disabled(env):
        res["reason"] = "disabled"
        return res
    art_key = artifact_key_for(checksum)
    digest = ac_digest_for(checksum)
    res["artifact_key"] = art_key
    res["ac_digest"] = digest
    if src_blob.is_symlink() or not src_blob.is_file():
        res["reason"] = "missing_blob"
        return res
    try:
        actual_sha = sha256_file(src_blob)
    except OSError as exc:
        res["reason"] = f"read_error:{exc}"
        return res
    if actual_sha != checksum:
        res["reason"] = "sha256_mismatch"
        return res

    bin_path = resolve_prism_artifact_bin(env)
    if not bin_path:
        res["reason"] = "no_prism_artifact"
        return res

    resolved_store = resolve_artifact_store(
        explicit_store=store_dir,
        swiftpm_store=swiftpm_store,
        env=env,
    )
    try:
        os.makedirs(resolved_store, exist_ok=True)
    except OSError as exc:
        res["reason"] = f"store_mkdir_failed:{exc}"
        return res

    # Create staging dir alongside src_blob when writable so os.link is O(1) zero-copy.
    stage_parent: str | None = None
    try:
        if os.access(src_blob.parent, os.W_OK):
            stage_parent = str(src_blob.parent)
    except OSError:
        stage_parent = None
    stage_dir = Path(tempfile.mkdtemp(prefix=".swiftpm-prism-stage.", dir=stage_parent))
    try:
        staged_file = stage_dir / ARTIFACT_FILENAME
        try:
            os.link(src_blob, staged_file)
        except OSError:
            shutil.copy2(src_blob, staged_file)
        gen_id = f"{int(time.time())}-{os.getpid()}-{secrets.token_hex(4)}"
        rc, data, stderr = _run_prism_artifact(
            bin_path,
            [
                "store",
                "--store",
                resolved_store,
                "--target",
                str(stage_dir),
                "--key",
                art_key,
                "--gen",
                gen_id,
            ],
        )
    finally:
        shutil.rmtree(stage_dir, ignore_errors=True)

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

    sock_path = resolve_prismd_socket(env)
    if sock_path:
        receipt = {
            "artifact_key": art_key,
            "checksum": checksum,
            "content_digest": content_digest,
            "manifest_hash": manifest_hash,
            "schema": PRISM_AC_SCHEMA,
        }
        res["ac_written"] = ac_put_receipt(sock_path, digest, receipt)

    res["elapsed_ms"] = round((time.monotonic() - t0) * 1000.0, 2)
    return res


def restore_artifact(
    *,
    checksum: str,
    dest_blob: Path,
    swiftpm_store: Path | str | None = None,
    store_dir: str | None = None,
    env: Mapping[str, str] | None = None,
) -> dict:
    t0 = time.monotonic()
    res: dict = {
        "hit": False,
        "early_cutoff": False,
        "source": "miss",
        "checksum": checksum,
        "artifact_key": "",
        "ac_digest": "",
        "reason": "",
    }
    if not _HEX64_RE.match(checksum) or is_cache_disabled(env):
        res["reason"] = "disabled"
        return res
    art_key = artifact_key_for(checksum)
    digest = ac_digest_for(checksum)
    res["artifact_key"] = art_key
    res["ac_digest"] = digest

    # Buck2 zero-copy early cutoff: if dest_blob already matches checksum, preserve inode/mtime!
    if dest_blob.is_file() and not dest_blob.is_symlink():
        try:
            if sha256_file(dest_blob) == checksum:
                res.update(
                    {
                        "hit": True,
                        "early_cutoff": True,
                        "source": "early_cutoff",
                        "bytes_restored": 0,
                        "elapsed_ms": round((time.monotonic() - t0) * 1000.0, 2),
                    }
                )
                return res
        except OSError:
            pass

    bin_path = resolve_prism_artifact_bin(env)
    if not bin_path:
        res["reason"] = "no_prism_artifact"
        return res
    resolved_store = resolve_artifact_store(
        explicit_store=store_dir,
        swiftpm_store=swiftpm_store,
        env=env,
    )
    if not os.path.isdir(resolved_store):
        res["reason"] = "store_missing"
        return res

    sock_path = resolve_prismd_socket(env)
    receipt = (
        ac_get_receipt(
            sock_path,
            digest,
            checksum=checksum,
            art_key=art_key,
        )
        if sock_path
        else None
    )
    expected_digest = str(receipt["content_digest"]) if receipt else ""

    selector: list[str] | None = None
    has_data: dict | None = None
    source_kind = "cas_key"

    if receipt:
        mh = str(receipt["manifest_hash"])
        rc, cand, _ = _run_prism_artifact(
            bin_path, ["has", "--store", resolved_store, "--manifest", mh, "--check-blobs"]
        )
        if rc == 0 and cand and cand.get("present") is True:
            if str(cand.get("content_digest") or "") != expected_digest:
                res["reason"] = "ac_digest_mismatch"
                return res
            selector = ["--manifest", mh]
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

    dest_blob.parent.mkdir(parents=True, exist_ok=True)
    tmp_dir: Path | None = Path(
        tempfile.mkdtemp(prefix=".swiftpm-bin.prism-tmp.", dir=str(dest_blob.parent))
    )
    staged: Path | None = None
    try:
        rc, mat_data, stderr = _run_prism_artifact(
            bin_path,
            ["materialize", "--store", resolved_store, *selector, "--dest", str(tmp_dir)],
        )
        if rc != 0 or not mat_data:
            res["reason"] = f"materialize_failed:{stderr or rc}"
            return res
        mat_zip = tmp_dir / ARTIFACT_FILENAME
        if mat_zip.is_symlink() or not mat_zip.is_file() or sha256_file(mat_zip) != checksum:
            res["reason"] = "zip_sha256_mismatch"
            return res
        staged = dest_blob.parent / f".{dest_blob.name}.{os.getpid()}.{secrets.token_hex(4)}.tmp"
        os.replace(mat_zip, staged)
        os.replace(staged, dest_blob)
        staged = None
        res.update(
            {
                "hit": True,
                "source": source_kind,
                "store": resolved_store,
                "manifest_hash": str((has_data or {}).get("manifest_hash") or ""),
                "content_digest": str((has_data or {}).get("content_digest") or ""),
                "bytes_restored": int(mat_data.get("bytes_restored") or 0),
                "cloned_files": int(mat_data.get("cloned_files") or 0),
                "reused_files": int(mat_data.get("reused_files") or 0),
                "elapsed_ms": round((time.monotonic() - t0) * 1000.0, 2),
            }
        )
        return res
    except OSError as exc:
        res["reason"] = f"install_failed:{exc}"
        return res
    finally:
        if staged is not None:
            try:
                staged.unlink(missing_ok=True)
            except OSError:
                pass
        if tmp_dir is not None and tmp_dir.exists():
            shutil.rmtree(tmp_dir, ignore_errors=True)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Prism CAS + prismd L1 AC cache for SwiftPM binary artifacts")
    sub = parser.add_subparsers(dest="cmd", required=True)

    p_key = sub.add_parser("key", help="Print artifact key and AC digest for a checksum")
    p_key.add_argument("--checksum", required=True)

    p_res = sub.add_parser("restore", help="Restore verified SwiftPM binary artifact zip from Prism CAS")
    p_res.add_argument("--checksum", required=True)
    p_res.add_argument("--dest", required=True, type=Path)
    p_res.add_argument("--swiftpm-store", type=Path, default=None)
    p_res.add_argument("--store", default=None)

    p_st = sub.add_parser("store", help="Store verified SwiftPM binary artifact zip into Prism CAS")
    p_st.add_argument("--checksum", required=True)
    p_st.add_argument("--src", required=True, type=Path)
    p_st.add_argument("--swiftpm-store", type=Path, default=None)
    p_st.add_argument("--store", default=None)

    args = parser.parse_args(argv)
    if args.cmd == "key":
        if not _HEX64_RE.match(args.checksum):
            print(json.dumps({"error": "invalid_checksum"}))
            return 2
        print(
            json.dumps(
                {
                    "artifact_key": artifact_key_for(args.checksum),
                    "ac_digest": ac_digest_for(args.checksum),
                    "scope": PRISM_AC_SCOPE,
                },
                sort_keys=True,
            )
        )
        return 0
    if args.cmd == "restore":
        out = restore_artifact(
            checksum=args.checksum,
            dest_blob=args.dest,
            swiftpm_store=args.swiftpm_store,
            store_dir=args.store,
        )
        print(json.dumps(out, sort_keys=True))
        return 0 if out.get("hit") else 1
    if args.cmd == "store":
        out = store_artifact(
            checksum=args.checksum,
            src_blob=args.src,
            swiftpm_store=args.swiftpm_store,
            store_dir=args.store,
        )
        print(json.dumps(out, sort_keys=True))
        return 0 if out.get("stored") else 1
    return 2


if __name__ == "__main__":
    sys.exit(main())
