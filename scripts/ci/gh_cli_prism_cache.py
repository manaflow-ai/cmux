#!/usr/bin/env python3
"""Fail-open Prism CAS + prismd L1 AC + Buck2 early-cutoff adapter for nightly-steps/ensure-gh.sh.

``scripts/ci/nightly-steps/ensure-gh.sh`` downloads a pinned ``gh`` release archive from
``github.com/cli/cli``, validates its SHA-256, and unpacks the ``gh`` binary into
``$RUNNER_TEMP/pinned-gh-$GH_PIN_VERSION/bin/gh`` on every runner missing ``gh``.

Wiring fail-open Prism CAS + ``prismd`` L1 AC eliminates repeated GitHub release downloads and
archive extraction:

  - Strict content-addressed key: ``(gh_version, asset_name, archive_sha256, os, arch, script_sha256)``.
    Because ``archive_sha256`` (including test overrides via ``GH_PIN_SHA256``) is part of the
    AC key, custom/negative test hashes never collide with the pinned release binary.
  - Binary integrity verification: checks ``gh_bin_sha256`` and executable bit (``0755``) on
    every restore before atomic swap into ``bin_dir``.
  - Buck2 zero-copy early cutoff:
      * ``restore`` checks ``bin_dir/gh`` SHA-256 against the ``prismd`` L1 AC receipt and skips
        CAS materialization when already present and identical.
      * ``store`` skips ``prism-artifact store`` + ``PUT`` when ``prismd`` L1 AC already holds
        the exact ``gh_bin_sha256`` / ``content_digest``.

Strict fail-open & Rule #0 invariants:
  - Honors Yield-If-Set on ``PRISM_DAEMON_SOCKET`` and ``PRISM_ARTIFACT_BIN`` (including ``""``).
  - Honors ``CMUX_PRISMD_DISABLE=1``, ``CMUX_PRISM_DAEMON=0|off|false|no``, and
    ``CMUX_GH_CLI_NO_PRISM_CACHE=1``.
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
import pwd
import re
import secrets
import shutil
import socket
import subprocess
import sys
import time

PRISM_AC_SCOPE = "ci-gh-cli"
PRISM_AC_SCHEMA = "gh-cli-prism-ac/v1"
PRISM_AC_TTL_S = 30 * 24 * 3600
PRISM_CONNECT_TIMEOUT_S = 0.5
PRISM_IO_TIMEOUT_S = 2.0
PRISM_CMD_TIMEOUT_S = 60.0
PRISM_MAX_RECEIPT_BYTES = 16384

PRISM_DEFAULT_SOCKETS = (
    "/run/cmux-prismd/prismd.sock",
    "/run/prismd/prismd.sock",
    "/var/run/prismd/prismd.sock",
    "/tmp/prismd.sock",
)
PRISM_DEFAULT_BINS = (
    "/opt/cmux/prism/prism-artifact",
    "/usr/local/bin/prism-artifact",
    "/opt/homebrew/bin/prism-artifact",
)
_HEX64_RE = re.compile(r"^[0-9a-f]{64}$")
_SAFE_TOKEN_RE = re.compile(r"^[A-Za-z0-9._+-]{1,128}$")


def _real_home(env: Mapping[str, str]) -> str:
    env_home = (env.get("HOME") or "").strip()
    if env_home:
        return env_home
    try:
        return pwd.getpwuid(os.getuid()).pw_dir
    except KeyError:
        return "/tmp"


def is_cache_disabled(env: Mapping[str, str] | None = None) -> bool:
    e = os.environ if env is None else env
    if (e.get("CMUX_GH_CLI_NO_PRISM_CACHE") or "").strip().lower() in ("1", "true", "yes", "on"):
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
    for var in ("CMUX_GH_CLI_PRISM_STORE", "PRISM_ARTIFACT_STORE"):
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


def _script_sha256() -> str:
    try:
        return sha256_file(Path(__file__).resolve())
    except OSError:
        return "unknown"


def _host_os_arch(os_name: str | None = None, arch: str | None = None) -> tuple[str, str]:
    o = (os_name or platform.system() or "unknown").strip().lower()
    a = (arch or platform.machine() or "unknown").strip().lower()
    if a == "amd64":
        a = "x86_64"
    elif a == "aarch64":
        a = "arm64"
    return o, a


def artifact_key_for(version: str, asset: str, archive_sha256: str, os_name: str, arch: str) -> str:
    raw = f"{version}:{asset}:{archive_sha256}:{os_name}:{arch}"
    short = hashlib.sha256(raw.encode("utf-8")).hexdigest()[:24]
    return f"gh-cli-{short}"


def ac_digest_for(
    *,
    version: str,
    asset: str,
    archive_sha256: str,
    os_name: str,
    arch: str,
    script_sha: str | None = None,
) -> str:
    payload = {
        "arch": arch,
        "archive_sha256": archive_sha256,
        "asset": asset,
        "os": os_name,
        "schema": PRISM_AC_SCHEMA,
        "script_sha256": script_sha if script_sha is not None else _script_sha256(),
        "version": version,
    }
    raw = json.dumps(payload, sort_keys=True, separators=(",", ":")).encode("utf-8")
    return hashlib.sha256(raw).hexdigest()


class _PrismUnixConn(http.client.HTTPConnection):
    def __init__(self, sock_path: str, timeout: float = PRISM_IO_TIMEOUT_S) -> None:
        super().__init__("localhost", timeout=timeout)
        self._sock_path = sock_path

    def connect(self) -> None:
        s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        s.settimeout(self.timeout)
        s.connect(self._sock_path)
        self.sock = s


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


def ac_get_receipt(
    sock_path: str,
    digest: str,
    *,
    version: str,
    asset: str,
    archive_sha256: str,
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
            or data.get("asset") != asset
            or data.get("archive_sha256") != archive_sha256
            or data.get("os") != os_name
            or data.get("arch") != arch
            or data.get("artifact_key") != art_key
        ):
            return None
        for hfield in ("manifest_hash", "content_digest", "gh_bin_sha256"):
            val = data.get(hfield)
            if not isinstance(val, str) or not _HEX64_RE.match(val):
                return None
        sz = data.get("gh_bin_size")
        if not isinstance(sz, int) or isinstance(sz, bool) or sz <= 0:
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


def _atomic_rename_swap_dir(staged: Path, dest: Path) -> None:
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


def restore_gh_cli(
    *,
    version: str,
    asset: str,
    archive_sha256: str,
    bin_dir: Path,
    os_name: str | None = None,
    arch: str | None = None,
    store_dir: str | None = None,
    env: Mapping[str, str] | None = None,
) -> dict:
    t0 = time.monotonic()
    res: dict = {
        "early_cutoff": False,
        "elapsed_ms": 0.0,
        "hit": False,
        "reason": "miss",
        "source": "none",
    }
    sha_norm = archive_sha256.strip().lower()
    if not _SAFE_TOKEN_RE.match(version) or not _SAFE_TOKEN_RE.match(asset) or not _HEX64_RE.match(sha_norm):
        res["reason"] = "invalid_key"
        res["elapsed_ms"] = round((time.monotonic() - t0) * 1000.0, 2)
        return res

    o, a = _host_os_arch(os_name, arch)
    sock_path = resolve_prismd_socket(env)
    bin_path = resolve_prism_artifact_bin(env)
    resolved_store = resolve_artifact_store(explicit_store=store_dir, sock_path=sock_path, env=env)
    if not sock_path or not bin_path or not resolved_store:
        res["reason"] = "inactive"
        res["elapsed_ms"] = round((time.monotonic() - t0) * 1000.0, 2)
        return res

    art_key = artifact_key_for(version, asset, sha_norm, o, a)
    digest = ac_digest_for(version=version, asset=asset, archive_sha256=sha_norm, os_name=o, arch=a)
    receipt = ac_get_receipt(
        sock_path,
        digest,
        version=version,
        asset=asset,
        archive_sha256=sha_norm,
        os_name=o,
        arch=a,
        art_key=art_key,
    )
    if receipt is None:
        res["reason"] = "ac_miss"
        res["elapsed_ms"] = round((time.monotonic() - t0) * 1000.0, 2)
        return res

    # Buck2 output-digest early cutoff: if bin_dir/gh already matches receipt SHA-256 + size.
    existing_gh = bin_dir / "gh"
    if existing_gh.is_file() and not existing_gh.is_symlink():
        try:
            if (
                existing_gh.stat().st_size == receipt["gh_bin_size"]
                and sha256_file(existing_gh) == receipt["gh_bin_sha256"]
            ):
                if not os.access(existing_gh, os.X_OK):
                    existing_gh.chmod(0o755)
                res["early_cutoff"] = True
                res["hit"] = True
                res["reason"] = "early_cutoff"
                res["source"] = "prism-l1-ac"
                res["elapsed_ms"] = round((time.monotonic() - t0) * 1000.0, 2)
                return res
        except OSError:
            pass

    bin_dir.parent.mkdir(parents=True, exist_ok=True)
    staged = bin_dir.parent / f".{bin_dir.name}.prism-stage.{os.getpid()}.{secrets.token_hex(4)}"
    try:
        rc, mat_json, _ = _run_prism_artifact(
            bin_path,
            [
                "materialize",
                "--store",
                resolved_store,
                "--manifest",
                receipt["manifest_hash"],
                "--key",
                art_key,
                "--dest",
                str(staged),
            ],
        )
        if rc != 0 or not staged.is_dir():
            res["reason"] = "materialize_failed"
            return res
        staged_gh = staged / "gh"
        if not staged_gh.is_file() or staged_gh.is_symlink():
            res["reason"] = "missing_gh_binary"
            return res
        if (
            staged_gh.stat().st_size != receipt["gh_bin_size"]
            or sha256_file(staged_gh) != receipt["gh_bin_sha256"]
        ):
            res["reason"] = "integrity_mismatch"
            return res
        staged_gh.chmod(0o755)
        _atomic_rename_swap_dir(staged, bin_dir)
        res["hit"] = True
        res["reason"] = "hit"
        res["source"] = "prism-cas"
        res["manifest_hash"] = receipt["manifest_hash"]
        res["content_digest"] = receipt["content_digest"]
        if isinstance(mat_json, dict):
            res["bytes_restored"] = mat_json.get("bytes_restored", 0)
        return res
    except Exception:
        res["reason"] = "exception"
        return res
    finally:
        shutil.rmtree(staged, ignore_errors=True)
        res["elapsed_ms"] = round((time.monotonic() - t0) * 1000.0, 2)


def store_gh_cli(
    *,
    version: str,
    asset: str,
    archive_sha256: str,
    bin_dir: Path,
    os_name: str | None = None,
    arch: str | None = None,
    store_dir: str | None = None,
    env: Mapping[str, str] | None = None,
) -> dict:
    t0 = time.monotonic()
    res: dict = {
        "early_cutoff": False,
        "elapsed_ms": 0.0,
        "reason": "skipped",
        "stored": False,
    }
    sha_norm = archive_sha256.strip().lower()
    if not _SAFE_TOKEN_RE.match(version) or not _SAFE_TOKEN_RE.match(asset) or not _HEX64_RE.match(sha_norm):
        res["reason"] = "invalid_key"
        res["elapsed_ms"] = round((time.monotonic() - t0) * 1000.0, 2)
        return res

    gh_bin = bin_dir / "gh"
    if not gh_bin.is_file() or gh_bin.is_symlink():
        res["reason"] = "missing_gh_binary"
        res["elapsed_ms"] = round((time.monotonic() - t0) * 1000.0, 2)
        return res

    o, a = _host_os_arch(os_name, arch)
    sock_path = resolve_prismd_socket(env)
    bin_path = resolve_prism_artifact_bin(env)
    resolved_store = resolve_artifact_store(explicit_store=store_dir, sock_path=sock_path, env=env)
    if not sock_path or not bin_path or not resolved_store:
        res["reason"] = "inactive"
        res["elapsed_ms"] = round((time.monotonic() - t0) * 1000.0, 2)
        return res

    try:
        gh_size = gh_bin.stat().st_size
        gh_sha = sha256_file(gh_bin)
    except OSError:
        res["reason"] = "stat_failed"
        res["elapsed_ms"] = round((time.monotonic() - t0) * 1000.0, 2)
        return res
    if gh_size <= 0:
        res["reason"] = "empty_binary"
        res["elapsed_ms"] = round((time.monotonic() - t0) * 1000.0, 2)
        return res

    art_key = artifact_key_for(version, asset, sha_norm, o, a)
    digest = ac_digest_for(version=version, asset=asset, archive_sha256=sha_norm, os_name=o, arch=a)

    # Buck2 output-digest early cutoff: skip CAS store + AC PUT if identical gh binary is cached.
    existing = ac_get_receipt(
        sock_path,
        digest,
        version=version,
        asset=asset,
        archive_sha256=sha_norm,
        os_name=o,
        arch=a,
        art_key=art_key,
    )
    if (
        existing is not None
        and existing.get("gh_bin_sha256") == gh_sha
        and existing.get("gh_bin_size") == gh_size
    ):
        res["early_cutoff"] = True
        res["stored"] = True
        res["reason"] = "early_cutoff"
        res["manifest_hash"] = existing["manifest_hash"]
        res["content_digest"] = existing["content_digest"]
        res["elapsed_ms"] = round((time.monotonic() - t0) * 1000.0, 2)
        return res

    Path(resolved_store).mkdir(parents=True, exist_ok=True)
    gen_id = f"g-{int(time.time())}-{secrets.token_hex(4)}"
    rc, store_json, _ = _run_prism_artifact(
        bin_path,
        [
            "store",
            "--store",
            resolved_store,
            "--target",
            str(bin_dir),
            "--key",
            art_key,
            "--gen",
            gen_id,
        ],
    )
    if rc != 0 or not isinstance(store_json, dict):
        res["reason"] = "store_failed"
        res["elapsed_ms"] = round((time.monotonic() - t0) * 1000.0, 2)
        return res

    manifest_hash = store_json.get("manifest_hash")
    content_digest = store_json.get("content_digest") or gh_sha
    if not isinstance(manifest_hash, str) or not _HEX64_RE.match(manifest_hash):
        res["reason"] = "bad_manifest_hash"
        res["elapsed_ms"] = round((time.monotonic() - t0) * 1000.0, 2)
        return res
    if not isinstance(content_digest, str) or not _HEX64_RE.match(content_digest):
        content_digest = gh_sha

    receipt = {
        "arch": a,
        "archive_sha256": sha_norm,
        "artifact_key": art_key,
        "asset": asset,
        "content_digest": content_digest,
        "gh_bin_sha256": gh_sha,
        "gh_bin_size": gh_size,
        "manifest_hash": manifest_hash,
        "os": o,
        "schema": PRISM_AC_SCHEMA,
        "version": version,
    }
    if not ac_put_receipt(sock_path, digest, receipt):
        res["reason"] = "ac_put_failed"
        res["elapsed_ms"] = round((time.monotonic() - t0) * 1000.0, 2)
        return res

    res["stored"] = True
    res["reason"] = "stored"
    res["manifest_hash"] = manifest_hash
    res["content_digest"] = content_digest
    res["elapsed_ms"] = round((time.monotonic() - t0) * 1000.0, 2)
    return res


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description="Fail-open Prism CAS + prismd L1 AC cache for ensure-gh.sh")
    sub = ap.add_subparsers(dest="cmd", required=True)
    for name in ("restore", "store"):
        p = sub.add_parser(name)
        p.add_argument("--version", required=True)
        p.add_argument("--asset", required=True)
        p.add_argument("--archive-sha256", required=True)
        p.add_argument("--bin-dir", required=True, type=Path)
        p.add_argument("--os", dest="os_name")
        p.add_argument("--arch")
        p.add_argument("--store")
        p.add_argument("--json", action="store_true")
    args = ap.parse_args(argv)
    if args.cmd == "restore":
        res = restore_gh_cli(
            version=args.version,
            asset=args.asset,
            archive_sha256=args.archive_sha256,
            bin_dir=args.bin_dir,
            os_name=args.os_name,
            arch=args.arch,
            store_dir=args.store,
        )
        if args.json:
            print(json.dumps(res, sort_keys=True))
        return 0 if res.get("hit") else 1
    res = store_gh_cli(
        version=args.version,
        asset=args.asset,
        archive_sha256=args.archive_sha256,
        bin_dir=args.bin_dir,
        os_name=args.os_name,
        arch=args.arch,
        store_dir=args.store,
    )
    if args.json:
        print(json.dumps(res, sort_keys=True))
    return 0 if res.get("stored") else 1


if __name__ == "__main__":
    sys.exit(main())
