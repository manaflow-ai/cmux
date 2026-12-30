#!/usr/bin/env python3
"""Fail-open Prism CAS (prism-artifact) + prismd L1 Action Cache adapter for ensure-bun.sh.

Adds a fast local Prism CAS + prismd L1 Action Cache tier (with Buck2 zero-copy
output-digest early cutoff) ahead of GitHub Releases downloads in
``scripts/ci/ensure-bun.sh`` (used by ``ci/steps.toml`` `[tools]` and
``gallery-build.sh`` across Linux and macOS CI runners):

  - ``restore``: probes ``prismd`` L1 AC (``ci-bun`` scope) + ``prism-artifact has
    --check-blobs``; if ``<dest>`` already exists and matches the AC receipt's
    ``bin_sha256``, short-circuits via Buck2 zero-copy early cutoff
    (``bytes_restored=0``, inode/mtime preserved); otherwise materializes ``bun``
    into a same-filesystem staging directory, verifies ``bin_sha256`` (when AC
    receipt is present) and executable bits, and atomically installs ``<dest>``.
  - ``store``: hashes the verified ``bun`` binary, stores via ``prism-artifact store``,
    and publishes a compact JSON receipt (with ``bin_sha256`` and optional
    ``zip_sha256``) to ``prismd`` L1 AC.

Store scoping note:
  - Resolves ``CMUX_BUN_PRISM_STORE`` -> ``PRISM_ARTIFACT_STORE`` ->
    ``$CMUX_CI_CACHE_DIR/prism-artifacts`` -> ``$CMUX_CI_CACHE/prism-artifacts`` ->
    ``$RUNNER_TOOL_CACHE/prism-artifacts`` -> host cache directory, keeping hermetic
    tests overriding ``RUNNER_TOOL_CACHE`` or ``CMUX_CI_CACHE`` isolated while real
    runners share persistent caches.

Strict fail-open & Rule #0 invariants:
  - Honors Yield-If-Set on ``PRISM_DAEMON_SOCKET`` and ``PRISM_ARTIFACT_BIN`` (including ``""``).
  - Honors ``CMUX_PRISMD_DISABLE=1``, ``CMUX_PRISM_DAEMON=0|off|false|no``, and
    ``CMUX_BUN_NO_PRISM_CACHE=1``.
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

PRISM_AC_SCOPE = "ci-bun"
PRISM_AC_SCHEMA = "cmux-bun-cas/v1"
PRISM_AC_TTL_S = 604800
PRISM_CONNECT_TIMEOUT_S = 0.5
PRISM_IO_TIMEOUT_S = 2.0
PRISM_CMD_TIMEOUT_S = 60.0
PRISM_MAX_RECEIPT_BYTES = 16384
PRISM_DEFAULT_SOCKET = "/run/cmux-prismd/prismd.sock"
PRISM_DEFAULT_BINS = ("/opt/cmux/prism/prism-artifact",)
BIN_FILENAME = "bun"
_HEX64_RE = re.compile(r"^[0-9a-f]{64}$")
_SAFE_TOKEN_RE = re.compile(r"^[A-Za-z0-9._+-]{1,64}$")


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
    if (e.get("CMUX_BUN_NO_PRISM_CACHE") or "").strip().lower() in (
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
    env: Mapping[str, str] | None = None,
) -> str:
    if explicit_store:
        return explicit_store
    e = os.environ if env is None else env
    for var in ("CMUX_BUN_PRISM_STORE", "PRISM_ARTIFACT_STORE"):
        val = (e.get(var) or "").strip()
        if val:
            return val
    for var in ("CMUX_CI_CACHE_DIR", "CMUX_CI_CACHE", "RUNNER_TOOL_CACHE"):
        ci_cache = (e.get(var) or "").strip()
        if ci_cache:
            return os.path.join(ci_cache, "prism-artifacts")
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


def _valid_coords(version: str, os_name: str, arch: str) -> bool:
    return bool(
        _SAFE_TOKEN_RE.match(version)
        and _SAFE_TOKEN_RE.match(os_name)
        and _SAFE_TOKEN_RE.match(arch)
    )


def artifact_key_for(version: str, os_name: str, arch: str) -> str:
    digest = hashlib.sha256(
        f"{PRISM_AC_SCHEMA}\0{version}\0{os_name}\0{arch}".encode("utf-8")
    ).hexdigest()
    return f"bun-{version}-{os_name}-{arch}-{digest[:20]}"


def ac_digest_for(version: str, os_name: str, arch: str) -> str:
    payload = {
        "arch": arch,
        "os": os_name,
        "schema": PRISM_AC_SCHEMA,
        "version": version,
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
    version: str,
    os_name: str,
    arch: str,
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
            or data.get("version") != version
            or data.get("os") != os_name
            or data.get("arch") != arch
            or data.get("artifact_key") != art_key
        ):
            return None
        mh = data.get("manifest_hash")
        cd = data.get("content_digest")
        bs = data.get("bin_sha256")
        if not (
            isinstance(mh, str)
            and _HEX64_RE.match(mh)
            and isinstance(cd, str)
            and _HEX64_RE.match(cd)
            and isinstance(bs, str)
            and _HEX64_RE.match(bs)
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


def store_bun(
    *,
    version: str,
    os_name: str,
    arch: str,
    src_bin: Path,
    zip_sha256: str = "",
    store_dir: str | None = None,
    env: Mapping[str, str] | None = None,
) -> dict:
    t0 = time.monotonic()
    res: dict = {
        "stored": False,
        "ac_written": False,
        "version": version,
        "os": os_name,
        "arch": arch,
        "artifact_key": "",
        "ac_digest": "",
        "reason": "",
    }
    if not _valid_coords(version, os_name, arch) or is_cache_disabled(env):
        res["reason"] = "disabled"
        return res
    art_key = artifact_key_for(version, os_name, arch)
    digest = ac_digest_for(version, os_name, arch)
    res["artifact_key"] = art_key
    res["ac_digest"] = digest
    if src_bin.is_symlink() or not src_bin.is_file():
        res["reason"] = "missing_bin"
        return res
    bin_path = resolve_prism_artifact_bin(env)
    if not bin_path:
        res["reason"] = "no_prism_artifact"
        return res

    resolved_store = resolve_artifact_store(explicit_store=store_dir, env=env)
    try:
        os.makedirs(resolved_store, exist_ok=True)
        bin_sha = sha256_file(src_bin)
    except OSError as exc:
        res["reason"] = f"store_prep_failed:{exc}"
        return res

    stage_parent: str | None = None
    try:
        if os.access(src_bin.parent, os.W_OK):
            stage_parent = str(src_bin.parent)
    except OSError:
        stage_parent = None
    stage_dir = Path(tempfile.mkdtemp(prefix=".bun-prism-stage.", dir=stage_parent))
    try:
        staged_bin = stage_dir / BIN_FILENAME
        try:
            os.link(src_bin, staged_bin)
        except OSError:
            shutil.copy2(src_bin, staged_bin)
        os.chmod(staged_bin, 0o755)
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
            "bin_sha256": bin_sha,
            "files": int(data.get("files") or 0),
            "logical_bytes": int(data.get("logical_bytes") or 0),
        }
    )

    sock_path = resolve_prismd_socket(env)
    if sock_path:
        receipt = {
            "arch": arch,
            "artifact_key": art_key,
            "bin_sha256": bin_sha,
            "content_digest": content_digest,
            "manifest_hash": manifest_hash,
            "os": os_name,
            "schema": PRISM_AC_SCHEMA,
            "version": version,
        }
        if zip_sha256 and _HEX64_RE.match(zip_sha256):
            receipt["zip_sha256"] = zip_sha256
        res["ac_written"] = ac_put_receipt(sock_path, digest, receipt)

    res["elapsed_ms"] = round((time.monotonic() - t0) * 1000.0, 2)
    return res


def restore_bun(
    *,
    version: str,
    os_name: str,
    arch: str,
    dest_bin: Path,
    store_dir: str | None = None,
    env: Mapping[str, str] | None = None,
) -> dict:
    t0 = time.monotonic()
    res: dict = {
        "hit": False,
        "early_cutoff": False,
        "source": "miss",
        "version": version,
        "os": os_name,
        "arch": arch,
        "artifact_key": "",
        "ac_digest": "",
        "reason": "",
    }
    if not _valid_coords(version, os_name, arch) or is_cache_disabled(env):
        res["reason"] = "disabled"
        return res
    art_key = artifact_key_for(version, os_name, arch)
    digest = ac_digest_for(version, os_name, arch)
    res["artifact_key"] = art_key
    res["ac_digest"] = digest

    bin_path = resolve_prism_artifact_bin(env)
    if not bin_path:
        res["reason"] = "no_prism_artifact"
        return res
    resolved_store = resolve_artifact_store(explicit_store=store_dir, env=env)
    if not os.path.isdir(resolved_store):
        res["reason"] = "store_missing"
        return res

    sock_path = resolve_prismd_socket(env)
    receipt = (
        ac_get_receipt(
            sock_path,
            digest,
            version=version,
            os_name=os_name,
            arch=arch,
            art_key=art_key,
        )
        if sock_path
        else None
    )
    expected_digest = str(receipt["content_digest"]) if receipt else ""
    expected_bin_sha = str(receipt["bin_sha256"]) if receipt else ""

    # Buck2 zero-copy early cutoff: if dest_bin already matches verified receipt bin_sha256,
    # preserve inode/mtime and skip materialization completely!
    if expected_bin_sha and dest_bin.is_file() and not dest_bin.is_symlink() and os.access(dest_bin, os.X_OK):
        try:
            if sha256_file(dest_bin) == expected_bin_sha:
                res.update(
                    {
                        "hit": True,
                        "early_cutoff": True,
                        "source": "early_cutoff",
                        "bin_sha256": expected_bin_sha,
                        "bytes_restored": 0,
                        "elapsed_ms": round((time.monotonic() - t0) * 1000.0, 2),
                    }
                )
                return res
        except OSError:
            pass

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

    dest_bin.parent.mkdir(parents=True, exist_ok=True)
    tmp_dir: Path | None = Path(
        tempfile.mkdtemp(prefix=".bun.prism-tmp.", dir=str(dest_bin.parent))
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
        mat_bin = tmp_dir / BIN_FILENAME
        if mat_bin.is_symlink() or not mat_bin.is_file():
            res["reason"] = "missing_materialized_bin"
            return res
        actual_sha = sha256_file(mat_bin)
        if expected_bin_sha and actual_sha != expected_bin_sha:
            res["reason"] = "bin_sha256_mismatch"
            return res
        os.chmod(mat_bin, 0o755)
        staged = dest_bin.parent / f".{dest_bin.name}.{os.getpid()}.{secrets.token_hex(4)}.tmp"
        os.replace(mat_bin, staged)
        os.replace(staged, dest_bin)
        staged = None
        res.update(
            {
                "hit": True,
                "source": source_kind,
                "store": resolved_store,
                "manifest_hash": str((has_data or {}).get("manifest_hash") or ""),
                "content_digest": str((has_data or {}).get("content_digest") or ""),
                "bin_sha256": actual_sha,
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
    parser = argparse.ArgumentParser(description="Prism CAS + prismd L1 AC cache for ensure-bun.sh")
    sub = parser.add_subparsers(dest="cmd", required=True)

    p_key = sub.add_parser("key", help="Print artifact key and AC digest")
    p_key.add_argument("--version", required=True)
    p_key.add_argument("--os", dest="os_name", required=True)
    p_key.add_argument("--arch", required=True)

    p_res = sub.add_parser("restore", help="Restore bun binary from Prism CAS")
    p_res.add_argument("--version", required=True)
    p_res.add_argument("--os", dest="os_name", required=True)
    p_res.add_argument("--arch", required=True)
    p_res.add_argument("--dest", required=True, type=Path)
    p_res.add_argument("--store", default=None)

    p_st = sub.add_parser("store", help="Store verified bun binary into Prism CAS")
    p_st.add_argument("--version", required=True)
    p_st.add_argument("--os", dest="os_name", required=True)
    p_st.add_argument("--arch", required=True)
    p_st.add_argument("--src", required=True, type=Path)
    p_st.add_argument("--zip-sha256", default="")
    p_st.add_argument("--store", default=None)

    args = parser.parse_args(argv)
    if args.cmd == "key":
        if not _valid_coords(args.version, args.os_name, args.arch):
            print(json.dumps({"error": "invalid_coords"}))
            return 2
        print(
            json.dumps(
                {
                    "artifact_key": artifact_key_for(args.version, args.os_name, args.arch),
                    "ac_digest": ac_digest_for(args.version, args.os_name, args.arch),
                    "scope": PRISM_AC_SCOPE,
                },
                sort_keys=True,
            )
        )
        return 0
    if args.cmd == "restore":
        out = restore_bun(
            version=args.version,
            os_name=args.os_name,
            arch=args.arch,
            dest_bin=args.dest,
            store_dir=args.store,
        )
        print(json.dumps(out, sort_keys=True))
        return 0 if out.get("hit") else 1
    if args.cmd == "store":
        out = store_bun(
            version=args.version,
            os_name=args.os_name,
            arch=args.arch,
            src_bin=args.src,
            zip_sha256=args.zip_sha256,
            store_dir=args.store,
        )
        print(json.dumps(out, sort_keys=True))
        return 0 if out.get("stored") else 1
    return 2


if __name__ == "__main__":
    sys.exit(main())
