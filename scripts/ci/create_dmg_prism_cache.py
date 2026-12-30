#!/usr/bin/env python3
"""Fail-open Prism CAS + prismd L1 AC + Buck2 early-cutoff adapter for install-create-dmg.sh.

``scripts/ci/nightly-steps/install-create-dmg.sh`` installs ``create-dmg@${CREATE_DMG_VERSION}``
globally via npm (compiling native ``fs-xattr`` / ``macos-alias`` node-gyp addons) whenever the
resident toolchain slot and local cache miss. Wiring fail-open Prism CAS + ``prismd`` L1 AC
eliminates repeated npm fetches and native rebuilds across runners/lanes:

  - Strict content-addressed key: ``(create_dmg_version, node_abi, os, arch, script_sha256)``.
  - Package integrity gate: only stores/restores complete trees containing both
    ``node_modules/create-dmg/cli.js`` and ``node_modules/create-dmg/package.json``, verifying
    ``cli_js_sha256`` and ``package_json_sha256`` on restore.
  - Relative symlink preservation: records validated relative symlinks (e.g. ``.bin/*``) in
    the ``prismd`` L1 AC receipt and recreates them safely (refusing absolute or escaping
    targets fail-closed) after ``prism-artifact materialize``.
  - Buck2 zero-copy early cutoff:
      * ``restore`` checks a local stamp + directory fingerprint against the ``prismd`` L1 AC
        ``content_digest`` and skips CAS materialization when ``dest_lib`` already matches.
      * ``store`` compares the tree ``content_digest`` against the existing ``prismd`` L1 AC
        receipt and skips redundant ``prism-artifact store`` + ``PUT`` when identical.

Strict fail-open & Rule #0 invariants:
  - Honors Yield-If-Set on ``PRISM_DAEMON_SOCKET`` and ``PRISM_ARTIFACT_BIN`` (including ``""``).
  - Honors ``CMUX_PRISMD_DISABLE=1``, ``CMUX_PRISM_DAEMON=0|off|false|no``, and
    ``CMUX_CREATE_DMG_NO_PRISM_CACHE=1``.
  - Inactive by default when neither ``prismd`` nor ``prism-artifact`` is present.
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

PRISM_AC_SCOPE = "ci-create-dmg"
PRISM_AC_SCHEMA = "create-dmg-prism-ac/v1"
PRISM_STAMP_NAME = ".prism-create-dmg-stamp.json"
PRISM_AC_TTL_S = 30 * 24 * 3600
PRISM_CONNECT_TIMEOUT_S = 0.5
PRISM_IO_TIMEOUT_S = 2.0
PRISM_CMD_TIMEOUT_S = 90.0
PRISM_MAX_RECEIPT_BYTES = 65536
_STAMP_SAMPLE_LIMIT = 24
_MAX_SYMLINKS = 256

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
    if (e.get("CMUX_CREATE_DMG_NO_PRISM_CACHE") or "").strip().lower() in ("1", "true", "yes", "on"):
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
    for var in ("CMUX_CREATE_DMG_PRISM_STORE", "PRISM_ARTIFACT_STORE"):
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


def artifact_key_for(version: str, node_abi: str, os_name: str, arch: str) -> str:
    raw = f"{version}:{node_abi}:{os_name}:{arch}"
    short = hashlib.sha256(raw.encode("utf-8")).hexdigest()[:24]
    return f"create-dmg-{short}"


def ac_digest_for(
    *,
    version: str,
    node_abi: str,
    os_name: str,
    arch: str,
    script_sha: str | None = None,
) -> str:
    payload = {
        "arch": arch,
        "node_abi": node_abi,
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


def _valid_safe_rel_symlink(rel_path: str, target: str) -> bool:
    if not rel_path or not target or "\0" in rel_path or "\0" in target:
        return False
    if os.path.isabs(rel_path) or os.path.isabs(target):
        return False
    p_parts = Path(rel_path).parts
    if any(part in ("..", "") for part in p_parts):
        return False
    # Resolve target relative to symlink's parent and verify it stays inside root.
    resolved = os.path.normpath(os.path.join(os.path.dirname(rel_path), target))
    if resolved == ".." or resolved.startswith("../") or os.path.isabs(resolved):
        return False
    return True


def _collect_safe_symlinks(root: Path) -> list[list[str]] | None:
    links: list[list[str]] = []
    try:
        for dirpath, dirnames, filenames in os.walk(root, followlinks=False):
            dirnames.sort()
            filenames.sort()
            for name in list(dirnames) + list(filenames):
                full = Path(dirpath) / name
                if not full.is_symlink():
                    continue
                rel = os.path.relpath(full, root).replace(os.sep, "/")
                target = os.readlink(full)
                if not _valid_safe_rel_symlink(rel, target):
                    return None
                links.append([rel, target])
                if len(links) > _MAX_SYMLINKS:
                    return None
        links.sort()
        return links
    except OSError:
        return None


def _recreate_safe_symlinks(root: Path, symlinks: list[list[str]]) -> bool:
    try:
        root_real = root.resolve()
        for item in symlinks:
            if not isinstance(item, list) or len(item) != 2:
                return False
            rel, target = item
            if not isinstance(rel, str) or not isinstance(target, str):
                return False
            if not _valid_safe_rel_symlink(rel, target):
                return False
            dest = root / rel
            dest.parent.mkdir(parents=True, exist_ok=True)
            if dest.parent.resolve() != root_real and root_real not in dest.parent.resolve().parents:
                return False
            if dest.exists() or dest.is_symlink():
                if dest.is_dir() and not dest.is_symlink():
                    shutil.rmtree(dest)
                else:
                    dest.unlink()
            os.symlink(target, dest)
        return True
    except OSError:
        return False


def _validate_create_dmg_tree(lib_dir: Path) -> tuple[str, str] | None:
    """Verify real create-dmg install tree (both cli.js and package.json present)."""
    if lib_dir.is_symlink() or not lib_dir.is_dir():
        return None
    pkg_dir = lib_dir / "node_modules" / "create-dmg"
    cli_js = pkg_dir / "cli.js"
    pkg_json = pkg_dir / "package.json"
    if not cli_js.is_file() or cli_js.is_symlink() or not pkg_json.is_file() or pkg_json.is_symlink():
        return None
    try:
        return sha256_file(cli_js), sha256_file(pkg_json)
    except OSError:
        return None


def _dir_fingerprint(root: Path) -> dict | None:
    if root.is_symlink() or not root.is_dir():
        return None
    file_count = 0
    dir_count = 0
    total_bytes = 0
    tree_hasher = hashlib.sha256()
    samples_meta: list[tuple[str, int, int, int]] = []
    try:
        for dirpath, dirnames, filenames in os.walk(root, followlinks=False):
            dirnames.sort()
            filenames.sort()
            rel_dir = os.path.relpath(dirpath, root).replace(os.sep, "/")
            if rel_dir == ".":
                rel_dir = ""
            d_st = os.lstat(dirpath)
            dir_count += 1
            d_mtime = 0 if rel_dir == "" else d_st.st_mtime_ns
            tree_hasher.update(f"D\0{rel_dir}\0{d_mtime}\n".encode("utf-8"))
            for fname in filenames:
                if rel_dir == "" and fname == PRISM_STAMP_NAME:
                    continue
                fpath = os.path.join(dirpath, fname)
                st = os.lstat(fpath)
                rel = fname if not rel_dir else f"{rel_dir}/{fname}"
                file_count += 1
                total_bytes += st.st_size
                if os.path.islink(fpath):
                    target = os.readlink(fpath)
                    tree_hasher.update(f"L\0{rel}\0{target}\n".encode("utf-8"))
                else:
                    tree_hasher.update(
                        f"F\0{rel}\0{st.st_mode}\0{st.st_size}\0{st.st_mtime_ns}\0{st.st_ino}\n".encode("utf-8")
                    )
                    if len(samples_meta) < _STAMP_SAMPLE_LIMIT:
                        samples_meta.append((rel, st.st_size, st.st_mtime_ns, st.st_ino))
        samples = [[rel, sz, mt, ino, sha256_file(root / rel)] for rel, sz, mt, ino in samples_meta]
        return {
            "dir_count": dir_count,
            "file_count": file_count,
            "samples": samples,
            "total_bytes": total_bytes,
            "tree_meta_sha256": tree_hasher.hexdigest(),
        }
    except OSError:
        return None


def _compute_tree_content_digest(root: Path, symlinks: list[list[str]]) -> str | None:
    """Deterministic content-only digest across regular files and relative symlinks (early cutoff)."""
    h = hashlib.sha256()
    try:
        for dirpath, dirnames, filenames in os.walk(root, followlinks=False):
            dirnames.sort()
            filenames.sort()
            rel_dir = os.path.relpath(dirpath, root).replace(os.sep, "/")
            if rel_dir == ".":
                rel_dir = ""
            for fname in filenames:
                if rel_dir == "" and fname == PRISM_STAMP_NAME:
                    continue
                fpath = Path(dirpath) / fname
                if fpath.is_symlink():
                    continue
                rel = fname if not rel_dir else f"{rel_dir}/{fname}"
                st = fpath.lstat()
                h.update(f"F\0{rel}\0{st.st_mode & 0o777}\0{st.st_size}\0{sha256_file(fpath)}\n".encode("utf-8"))
        for rel, target in symlinks:
            h.update(f"L\0{rel}\0{target}\n".encode("utf-8"))
        return h.hexdigest()
    except OSError:
        return None


def ac_get_receipt(
    sock_path: str,
    digest: str,
    *,
    version: str,
    node_abi: str,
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
            or data.get("node_abi") != node_abi
            or data.get("os") != os_name
            or data.get("arch") != arch
            or data.get("artifact_key") != art_key
        ):
            return None
        for hfield in ("manifest_hash", "content_digest", "cli_js_sha256", "package_json_sha256"):
            val = data.get(hfield)
            if not isinstance(val, str) or not _HEX64_RE.match(val):
                return None
        symlinks = data.get("symlinks", [])
        if not isinstance(symlinks, list) or len(symlinks) > _MAX_SYMLINKS:
            return None
        for item in symlinks:
            if not isinstance(item, list) or len(item) != 2:
                return None
            if not isinstance(item[0], str) or not isinstance(item[1], str):
                return None
            if not _valid_safe_rel_symlink(item[0], item[1]):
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


def _write_stamp(dest_lib: Path, *, ac_digest: str, content_digest: str, cli_js_sha256: str, pkg_json_sha256: str) -> None:
    fp = _dir_fingerprint(dest_lib)
    if fp is None:
        return
    stamp = {
        "ac_digest": ac_digest,
        "cli_js_sha256": cli_js_sha256,
        "content_digest": content_digest,
        "fingerprint": fp,
        "package_json_sha256": pkg_json_sha256,
        "schema": PRISM_AC_SCHEMA,
    }
    tmp = dest_lib / f".{PRISM_STAMP_NAME}.tmp.{os.getpid()}.{secrets.token_hex(4)}"
    try:
        tmp.write_text(json.dumps(stamp, sort_keys=True, separators=(",", ":")), encoding="utf-8")
        os.replace(tmp, dest_lib / PRISM_STAMP_NAME)
    except OSError:
        try:
            tmp.unlink(missing_ok=True)
        except OSError:
            pass


def _matches_early_cutoff(dest_lib: Path, *, ac_digest: str, receipt: dict) -> bool:
    stamp_path = dest_lib / PRISM_STAMP_NAME
    if not stamp_path.is_file() or stamp_path.is_symlink():
        return False
    try:
        stamp = json.loads(stamp_path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError):
        return False
    if not isinstance(stamp, dict):
        return False
    if (
        stamp.get("schema") != PRISM_AC_SCHEMA
        or stamp.get("ac_digest") != ac_digest
        or stamp.get("content_digest") != receipt.get("content_digest")
        or stamp.get("cli_js_sha256") != receipt.get("cli_js_sha256")
        or stamp.get("package_json_sha256") != receipt.get("package_json_sha256")
    ):
        return False
    hashes = _validate_create_dmg_tree(dest_lib)
    if hashes is None:
        return False
    if hashes[0] != receipt.get("cli_js_sha256") or hashes[1] != receipt.get("package_json_sha256"):
        return False
    fp = _dir_fingerprint(dest_lib)
    return fp is not None and fp == stamp.get("fingerprint")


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


def restore_create_dmg(
    *,
    version: str,
    node_abi: str,
    dest_lib: Path,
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
    if not _SAFE_TOKEN_RE.match(version) or not _SAFE_TOKEN_RE.match(node_abi):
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

    art_key = artifact_key_for(version, node_abi, o, a)
    digest = ac_digest_for(version=version, node_abi=node_abi, os_name=o, arch=a)
    receipt = ac_get_receipt(
        sock_path,
        digest,
        version=version,
        node_abi=node_abi,
        os_name=o,
        arch=a,
        art_key=art_key,
    )
    if receipt is None:
        res["reason"] = "ac_miss"
        res["elapsed_ms"] = round((time.monotonic() - t0) * 1000.0, 2)
        return res

    # Buck2 output-digest early cutoff: skip CAS materialize if dest_lib already matches.
    if _matches_early_cutoff(dest_lib, ac_digest=digest, receipt=receipt):
        res["early_cutoff"] = True
        res["hit"] = True
        res["reason"] = "early_cutoff"
        res["source"] = "prism-l1-ac"
        res["elapsed_ms"] = round((time.monotonic() - t0) * 1000.0, 2)
        return res

    dest_lib.parent.mkdir(parents=True, exist_ok=True)
    staged = dest_lib.parent / f".{dest_lib.name}.prism-stage.{os.getpid()}.{secrets.token_hex(4)}"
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
        symlinks = receipt.get("symlinks") or []
        if symlinks and not _recreate_safe_symlinks(staged, symlinks):
            res["reason"] = "symlink_restore_failed"
            return res
        hashes = _validate_create_dmg_tree(staged)
        if (
            hashes is None
            or hashes[0] != receipt["cli_js_sha256"]
            or hashes[1] != receipt["package_json_sha256"]
        ):
            res["reason"] = "integrity_mismatch"
            return res
        _write_stamp(
            staged,
            ac_digest=digest,
            content_digest=receipt["content_digest"],
            cli_js_sha256=hashes[0],
            pkg_json_sha256=hashes[1],
        )
        _atomic_rename_swap_dir(staged, dest_lib)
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


def store_create_dmg(
    *,
    version: str,
    node_abi: str,
    src_lib: Path,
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
    if not _SAFE_TOKEN_RE.match(version) or not _SAFE_TOKEN_RE.match(node_abi):
        res["reason"] = "invalid_key"
        res["elapsed_ms"] = round((time.monotonic() - t0) * 1000.0, 2)
        return res

    hashes = _validate_create_dmg_tree(src_lib)
    if hashes is None:
        res["reason"] = "invalid_tree"
        res["elapsed_ms"] = round((time.monotonic() - t0) * 1000.0, 2)
        return res
    cli_js_sha, pkg_json_sha = hashes

    o, a = _host_os_arch(os_name, arch)
    sock_path = resolve_prismd_socket(env)
    bin_path = resolve_prism_artifact_bin(env)
    resolved_store = resolve_artifact_store(explicit_store=store_dir, sock_path=sock_path, env=env)
    if not sock_path or not bin_path or not resolved_store:
        res["reason"] = "inactive"
        res["elapsed_ms"] = round((time.monotonic() - t0) * 1000.0, 2)
        return res

    symlinks = _collect_safe_symlinks(src_lib)
    if symlinks is None:
        res["reason"] = "unsafe_symlinks"
        res["elapsed_ms"] = round((time.monotonic() - t0) * 1000.0, 2)
        return res

    content_digest = _compute_tree_content_digest(src_lib, symlinks)
    if not content_digest:
        res["reason"] = "digest_failed"
        res["elapsed_ms"] = round((time.monotonic() - t0) * 1000.0, 2)
        return res

    art_key = artifact_key_for(version, node_abi, o, a)
    digest = ac_digest_for(version=version, node_abi=node_abi, os_name=o, arch=a)

    # Buck2 output-digest early cutoff: skip CAS store + AC PUT if identical content is already cached.
    existing = ac_get_receipt(
        sock_path,
        digest,
        version=version,
        node_abi=node_abi,
        os_name=o,
        arch=a,
        art_key=art_key,
    )
    if (
        existing is not None
        and existing.get("content_digest") == content_digest
        and existing.get("cli_js_sha256") == cli_js_sha
        and existing.get("package_json_sha256") == pkg_json_sha
        and (existing.get("symlinks") or []) == symlinks
    ):
        _write_stamp(
            src_lib,
            ac_digest=digest,
            content_digest=content_digest,
            cli_js_sha256=cli_js_sha,
            pkg_json_sha256=pkg_json_sha,
        )
        res["early_cutoff"] = True
        res["stored"] = True
        res["reason"] = "early_cutoff"
        res["content_digest"] = content_digest
        res["manifest_hash"] = existing["manifest_hash"]
        res["elapsed_ms"] = round((time.monotonic() - t0) * 1000.0, 2)
        return res

    Path(resolved_store).mkdir(parents=True, exist_ok=True)
    # Remove local stamp before CAS store so stamp mtimes don't pollute CAS manifest.
    stamp_path = src_lib / PRISM_STAMP_NAME
    try:
        stamp_path.unlink(missing_ok=True)
    except OSError:
        pass

    gen_id = f"g-{int(time.time())}-{secrets.token_hex(4)}"
    rc, store_json, _ = _run_prism_artifact(
        bin_path,
        [
            "store",
            "--store",
            resolved_store,
            "--target",
            str(src_lib),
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
    if not isinstance(manifest_hash, str) or not _HEX64_RE.match(manifest_hash):
        res["reason"] = "bad_manifest_hash"
        res["elapsed_ms"] = round((time.monotonic() - t0) * 1000.0, 2)
        return res

    receipt = {
        "arch": a,
        "artifact_key": art_key,
        "cli_js_sha256": cli_js_sha,
        "content_digest": content_digest,
        "manifest_hash": manifest_hash,
        "node_abi": node_abi,
        "os": o,
        "package_json_sha256": pkg_json_sha,
        "schema": PRISM_AC_SCHEMA,
        "symlinks": symlinks,
        "version": version,
    }
    if not ac_put_receipt(sock_path, digest, receipt):
        res["reason"] = "ac_put_failed"
        res["elapsed_ms"] = round((time.monotonic() - t0) * 1000.0, 2)
        return res

    _write_stamp(
        src_lib,
        ac_digest=digest,
        content_digest=content_digest,
        cli_js_sha256=cli_js_sha,
        pkg_json_sha256=pkg_json_sha,
    )
    res["stored"] = True
    res["reason"] = "stored"
    res["manifest_hash"] = manifest_hash
    res["content_digest"] = content_digest
    res["elapsed_ms"] = round((time.monotonic() - t0) * 1000.0, 2)
    return res


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description="Fail-open Prism CAS + prismd L1 AC cache for install-create-dmg.sh")
    sub = ap.add_subparsers(dest="cmd", required=True)
    for name in ("restore", "store"):
        p = sub.add_parser(name)
        p.add_argument("--version", required=True)
        p.add_argument("--node-abi", required=True)
        p.add_argument("--lib-dir", required=True, type=Path)
        p.add_argument("--os", dest="os_name")
        p.add_argument("--arch")
        p.add_argument("--store")
        p.add_argument("--json", action="store_true")
    args = ap.parse_args(argv)
    if args.cmd == "restore":
        res = restore_create_dmg(
            version=args.version,
            node_abi=args.node_abi,
            dest_lib=args.lib_dir,
            os_name=args.os_name,
            arch=args.arch,
            store_dir=args.store,
        )
        if args.json:
            print(json.dumps(res, sort_keys=True))
        return 0 if res.get("hit") else 1
    res = store_create_dmg(
        version=args.version,
        node_abi=args.node_abi,
        src_lib=args.lib_dir,
        os_name=args.os_name,
        arch=args.arch,
        store_dir=args.store,
    )
    if args.json:
        print(json.dumps(res, sort_keys=True))
    return 0 if res.get("stored") else 1


if __name__ == "__main__":
    sys.exit(main())
