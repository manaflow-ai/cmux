#!/usr/bin/env python3
"""Fail-open Prism CAS (prism-artifact) + prismd L1 Action Cache adapter for web bundles.

Accelerates ``scripts/ci/ensure-web-bundles.sh`` (used by ``package-test-lane.sh``,
``run-swift-testing-suites.sh``, ``swift-test-fleet-step.sh``, ``owned_catch_up.sh``,
and ``run-webviews-tests.sh``) across slots, eviction boundaries, and commits sharing
identical web-bundle source keys.

How it works:
  - ``store``: packs a verified ``--out-root`` web-bundles directory into a content-
    addressed Prism artifact store via ``prism-artifact store`` (deduplicating
    unchanged chunks/assets across commits) and records a compact JSON receipt
    (``manifest_hash`` + ``content_digest`` + ``source_key``) in local ``prismd``
    L1 Action Cache (``PUT /v1/ac/ci-web-bundles/<digest>``).
  - ``restore``: probes ``prismd`` L1 AC for the expected ``manifest_hash`` and
    ``content_digest``, verifies blob integrity via ``prism-artifact has --check-blobs``,
    and materializes atomically into ``--dest`` via ``prism-artifact materialize``
    (using APFS/reflink CoW clones where available).
  - ``status``: read-only probe reporting resolved binary/store/socket, keys, and
    warm hit status.

Strict fail-open & security invariants:
  - Honors Rule #0 (Yield-If-Set) on ``PRISM_DAEMON_SOCKET`` and ``PRISM_ARTIFACT_BIN``
    (including empty ``""`` as explicit disable).
  - Honors ``CMUX_PRISMD_DISABLE=1``, ``CMUX_PRISM_DAEMON=0|off|false|no``, and
    ``CMUX_WEB_BUNDLES_NO_PRISM_CACHE=1``.
  - Never writes to a read-only system Prism store; defaults to a writable store
    under ``--cache-dir`` (or user state dir) unless overridden via ``--store``,
    ``CMUX_WEB_BUNDLES_PRISM_STORE``, or ``PRISM_ARTIFACT_STORE``.
  - Verifies ``content_digest`` against the ``prismd`` AC receipt when present and
    rejects empty or corrupted trees.
  - Any missing binary, socket error, HTTP failure, corrupt JSON, or timeout fails
    open cleanly without ever breaking the caller's build.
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

PRISM_AC_SCOPE = "ci-web-bundles"
PRISM_AC_SCHEMA = "cmux-web-bundles-cas/v1"
PRISM_AC_TTL_S = 604800
PRISM_CONNECT_TIMEOUT_S = 0.5
PRISM_IO_TIMEOUT_S = 2.0
PRISM_CMD_TIMEOUT_S = 60.0
PRISM_MAX_RECEIPT_BYTES = 16384
PRISM_DEFAULT_SOCKET = "/run/cmux-prismd/prismd.sock"
PRISM_DEFAULT_BINS = ("/opt/cmux/prism/prism-artifact",)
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
    if (e.get("CMUX_WEB_BUNDLES_NO_PRISM_CACHE") or "").strip().lower() in ("1", "true", "yes", "on"):
        return True
    if (e.get("CMUX_PRISMD_DISABLE") or "").strip() == "1":
        return True
    if (e.get("CMUX_PRISM_DAEMON") or "").strip().lower() in ("0", "off", "false", "no"):
        return True
    return False


def is_prismd_disabled(env: Mapping[str, str] | None = None) -> bool:
    e = os.environ if env is None else env
    if is_cache_disabled(e):
        return True
    if "PRISM_DAEMON_SOCKET" in e and not (e.get("PRISM_DAEMON_SOCKET") or "").strip():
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
    """Resolve a live local prismd AF_UNIX socket, honoring Rule #0 (Yield-If-Set)."""
    if not hasattr(socket, "AF_UNIX"):
        return ""
    e = os.environ if env is None else env
    if is_prismd_disabled(e):
        return ""
    # Rule #0 (Yield-If-Set): preserve explicit PRISM_DAEMON_SOCKET, including "" as disable.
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
    """Resolve prism-artifact executable, honoring Rule #0 on PRISM_ARTIFACT_BIN."""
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
    found_on_path = shutil.which("prism-artifact", path=e.get("PATH"))
    if found_on_path:
        candidates.append(found_on_path)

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
    cache_dir: str | None = None,
    env: Mapping[str, str] | None = None,
) -> str:
    """Resolve writable Prism artifact CAS store path."""
    if explicit_store:
        return explicit_store
    e = os.environ if env is None else env
    for var in ("CMUX_WEB_BUNDLES_PRISM_STORE", "PRISM_ARTIFACT_STORE"):
        val = (e.get(var) or "").strip()
        if val:
            return val
    if cache_dir:
        return os.path.join(cache_dir, "prism-artifacts")
    real_home = _real_home(e)
    if real_home:
        noindex = os.path.join(real_home, ".local", "state.noindex")
        if os.path.isdir(noindex):
            return os.path.join(noindex, "prism-artifacts")
        return os.path.join(real_home, ".local", "state", "prism-artifacts")
    return os.path.join(tempfile.gettempdir(), "cmux-prism-artifacts")


