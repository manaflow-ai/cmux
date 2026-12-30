#!/usr/bin/env python3
"""Fail-open Prism CAS (prism-artifact) + prismd L1 Action Cache adapter for ensure-system-chrome.sh.

Adds a fast local Prism CAS + prismd L1 Action Cache tier (with Buck2 zero-copy
output-digest early cutoff) ahead of Chrome for Testing HTTPS zip downloads in
``scripts/ci/ensure-system-chrome.sh`` (invoked across 20+ Linux/macOS CI web
and perf workflow steps):

  - ``restore``: probes ``prismd`` L1 AC (``ci-chrome-headless-shell`` scope) +
    ``prism-artifact has --check-blobs``; if ``<dest>`` already contains the
    pinned ``chrome-headless-shell-<platform>/chrome-headless-shell`` matching
    the verified AC receipt ``bin_sha256``, short-circuits via Buck2 zero-copy
    early cutoff (``bytes_restored=0``, inode/mtime preserved); otherwise
    materializes the extracted shell tree into a same-filesystem staging
    directory, verifies executable bits and ``bin_sha256`` (when AC receipt is
    present), and atomically installs ``<dest>``.
  - ``store``: hashes the verified ``chrome-headless-shell`` binary, checks
    whether ``prismd`` AC + CAS already hold an identical verified entry
    (output-digest early cutoff), otherwise stores via ``prism-artifact store``
    and publishes a compact JSON receipt to ``prismd`` L1 AC.

Store scoping note:
  - Resolves ``CMUX_CHROME_HEADLESS_SHELL_PRISM_STORE`` ->
    ``PRISM_ARTIFACT_STORE`` -> ``$CMUX_CI_CACHE_DIR/prism-artifacts`` ->
    ``$CMUX_CI_CACHE/prism-artifacts`` -> ``$RUNNER_TOOL_CACHE/prism-artifacts``
    -> host cache directory, keeping hermetic tests overriding
    ``CMUX_CI_CACHE_DIR`` or ``RUNNER_TOOL_CACHE`` isolated while real runners
    share persistent caches.

Strict fail-open & Rule #0 invariants:
  - Honors Yield-If-Set on ``PRISM_DAEMON_SOCKET`` and ``PRISM_ARTIFACT_BIN``
    (including ``""``).
  - Honors ``CMUX_PRISMD_DISABLE=1``, ``CMUX_PRISM_DAEMON=0|off|false|no``, and
    ``CMUX_CHROME_HEADLESS_SHELL_NO_PRISM_CACHE=1``.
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

PRISM_AC_SCOPE = "ci-chrome-headless-shell"
PRISM_AC_SCHEMA = "cmux-chrome-headless-shell-cas/v1"
PRISM_AC_TTL_S = 14 * 24 * 3600
PRISM_CONNECT_TIMEOUT_S = 0.5
PRISM_IO_TIMEOUT_S = 2.0
PRISM_CMD_TIMEOUT_S = 90.0
PRISM_MAX_RECEIPT_BYTES = 16384
PRISM_DEFAULT_SOCKETS = (
    "/run/cmux-prismd/prismd.sock",
    "/run/prismd/prismd.sock",
    "/var/run/prismd/prismd.sock",
    "/tmp/prismd.sock",
)
PRISM_DEFAULT_BINS = ("/opt/cmux/prism/prism-artifact",)
VALID_PLATFORMS = frozenset({"linux64", "linux-arm64", "mac-arm64", "mac-x64"})
_VERSION_RE = re.compile(r"^[0-9]+(?:\.[0-9]+){1,4}$")
_HEX64_RE = re.compile(r"^[0-9a-f]{64}$")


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
    if (e.get("CMUX_CHROME_HEADLESS_SHELL_NO_PRISM_CACHE") or "").strip().lower() in (
        "1",
        "true",
        "yes",
        "on",
    ):
        return True
    if (e.get("CMUX_PRISMD_DISABLE") or "").strip().lower() in ("1", "true", "yes"):
        return True
    if (e.get("CMUX_PRISM_DAEMON") or "").strip().lower() in ("0", "off", "false", "no"):
        return True
    return False


def probe_socket(path: str, timeout_s: float = PRISM_CONNECT_TIMEOUT_S) -> bool:
    if not path or not hasattr(socket, "AF_UNIX"):
        return False
    if not os.path.exists(path):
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
    for key in ("CMUX_PRISMD_SOCKET",):
        val = (e.get(key) or "").strip()
        if val:
            candidates.append(val)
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
    env: Mapping[str, str] | None = None,
) -> str:
    if explicit_store:
        return explicit_store
    e = os.environ if env is None else env
    for var in ("CMUX_CHROME_HEADLESS_SHELL_PRISM_STORE", "PRISM_ARTIFACT_STORE"):
        val = (e.get(var) or "").strip()
        if val:
            return val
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


def _valid_coords(version: str, platform: str) -> bool:
    return bool(_VERSION_RE.match(version)) and platform in VALID_PLATFORMS


def shell_binary_path(root_dir: Path, platform: str) -> Path:
    return root_dir / f"chrome-headless-shell-{platform}" / "chrome-headless-shell"


def artifact_key_for(version: str, platform: str) -> str:
    digest = hashlib.sha256(
        f"{PRISM_AC_SCHEMA}\0{version}\0{platform}".encode("utf-8")
    ).hexdigest()
    return f"chrome-headless-shell-{version}-{platform}-{digest[:16]}"


def ac_digest_for(version: str, platform: str) -> str:
    payload = {
        "platform": platform,
        "schema": PRISM_AC_SCHEMA,
        "version": version,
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
    version: str,
    platform: str,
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
            or data.get("platform") != platform
            or data.get("artifact_key") != art_key
        ):
            return None
        for hfield in ("manifest_hash", "content_digest", "bin_sha256"):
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


def _valid_shell_binary(path: Path) -> bool:
    try:
        return not path.is_symlink() and path.is_file() and os.access(path, os.X_OK)
    except OSError:
        return False


def store_shell(
    *,
    version: str,
    platform: str,
    src_dir: Path,
    store_dir: str | None = None,
    env: Mapping[str, str] | None = None,
) -> dict:
    t0 = time.monotonic()
    res: dict = {
        "stored": False,
        "early_cutoff": False,
        "ac_written": False,
        "version": version,
        "platform": platform,
        "artifact_key": "",
        "ac_digest": "",
        "reason": "",
    }
    if not _valid_coords(version, platform) or is_cache_disabled(env):
        res["reason"] = "disabled"
        return res
    art_key = artifact_key_for(version, platform)
    digest = ac_digest_for(version, platform)
    res["artifact_key"] = art_key
    res["ac_digest"] = digest
    if src_dir.is_symlink() or not src_dir.is_dir():
        res["reason"] = "missing_src_dir"
        return res
    bin_file = shell_binary_path(src_dir, platform)
    if not _valid_shell_binary(bin_file):
        res["reason"] = "missing_shell_binary"
        return res
    try:
        bin_sha = sha256_file(bin_file)
    except OSError as exc:
        res["reason"] = f"read_error:{exc}"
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

    # Buck2 output-digest early cutoff on store: if prismd AC + CAS already hold a
    # verified manifest with the exact same binary digest, skip re-packing.
    sock_path = resolve_prismd_socket(env)
    if sock_path:
        existing = ac_get_receipt(
            sock_path,
            digest,
            version=version,
            platform=platform,
            art_key=art_key,
        )
        if existing and existing.get("bin_sha256") == bin_sha:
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
                        "bin_sha256": bin_sha,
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
            "bin_sha256": bin_sha,
            "files": int(data.get("files") or 0),
            "logical_bytes": int(data.get("logical_bytes") or 0),
        }
    )

    if sock_path:
        receipt = {
            "artifact_key": art_key,
            "bin_sha256": bin_sha,
            "content_digest": content_digest,
            "manifest_hash": manifest_hash,
            "platform": platform,
            "schema": PRISM_AC_SCHEMA,
            "version": version,
        }
        res["ac_written"] = ac_put_receipt(sock_path, digest, receipt)

    res["elapsed_ms"] = round((time.monotonic() - t0) * 1000.0, 2)
    return res


def _atomic_swap_dir(staged: Path, dest: Path) -> None:
    if not dest.exists() and not dest.is_symlink():
        os.rename(staged, dest)
        return
    backup = dest.parent / f".{dest.name}.old.{os.getpid()}.{secrets.token_hex(4)}"
    os.rename(dest, backup)
    try:
        os.rename(staged, dest)
    except Exception:
        try:
            os.rename(backup, dest)
        except OSError:
            pass
        raise
    shutil.rmtree(backup, ignore_errors=True)


def restore_shell(
    *,
    version: str,
    platform: str,
    dest_dir: Path,
    store_dir: str | None = None,
    env: Mapping[str, str] | None = None,
) -> dict:
    t0 = time.monotonic()
    res: dict = {
        "hit": False,
        "early_cutoff": False,
        "source": "miss",
        "version": version,
        "platform": platform,
        "artifact_key": "",
        "ac_digest": "",
        "reason": "",
    }
    if not _valid_coords(version, platform) or is_cache_disabled(env):
        res["reason"] = "disabled"
        return res
    art_key = artifact_key_for(version, platform)
    digest = ac_digest_for(version, platform)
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
            platform=platform,
            art_key=art_key,
        )
        if sock_path
        else None
    )
    expected_digest = str(receipt["content_digest"]) if receipt else ""
    expected_bin_sha = str(receipt["bin_sha256"]) if receipt else ""

    # Buck2 zero-copy early cutoff: if dest_dir already holds the verified binary,
    # preserve inode/mtime and skip materialization completely.
    existing_bin = shell_binary_path(dest_dir, platform)
    if expected_bin_sha and _valid_shell_binary(existing_bin):
        try:
            if sha256_file(existing_bin) == expected_bin_sha:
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

    dest_dir.parent.mkdir(parents=True, exist_ok=True)
    tmp_dir: Path | None = Path(
        tempfile.mkdtemp(prefix=".chs.prism-tmp.", dir=str(dest_dir.parent))
    )
    try:
        rc, mat_data, stderr = _run_prism_artifact(
            bin_path,
            ["materialize", "--store", resolved_store, *selector, "--dest", str(tmp_dir)],
        )
        if rc != 0 or not mat_data:
            res["reason"] = f"materialize_failed:{stderr or rc}"
            return res
        mat_bin = shell_binary_path(tmp_dir, platform)
        if not _valid_shell_binary(mat_bin):
            res["reason"] = "missing_materialized_binary"
            return res
        actual_sha = sha256_file(mat_bin)
        if expected_bin_sha and actual_sha != expected_bin_sha:
            res["reason"] = "bin_sha256_mismatch"
            return res
        _atomic_swap_dir(tmp_dir, dest_dir)
        tmp_dir = None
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
        if tmp_dir is not None and tmp_dir.exists():
            shutil.rmtree(tmp_dir, ignore_errors=True)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        description="Prism CAS + prismd L1 AC cache for chrome-headless-shell (ensure-system-chrome.sh)"
    )
    sub = parser.add_subparsers(dest="cmd", required=True)

    p_restore = sub.add_parser("restore", help="Restore chrome-headless-shell tree from Prism CAS")
    p_restore.add_argument("--version", required=True)
    p_restore.add_argument("--platform", required=True)
    p_restore.add_argument("--dest", type=Path, required=True)
    p_restore.add_argument("--store", default=None)
    p_restore.add_argument("--json", action="store_true")

    p_store = sub.add_parser("store", help="Store chrome-headless-shell tree into Prism CAS + prismd AC")
    p_store.add_argument("--version", required=True)
    p_store.add_argument("--platform", required=True)
    p_store.add_argument("--src", type=Path, required=True)
    p_store.add_argument("--store", default=None)
    p_store.add_argument("--json", action="store_true")

    p_status = sub.add_parser("status", help="Inspect Prism CAS + prismd AC config for a coordinate")
    p_status.add_argument("--version", required=True)
    p_status.add_argument("--platform", required=True)
    p_status.add_argument("--store", default=None)

    args = parser.parse_args(argv)
    if args.cmd == "restore":
        res = restore_shell(
            version=args.version,
            platform=args.platform,
            dest_dir=args.dest,
            store_dir=args.store,
        )
        if args.json:
            print(json.dumps(res, sort_keys=True))
        return 0 if res.get("hit") else 1
    if args.cmd == "store":
        res = store_shell(
            version=args.version,
            platform=args.platform,
            src_dir=args.src,
            store_dir=args.store,
        )
        if args.json:
            print(json.dumps(res, sort_keys=True))
        return 0 if res.get("stored") else 1
    if args.cmd == "status":
        out = {
            "scope": PRISM_AC_SCOPE,
            "schema": PRISM_AC_SCHEMA,
            "disabled": is_cache_disabled(),
            "prism_artifact_bin": resolve_prism_artifact_bin(),
            "prismd_socket": resolve_prismd_socket(),
            "store": resolve_artifact_store(explicit_store=args.store),
            "artifact_key": artifact_key_for(args.version, args.platform)
            if _valid_coords(args.version, args.platform)
            else "",
            "ac_digest": ac_digest_for(args.version, args.platform)
            if _valid_coords(args.version, args.platform)
            else "",
        }
        print(json.dumps(out, sort_keys=True))
        return 0
    return 2


if __name__ == "__main__":
    raise SystemExit(main())
