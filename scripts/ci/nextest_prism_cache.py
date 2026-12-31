#!/usr/bin/env python3
"""Fail-open Prism CAS (prism-artifact) + prismd L1 Action Cache adapter for install-nextest.sh.

Adds a fast local Prism CAS + prismd L1 Action Cache tier (with Buck2 zero-copy
output-digest early cutoff) ahead of GitHub Releases downloads in
``scripts/ci/install-nextest.sh``:

  - ``restore``: probes ``prismd`` L1 AC (``ci-nextest`` scope) + ``prism-artifact has
    --check-blobs``; if ``<dest>/cargo-nextest`` already exists and matches the verified
    binary SHA-256 (``manifest.sha256``), short-circuits via zero-copy early cutoff
    (``bytes_restored=0``, inode/mtime preserved); otherwise materializes into a staging
    directory, verifies ``manifest.sha256`` and ``metadata.txt`` (``NEXTEST_VERSION``,
    ``NEXTEST_ASSET``, ``ARCHIVE_SHA256``), and atomically installs ``<dest>/cargo-nextest``.
  - ``store``: stages ``cargo-nextest`` alongside generated ``manifest.sha256`` and
    ``metadata.txt``, stores via ``prism-artifact store``, and publishes a compact JSON
    receipt to ``prismd`` L1 AC.

Strict fail-open & Rule #0 invariants:
  - Honors Yield-If-Set on ``PRISM_DAEMON_SOCKET`` and ``PRISM_ARTIFACT_BIN`` (including ``""``).
  - Honors ``CMUX_PRISMD_DISABLE=1``, ``CMUX_PRISM_DAEMON=0|off|false|no``, and
    ``CMUX_NEXTEST_NO_PRISM_CACHE=1``.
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

PRISM_AC_SCOPE = "ci-nextest"
PRISM_AC_SCHEMA = "cmux-nextest-cas/v1"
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
    if (e.get("CMUX_NEXTEST_NO_PRISM_CACHE") or "").strip().lower() in ("1", "true", "yes", "on"):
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
    for var in ("CMUX_NEXTEST_PRISM_STORE", "PRISM_ARTIFACT_STORE"):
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


def artifact_key_for(version: str, asset: str, archive_sha256: str) -> str:
    digest = hashlib.sha256(
        f"{PRISM_AC_SCHEMA}\0{version}\0{asset}\0{archive_sha256}".encode("utf-8")
    ).hexdigest()
    return f"nextest-{version}-{digest[:24]}"


def ac_digest_for(version: str, asset: str, archive_sha256: str) -> str:
    payload = {
        "archive_sha256": archive_sha256,
        "asset": asset,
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
        return -1, None, str(exc)
    return proc.returncode, _parse_json(proc.stdout), (proc.stderr or "").strip()


def ac_get_receipt(
    sock_path: str,
    digest: str,
    *,
    version: str,
    asset: str,
    archive_sha256: str,
    art_key: str,
) -> dict | None:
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
        data.get("version") != version
        or data.get("asset") != asset
        or data.get("archive_sha256") != archive_sha256
        or data.get("artifact_key") != art_key
    ):
        return None
    for field in ("manifest_hash", "content_digest", "bin_sha256"):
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


def verify_bundle_dir(
    bundle_dir: Path,
    *,
    expected_version: str,
    expected_asset: str,
    expected_archive_sha: str,
) -> str | None:
    bin_path = bundle_dir / "cargo-nextest"
    manifest_path = bundle_dir / "manifest.sha256"
    meta_path = bundle_dir / "metadata.txt"
    for req in (bin_path, manifest_path, meta_path):
        if req.is_symlink() or not req.is_file():
            return None
    if not os.access(bin_path, os.X_OK):
        return None
    try:
        manifest_lines = [line.strip() for line in manifest_path.read_text(encoding="utf-8").splitlines() if line.strip()]
    except OSError:
        return None
    if len(manifest_lines) != 1:
        return None
    tokens = manifest_lines[0].split()
    if len(tokens) != 2 or tokens[1] != "cargo-nextest" or not _HEX64_RE.match(tokens[0].lower()):
        return None
    expected_bin_sha = tokens[0].lower()
    if sha256_file(bin_path) != expected_bin_sha:
        return None

    meta: dict[str, str] = {}
    try:
        for line in meta_path.read_text(encoding="utf-8").splitlines():
            line = line.strip()
            if not line or "=" not in line:
                continue
            k, v = line.split("=", 1)
            meta[k] = v
    except OSError:
        return None
    if (
        meta.get("NEXTEST_VERSION") != expected_version
        or meta.get("NEXTEST_ASSET") != expected_asset
        or meta.get("ARCHIVE_SHA256") != expected_archive_sha
    ):
        return None
    return expected_bin_sha


def store_nextest(
    *,
    version: str,
    asset: str,
    archive_sha256: str,
    src_dir: Path,
    store_dir: str | None = None,
    env: Mapping[str, str] | None = None,
) -> dict:
    t0 = time.monotonic()
    art_key = artifact_key_for(version, asset, archive_sha256)
    digest = ac_digest_for(version, asset, archive_sha256)
    res: dict = {
        "stored": False,
        "ac_written": False,
        "version": version,
        "asset": asset,
        "artifact_key": art_key,
        "ac_digest": digest,
        "reason": "",
    }
    if not (version and asset and _HEX64_RE.match(archive_sha256)) or is_cache_disabled(env):
        res["reason"] = "disabled"
        return res
    src_bin = src_dir / "cargo-nextest"
    if src_bin.is_symlink() or not _is_executable_file(str(src_bin)):
        res["reason"] = "missing_nextest_bin"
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

    stage_dir = Path(tempfile.mkdtemp(prefix=".nextest-prism-stage."))
    try:
        staged_bin = stage_dir / "cargo-nextest"
        shutil.copy2(src_bin, staged_bin)
        staged_bin.chmod(0o755)
        bin_sha = sha256_file(staged_bin)
        (stage_dir / "manifest.sha256").write_text(f"{bin_sha}  cargo-nextest\n", encoding="utf-8")
        (stage_dir / "metadata.txt").write_text(
            f"NEXTEST_VERSION={version}\nNEXTEST_ASSET={asset}\nARCHIVE_SHA256={archive_sha256}\n",
            encoding="utf-8",
        )
        gen_id = f"{int(time.time())}-{os.getpid()}-{secrets.token_hex(4)}"
        rc, data, stderr = _run_prism_artifact(
            bin_path,
            ["store", "--store", resolved_store, "--target", str(stage_dir), "--key", art_key, "--gen", gen_id],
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
            "archive_sha256": archive_sha256,
            "artifact_key": art_key,
            "asset": asset,
            "bin_sha256": bin_sha,
            "content_digest": content_digest,
            "manifest_hash": manifest_hash,
            "schema": PRISM_AC_SCHEMA,
            "version": version,
        }
        res["ac_written"] = ac_put_receipt(sock_path, digest, receipt)

    res["elapsed_ms"] = round((time.monotonic() - t0) * 1000.0, 2)
    return res


def restore_nextest(
    *,
    version: str,
    asset: str,
    archive_sha256: str,
    dest_dir: Path,
    store_dir: str | None = None,
    env: Mapping[str, str] | None = None,
) -> dict:
    t0 = time.monotonic()
    art_key = artifact_key_for(version, asset, archive_sha256)
    digest = ac_digest_for(version, asset, archive_sha256)
    res: dict = {
        "hit": False,
        "early_cutoff": False,
        "source": "miss",
        "version": version,
        "asset": asset,
        "artifact_key": art_key,
        "ac_digest": digest,
        "reason": "",
    }
    if not (version and asset and _HEX64_RE.match(archive_sha256)) or is_cache_disabled(env):
        res["reason"] = "disabled"
        return res

    # Buck2 zero-copy early cutoff: if dest_dir already holds the exact verified bundle, preserve inodes/mtimes!
    existing_sha = verify_bundle_dir(
        dest_dir,
        expected_version=version,
        expected_asset=asset,
        expected_archive_sha=archive_sha256,
    )
    if existing_sha:
        res.update(
            {
                "hit": True,
                "early_cutoff": True,
                "source": "early_cutoff",
                "bin_sha256": existing_sha,
                "bytes_restored": 0,
                "elapsed_ms": round((time.monotonic() - t0) * 1000.0, 2),
            }
        )
        return res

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
            asset=asset,
            archive_sha256=archive_sha256,
            art_key=art_key,
        )
        if sock_path
        else None
    )
    expected_digest = str(receipt["content_digest"]) if receipt else ""
    expected_bin_sha = str(receipt["bin_sha256"]) if receipt else ""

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
        tempfile.mkdtemp(prefix=f".{dest_dir.name}.prism-tmp.", dir=str(dest_dir.parent))
    )
    try:
        rc, mat_data, stderr = _run_prism_artifact(
            bin_path, ["materialize", "--store", resolved_store, *selector, "--dest", str(tmp_dir)]
        )
        if rc != 0 or not mat_data:
            res["reason"] = f"materialize_failed:{stderr or rc}"
            return res
        got_bin_sha = verify_bundle_dir(
            tmp_dir,
            expected_version=version,
            expected_asset=asset,
            expected_archive_sha=archive_sha256,
        )
        if not got_bin_sha:
            res["reason"] = "bundle_verify_failed"
            return res
        if expected_bin_sha and got_bin_sha != expected_bin_sha:
            res["reason"] = "bin_sha256_mismatch"
            return res
        dest_dir.mkdir(parents=True, exist_ok=True)
        for fname in ("cargo-nextest", "manifest.sha256", "metadata.txt"):
            src_f = tmp_dir / fname
            dst_f = dest_dir / fname
            staged_f = dest_dir / f".{fname}.{os.getpid()}.{secrets.token_hex(4)}.tmp"
            os.replace(src_f, staged_f)
            if fname == "cargo-nextest":
                staged_f.chmod(0o755)
            os.replace(staged_f, dst_f)
        res.update(
            {
                "hit": True,
                "early_cutoff": False,
                "source": source_kind,
                "store": resolved_store,
                "manifest_hash": str(mat_data.get("manifest_hash") or (has_data or {}).get("manifest_hash") or ""),
                "content_digest": str((has_data or {}).get("content_digest") or expected_digest),
                "bin_sha256": got_bin_sha,
                "bytes_restored": int(mat_data.get("bytes_restored") or 0),
                "elapsed_ms": round((time.monotonic() - t0) * 1000.0, 2),
            }
        )
        return res
    finally:
        if tmp_dir is not None and tmp_dir.exists():
            shutil.rmtree(tmp_dir, ignore_errors=True)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Fail-open Prism CAS + prismd L1 AC adapter for install-nextest.sh")
    sub = parser.add_subparsers(dest="cmd", required=True)
    for cmd_name in ("restore", "store"):
        p = sub.add_parser(cmd_name)
        p.add_argument("--version", required=True)
        p.add_argument("--asset", required=True)
        p.add_argument("--sha256", required=True)
        p.add_argument("--store", default=None)
        p.add_argument("--json", action="store_true")
        if cmd_name == "restore":
            p.add_argument("--dest", required=True, type=Path)
        else:
            p.add_argument("--src", required=True, type=Path)

    args = parser.parse_args(argv)
    if args.cmd == "restore":
        res = restore_nextest(
            version=args.version,
            asset=args.asset,
            archive_sha256=args.sha256,
            dest_dir=args.dest,
            store_dir=args.store,
        )
        if args.json:
            print(json.dumps(res, sort_keys=True))
        return 0 if res["hit"] else 1

    res = store_nextest(
        version=args.version,
        asset=args.asset,
        archive_sha256=args.sha256,
        src_dir=args.src,
        store_dir=args.store,
    )
    if args.json:
        print(json.dumps(res, sort_keys=True))
    return 0


if __name__ == "__main__":
    sys.exit(main())