def artifact_key_for_source(source_key: str) -> str:
    digest = hashlib.sha256(f"{PRISM_AC_SCHEMA}\0{source_key}".encode("utf-8")).hexdigest()
    return f"web-bundles-{digest[:32]}"


def ac_digest_for_source(
    source_key: str,
    *,
    system: str | None = None,
    machine: str | None = None,
) -> str:
    payload = {
        "arch": machine or platform.machine(),
        "os": system or platform.system(),
        "schema": PRISM_AC_SCHEMA,
        "source_key": source_key,
    }
    raw = json.dumps(payload, sort_keys=True, separators=(",", ":")).encode("utf-8")
    return hashlib.sha256(raw).hexdigest()


def _parse_json_output(stdout: str) -> dict | None:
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
        return -1, None, str(exc)
    return proc.returncode, _parse_json_output(proc.stdout), (proc.stderr or "").strip()


def ac_get_receipt(sock_path: str, digest: str, source_key: str, art_key: str) -> dict | None:
    if not sock_path or not _HEX64_RE.match(digest):
        return None
    conn = _PrismUnixConn(sock_path, timeout=PRISM_IO_TIMEOUT_S)
    try:
        conn.request("GET", f"/v1/ac/{PRISM_AC_SCOPE}/{digest}")
        resp = conn.getresponse()
        raw = resp.read(PRISM_MAX_RECEIPT_BYTES + 1)
    except OSError:
        return None
    except Exception:
        return None
    finally:
        try:
            conn.close()
        except Exception:
            pass
    if resp.status != 200 or not raw or len(raw) > PRISM_MAX_RECEIPT_BYTES:
        return None
    try:
        data = json.loads(raw.decode("utf-8"))
    except (UnicodeDecodeError, ValueError):
        return None
    if not isinstance(data, dict):
        return None
    if data.get("schema") != PRISM_AC_SCHEMA:
        return None
    if data.get("source_key") != source_key or data.get("artifact_key") != art_key:
        return None
    manifest_hash = str(data.get("manifest_hash") or "")
    content_digest = str(data.get("content_digest") or "")
    if not _HEX64_RE.match(manifest_hash) or not _HEX64_RE.match(content_digest):
        return None
    return data


def ac_put_receipt(sock_path: str, digest: str, receipt: dict) -> bool:
    if not sock_path or not _HEX64_RE.match(digest):
        return False
    try:
        body = json.dumps(receipt, sort_keys=True, separators=(",", ":")).encode("utf-8")
    except (TypeError, ValueError):
        return False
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


