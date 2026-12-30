#!/usr/bin/env python3
"""Fail-open Prism CAS (prism-artifact) + prismd L1 Action Cache adapter for zig-tarball-r2.sh.

Adds a fast local Prism CAS + prismd L1 Action Cache tier (with zero-copy output-digest
early cutoff) in front of network R2 in ``scripts/ci/zig-tarball-r2.sh``.

  - ``restore``: probes ``prismd`` L1 AC (``ci-zig-tarball`` scope) + ``prism-artifact
    has --check-blobs``, verifies ``content_digest`` and pinned ``sha256``, and either
    short-circuits via zero-copy early cutoff (when ``<dest>/<name>.tar.xz`` already
    matches ``sha256``) or materializes atomically via CoW ``prism-artifact materialize``.
  - ``store``: verifies ``<src>/<name>.tar.xz`` matches pinned ``sha256``, stores the
    tarball (and optional ``.minisig``) via ``prism-artifact store``, and publishes a
    compact JSON receipt to ``prismd`` L1 AC.

Strict fail-open & Rule #0 invariants:
  - Honors Yield-If-Set on ``PRISM_DAEMON_SOCKET`` and ``PRISM_ARTIFACT_BIN`` (including ``""``).
  - Honors ``CMUX_PRISMD_DISABLE=1``, ``CMUX_PRISM_DAEMON=0|off|false|no``, and
    ``CMUX_ZIG_TARBALL_NO_PRISM_CACHE=1``.
  - Skips auto-warming against synthetic loopback HTTP test fixtures (``127.0.0.1`` /
    ``localhost`` / ``[::1]``) unless an explicit Prism store is configured.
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
from urllib.parse import urlsplit

try:
    import pwd
except ImportError:  # Windows
    pwd = None

PRISM_AC_SCOPE = "ci-zig-tarball"
PRISM_AC_SCHEMA = "cmux-zig-tarball-cas/v1"
PRISM_AC_TTL_S = 604800
PRISM_CONNECT_TIMEOUT_S = 0.5
PRISM_IO_TIMEOUT_S = 2.0
PRISM_CMD_TIMEOUT_S = 60.0
PRISM_MAX_RECEIPT_BYTES = 16384
PRISM_DEFAULT_SOCKET = "/run/cmux-prismd/prismd.sock"
PRISM_DEFAULT_BINS = ("/opt/cmux/prism/prism-artifact",)
_HEX64_RE = re.compile(r"^[0-9a-f]{64}$")
_LOOPBACK_HOSTS = frozenset({"127.0.0.1", "localhost", "::1"})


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
    if (e.get("CMUX_ZIG_TARBALL_NO_PRISM_CACHE") or "").strip().lower() in ("1", "true", "yes", "on"):
        return True
    if (e.get("CMUX_PRISMD_DISABLE") or "").strip() == "1":
        return True
    if (e.get("CMUX_PRISM_DAEMON") or "").strip().lower() in ("0", "off", "false", "no"):
        return True
    return False


def is_loopback_url(url: str | None) -> bool:
    if not url:
        return False
    try:
        host = (urlsplit(url).hostname or "").strip().lower()
    except ValueError:
        return False
    return host in _LOOPBACK_HOSTS


def has_explicit_store(explicit_store: str | None = None, env: Mapping[str, str] | None = None) -> bool:
    if explicit_store:
        return True
    e = os.environ if env is None else env
    return bool((e.get("CMUX_ZIG_TARBALL_PRISM_STORE") or "").strip() or (e.get("PRISM_ARTIFACT_STORE") or "").strip())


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
    for var in ("CMUX_ZIG_TARBALL_PRISM_STORE", "PRISM_ARTIFACT_STORE"):
        val = (e.get(var) or "").strip()
        if val:
            return val
    ci_cache = (e.get("CMUX_CI_CACHE_DIR") or "").strip()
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
    h = hashlib.sha256()
    with path.open("rb") as fh:
        for chunk in iter(lambda: fh.read(1048576), b""):
            h.update(chunk)
    return h.hexdigest()


def artifact_key_for(namespace: str, key: str) -> str:
    digest = hashlib.sha256(f"{PRISM_AC_SCHEMA}\0{namespace}\0{key}".encode("utf-8")).hexdigest()
    return f"zig-tarball-{digest[:32]}"


def ac_digest_for(namespace: str, key: str, pinned_sha256: str) -> str:
    payload = {
        "key": key,
        "namespace": namespace,
        "pinned_sha256": pinned_sha256,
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
        return -1, None, str(exc)
    return proc.returncode, _parse_json(proc.stdout), (proc.stderr or "").strip()


def ac_get_receipt(sock_path: str, digest: str, namespace: str, key: str, art_key: str, pinned_sha256: str) -> dict | None:
    if not sock_path or not _HEX64_RE.match(digest):
        return None
    conn = _PrismUnixConn(sock_path, timeout=PRISM_IO_TIMEOUT_S)
    try:
        conn.request("GET", f"/v1/ac/{PRISM_AC_SCOPE}/{digest}")
        resp = conn.getresponse()
        raw = resp.read(PRISM_MAX_RECEIPT_BYTES + 1)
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
    if (
        data.get("namespace") != namespace
        or data.get("key") != key
        or data.get("artifact_key") != art_key
        or data.get("pinned_sha256") != pinned_sha256
    ):
        return None
    for field in ("manifest_hash", "content_digest"):
        if not _HEX64_RE.match(str(data.get(field) or "")):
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


def store_tarball(
    *,
    namespace: str,
    key: str,
    name: str,
    pinned_sha256: str,
    src_dir: Path,
    store_dir: str | None = None,
    r2_url: str | None = None,
    env: Mapping[str, str] | None = None,
) -> dict:
    t0 = time.monotonic()
    art_key = artifact_key_for(namespace, key)
    digest = ac_digest_for(namespace, key, pinned_sha256)
    res: dict = {
        "stored": False,
        "ac_written": False,
        "namespace": namespace,
        "key": key,
        "artifact_key": art_key,
        "ac_digest": digest,
        "reason": "",
    }
    if not (namespace and key and name and _HEX64_RE.match(pinned_sha256)) or is_cache_disabled(env):
        res["reason"] = "disabled"
        return res
    if is_loopback_url(r2_url) and not has_explicit_store(store_dir, env):
        res["reason"] = "loopback_fixture_skipped"
        return res
    tarball = src_dir / f"{name}.tar.xz"
    if not tarball.is_file() or tarball.is_symlink():
        res["reason"] = "missing_tarball"
        return res
    if sha256_file(tarball) != pinned_sha256:
        res["reason"] = "sha256_mismatch"
        return res
    bin_path = resolve_prism_artifact_bin(env)
    if not bin_path:
        res["reason"] = "no_prism_artifact"
        return res

    resolved_store = resolve_artifact_store(explicit_store=store_dir, env=env)
    try:
        os.makedirs(resolved_store, exist_ok=True)
    except OSError as exc:
        res["reason"] = f"store_mkdir_failed:{exc}"
        return res

    gen_id = f"{int(time.time())}-{os.getpid()}-{secrets.token_hex(4)}"
    rc, data, stderr = _run_prism_artifact(
        bin_path,
        ["store", "--store", resolved_store, "--target", str(src_dir), "--key", art_key, "--gen", gen_id],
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

    sock_path = resolve_prismd_socket(env)
    if sock_path:
        receipt = {
            "artifact_key": art_key,
            "content_digest": content_digest,
            "key": key,
            "manifest_hash": manifest_hash,
            "name": name,
            "namespace": namespace,
            "pinned_sha256": pinned_sha256,
            "schema": PRISM_AC_SCHEMA,
        }
        res["ac_written"] = ac_put_receipt(sock_path, digest, receipt)

    res["elapsed_ms"] = round((time.monotonic() - t0) * 1000.0, 2)
    return res


def restore_tarball(
    *,
    namespace: str,
    key: str,
    name: str,
    pinned_sha256: str,
    dest_dir: Path,
    store_dir: str | None = None,
    r2_url: str | None = None,
    env: Mapping[str, str] | None = None,
) -> dict:
    t0 = time.monotonic()
    art_key = artifact_key_for(namespace, key)
    digest = ac_digest_for(namespace, key, pinned_sha256)
    res: dict = {
        "hit": False,
        "early_cutoff": False,
        "source": "miss",
        "namespace": namespace,
        "key": key,
        "artifact_key": art_key,
        "ac_digest": digest,
        "reason": "",
    }
    if not (namespace and key and name and _HEX64_RE.match(pinned_sha256)) or is_cache_disabled(env):
        res["reason"] = "disabled"
        return res
    if is_loopback_url(r2_url) and not has_explicit_store(store_dir, env):
        res["reason"] = "loopback_fixture_skipped"
        return res

    # Zero-copy output-digest early cutoff: if dest_dir/<name>.tar.xz already holds the exact pinned SHA-256!
    existing = dest_dir / f"{name}.tar.xz"
    if existing.is_file() and not existing.is_symlink():
        try:
            if sha256_file(existing) == pinned_sha256:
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
    resolved_store = resolve_artifact_store(explicit_store=store_dir, env=env)
    if not os.path.isdir(resolved_store):
        res["reason"] = "store_missing"
        return res

    sock_path = resolve_prismd_socket(env)
    receipt = ac_get_receipt(sock_path, digest, namespace, key, art_key, pinned_sha256) if sock_path else None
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

    dest_dir.parent.mkdir(parents=True, exist_ok=True)
    tmp_dir = Path(tempfile.mkdtemp(prefix=f".{dest_dir.name}.prism-tmp.", dir=str(dest_dir.parent)))
    try:
        rc, mat_data, stderr = _run_prism_artifact(
            bin_path, ["materialize", "--store", resolved_store, *selector, "--dest", str(tmp_dir)]
        )
        if rc != 0 or not mat_data:
            res["reason"] = f"materialize_failed:{stderr or rc}"
            return res
        tarball = tmp_dir / f"{name}.tar.xz"
        if not tarball.is_file() or tarball.is_symlink() or sha256_file(tarball) != pinned_sha256:
            res["reason"] = "tarball_sha256_mismatch"
            return res
        if dest_dir.exists():
            shutil.rmtree(dest_dir, ignore_errors=True)
        os.rename(tmp_dir, dest_dir)
        tmp_dir = None
        res.update(
            {
                "hit": True,
                "early_cutoff": False,
                "source": source_kind,
                "store": resolved_store,
                "manifest_hash": str(mat_data.get("manifest_hash") or (has_data or {}).get("manifest_hash") or ""),
                "content_digest": str((has_data or {}).get("content_digest") or expected_digest),
                "bytes_restored": int(mat_data.get("bytes_restored") or 0),
                "elapsed_ms": round((time.monotonic() - t0) * 1000.0, 2),
            }
        )
        return res
    finally:
        if tmp_dir is not None and tmp_dir.exists():
            shutil.rmtree(tmp_dir, ignore_errors=True)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Fail-open Prism CAS + prismd L1 AC adapter for zig-tarball-r2.sh")
    sub = parser.add_subparsers(dest="cmd", required=True)
    for cmd_name in ("restore", "store"):
        p = sub.add_parser(cmd_name)
        p.add_argument("--namespace", required=True)
        p.add_argument("--key", required=True)
        p.add_argument("--name", required=True)
        p.add_argument("--sha256", required=True)
        p.add_argument("--store", default=None)
        p.add_argument("--url", default=None)
        p.add_argument("--json", action="store_true")
        if cmd_name == "restore":
            p.add_argument("--dest", required=True, type=Path)
        else:
            p.add_argument("--src", required=True, type=Path)

    args = parser.parse_args(argv)
    if args.cmd == "restore":
        res = restore_tarball(
            namespace=args.namespace,
            key=args.key,
            name=args.name,
            pinned_sha256=args.sha256,
            dest_dir=args.dest,
            store_dir=args.store,
            r2_url=args.url,
        )
        if args.json:
            print(json.dumps(res, sort_keys=True))
        elif res["hit"]:
            print(
                f"zig-tarball-r2: restored {args.key} from Prism CAS "
                f"({res['source']}, {res.get('elapsed_ms', 0.0):.1f}ms)",
                flush=True,
            )
        return 0 if res["hit"] else 1

    res = store_tarball(
        namespace=args.namespace,
        key=args.key,
        name=args.name,
        pinned_sha256=args.sha256,
        src_dir=args.src,
        store_dir=args.store,
        r2_url=args.url,
    )
    if args.json:
        print(json.dumps(res, sort_keys=True))
    return 0


if __name__ == "__main__":
    sys.exit(main())