def _dir_has_files(path: Path) -> bool:
    if not path.is_dir():
        return False
    for _, _, files in os.walk(path):
        if files:
            return True
    return False


def store_web_bundles(
    *,
    source_key: str,
    src_dir: Path,
    store_dir: str | None = None,
    cache_dir: str | None = None,
    env: Mapping[str, str] | None = None,
) -> dict:
    t0 = time.monotonic()
    result: dict = {
        "stored": False,
        "ac_written": False,
        "source_key": source_key,
        "artifact_key": artifact_key_for_source(source_key),
        "ac_digest": ac_digest_for_source(source_key),
        "reason": "",
    }
    if not source_key or is_cache_disabled(env):
        result["reason"] = "disabled"
        return result
    if not _dir_has_files(src_dir):
        result["reason"] = "empty_src"
        return result
    bin_path = resolve_prism_artifact_bin(env)
    if not bin_path:
        result["reason"] = "no_prism_artifact"
        return result

    resolved_store = resolve_artifact_store(explicit_store=store_dir, cache_dir=cache_dir, env=env)
    try:
        os.makedirs(resolved_store, exist_ok=True)
    except OSError as exc:
        result["reason"] = f"store_mkdir_failed:{exc}"
        return result

    gen_id = f"{int(time.time())}-{os.getpid()}-{secrets.token_hex(4)}"
    art_key = result["artifact_key"]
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
        result["reason"] = f"store_failed:{stderr or rc}"
        return result

    manifest_hash = str(data.get("manifest_hash") or "")
    content_digest = str(data.get("content_digest") or "")
    files = int(data.get("files") or 0)
    logical_bytes = int(data.get("logical_bytes") or 0)
    if not _HEX64_RE.match(manifest_hash) or not _HEX64_RE.match(content_digest) or files <= 0:
        result["reason"] = "invalid_store_metadata"
        return result

    result.update(
        {
            "stored": True,
            "store": resolved_store,
            "manifest_hash": manifest_hash,
            "content_digest": content_digest,
            "files": files,
            "logical_bytes": logical_bytes,
            "new_stored_bytes": int(data.get("new_stored_bytes") or 0),
            "deduped_existing_bytes": int(data.get("deduped_existing_bytes") or 0),
        }
    )

    sock_path = resolve_prismd_socket(env)
    if sock_path:
        receipt = {
            "arch": platform.machine(),
            "artifact_key": art_key,
            "content_digest": content_digest,
            "files": files,
            "logical_bytes": logical_bytes,
            "manifest_hash": manifest_hash,
            "os": platform.system(),
            "schema": PRISM_AC_SCHEMA,
            "source_key": source_key,
        }
        result["ac_written"] = ac_put_receipt(sock_path, result["ac_digest"], receipt)

    result["elapsed_ms"] = round((time.monotonic() - t0) * 1000.0, 2)
    return result


def restore_web_bundles(
    *,
    source_key: str,
    dest_dir: Path,
    store_dir: str | None = None,
    cache_dir: str | None = None,
    env: Mapping[str, str] | None = None,
) -> dict:
    t0 = time.monotonic()
    art_key = artifact_key_for_source(source_key)
    digest = ac_digest_for_source(source_key)
    result: dict = {
        "hit": False,
        "source": "miss",
        "source_key": source_key,
        "artifact_key": art_key,
        "ac_digest": digest,
        "reason": "",
    }
    if not source_key or is_cache_disabled(env):
        result["reason"] = "disabled"
        return result
    if dest_dir.is_dir():
        result["hit"] = True
        result["source"] = "already_present"
        result["elapsed_ms"] = round((time.monotonic() - t0) * 1000.0, 2)
        return result

    bin_path = resolve_prism_artifact_bin(env)
    if not bin_path:
        result["reason"] = "no_prism_artifact"
        return result
    resolved_store = resolve_artifact_store(explicit_store=store_dir, cache_dir=cache_dir, env=env)
    if not os.path.isdir(resolved_store):
        result["reason"] = "store_missing"
        return result

    sock_path = resolve_prismd_socket(env)
    receipt = ac_get_receipt(sock_path, digest, source_key, art_key) if sock_path else None
    expected_digest = str(receipt["content_digest"]) if receipt else ""

    selector_args: list[str] | None = None
    has_data: dict | None = None
    source_kind = "cas_key"

    if receipt:
        manifest_hash = str(receipt["manifest_hash"])
        rc, cand, _ = _run_prism_artifact(
            bin_path,
            ["has", "--store", resolved_store, "--manifest", manifest_hash, "--check-blobs"],
        )
        if rc == 0 and cand and cand.get("present") is True:
            cand_digest = str(cand.get("content_digest") or "")
            if cand_digest == expected_digest:
                selector_args = ["--manifest", manifest_hash]
                has_data = cand
                source_kind = "prismd_ac+cas"
            else:
                result["reason"] = "ac_digest_mismatch"
                return result

    if selector_args is None:
        rc, cand, _ = _run_prism_artifact(
            bin_path,
            ["has", "--store", resolved_store, "--key", art_key, "--check-blobs"],
        )
        if rc != 0 or not cand or cand.get("present") is not True:
            result["reason"] = "cas_miss"
            return result
        cand_digest = str(cand.get("content_digest") or "")
        if expected_digest and cand_digest != expected_digest:
            result["reason"] = "ac_digest_mismatch"
            return result
        selector_args = ["--key", art_key]
        has_data = cand
        source_kind = "prismd_verified+cas_key" if expected_digest else "cas_key"

    parent = dest_dir.parent
    try:
        parent.mkdir(parents=True, exist_ok=True)
        tmp_dir = Path(tempfile.mkdtemp(prefix=f".{dest_dir.name}.prism-tmp.", dir=str(parent)))
    except OSError as exc:
        result["reason"] = f"tmp_mkdir_failed:{exc}"
        return result

    try:
        rc, mat_data, stderr = _run_prism_artifact(
            bin_path,
            ["materialize", "--store", resolved_store, *selector_args, "--dest", str(tmp_dir)],
        )
        if rc != 0 or not mat_data or int(mat_data.get("files") or 0) <= 0 or not _dir_has_files(tmp_dir):
            shutil.rmtree(tmp_dir, ignore_errors=True)
            result["reason"] = f"materialize_failed:{stderr or rc}"
            return result

        try:
            os.rename(tmp_dir, dest_dir)
        except OSError:
            shutil.rmtree(tmp_dir, ignore_errors=True)
            if not dest_dir.is_dir():
                result["reason"] = "rename_failed"
                return result
    except BaseException:
        shutil.rmtree(tmp_dir, ignore_errors=True)
        raise

    result.update(
        {
            "hit": True,
            "source": source_kind,
            "store": resolved_store,
            "manifest_hash": str(mat_data.get("manifest_hash") or (has_data or {}).get("manifest_hash") or ""),
            "content_digest": str((has_data or {}).get("content_digest") or expected_digest),
            "files": int(mat_data.get("files") or 0),
            "bytes_restored": int(mat_data.get("bytes_restored") or 0),
            "cloned_files": int(mat_data.get("cloned_files") or 0),
            "reused_files": int(mat_data.get("reused_files") or 0),
            "elapsed_ms": round((time.monotonic() - t0) * 1000.0, 2),
        }
    )
    return result


def probe_status(
    *,
    source_key: str,
    store_dir: str | None = None,
    cache_dir: str | None = None,
    env: Mapping[str, str] | None = None,
) -> dict:
    art_key = artifact_key_for_source(source_key)
    digest = ac_digest_for_source(source_key)
    bin_path = resolve_prism_artifact_bin(env)
    sock_path = resolve_prismd_socket(env)
    resolved_store = resolve_artifact_store(explicit_store=store_dir, cache_dir=cache_dir, env=env)
    receipt = ac_get_receipt(sock_path, digest, source_key, art_key) if sock_path else None
    cas_present = False
    cas_meta: dict | None = None
    if bin_path and os.path.isdir(resolved_store):
        sel = ["--manifest", str(receipt["manifest_hash"])] if receipt else ["--key", art_key]
        rc, cand, _ = _run_prism_artifact(bin_path, ["has", "--store", resolved_store, *sel, "--check-blobs"])
        if rc == 0 and cand and cand.get("present") is True:
            cas_present = True
            cas_meta = cand
    return {
        "disabled": is_cache_disabled(env),
        "prism_artifact_bin": bin_path,
        "prismd_socket": sock_path,
        "store": resolved_store,
        "source_key": source_key,
        "artifact_key": art_key,
        "ac_digest": digest,
        "ac_hit": receipt is not None,
        "cas_hit": cas_present,
        "manifest_hash": str((cas_meta or receipt or {}).get("manifest_hash") or ""),
        "content_digest": str((cas_meta or receipt or {}).get("content_digest") or ""),
    }


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Fail-open Prism CAS + prismd L1 AC adapter for web bundles")
    sub = parser.add_subparsers(dest="cmd", required=True)

    for name in ("restore", "store", "status"):
        p = sub.add_parser(name)
        p.add_argument("--key", required=True, help="web-bundle source key")
        p.add_argument("--store", default=None, help="explicit Prism artifact CAS store dir")
        p.add_argument("--cache-dir", default=None, help="CI cache root dir (default store: <cache-dir>/prism-artifacts)")
        p.add_argument("--json", action="store_true", help="emit JSON output")
        if name == "restore":
            p.add_argument("--dest", required=True, type=Path, help="destination directory to materialize")
        elif name == "store":
            p.add_argument("--src", required=True, type=Path, help="source built directory to store")

    args = parser.parse_args(argv)
    if args.cmd == "restore":
        res = restore_web_bundles(
            source_key=args.key,
            dest_dir=args.dest,
            store_dir=args.store,
            cache_dir=args.cache_dir,
        )
        if args.json:
            print(json.dumps(res, sort_keys=True))
        elif res["hit"]:
            print(
                f"web bundles restored from Prism CAS ({res['source']}, "
                f"key={args.key[:12]}, files={res.get('files', 0)}, "
                f"cloned={res.get('cloned_files', 0)}, {res.get('elapsed_ms', 0.0):.1f}ms)",
                flush=True,
            )
        return 0 if res["hit"] else 1

    if args.cmd == "store":
        res = store_web_bundles(
            source_key=args.key,
            src_dir=args.src,
            store_dir=args.store,
            cache_dir=args.cache_dir,
        )
        if args.json:
            print(json.dumps(res, sort_keys=True))
        elif res["stored"]:
            ac_note = " + prismd AC" if res.get("ac_written") else ""
            print(
                f"web bundles stored in Prism CAS{ac_note} ("
                f"key={args.key[:12]}, files={res.get('files', 0)}, "
                f"new={res.get('new_stored_bytes', 0)}B, deduped={res.get('deduped_existing_bytes', 0)}B, "
                f"{res.get('elapsed_ms', 0.0):.1f}ms)",
                flush=True,
            )
        return 0

    res = probe_status(source_key=args.key, store_dir=args.store, cache_dir=args.cache_dir)
    if args.json:
        print(json.dumps(res, sort_keys=True))
    else:
        state = "HIT" if res["cas_hit"] else "MISS"
        print(f"prism web-bundles {state}: key={args.key[:12]} ac={res['ac_hit']} cas={res['cas_hit']} store={res['store']}")
    return 0 if res["cas_hit"] else 1


if __name__ == "__main__":
    sys.exit(main())
