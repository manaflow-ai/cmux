#!/usr/bin/env python3
"""Fail-open Prism CAS (prism-artifact) + prismd L1 Action Cache adapter for playwright-install.sh.

Caches Playwright browser engine directories (``webkit-*``, ``chromium-*``,
``chromium_headless_shell-*``, ``firefox-*``, ``ffmpeg-*``) in local NVMe Prism
CAS + ``prismd`` L1 Action Cache (with Buck2 zero-copy early cutoff) ahead of
200-350 MB CDN downloads in ``scripts/ci/playwright-install.sh`` (23 workflow
call sites):

  - Strict content-addressed key: reads exact pinned revisions from
    ``node_modules/playwright-core/browsers.json`` (including ``revisionOverrides``)
    and keys each browser directory by ``(schema, dir_name, host_platform_id)``,
    where ``host_platform_id`` includes OS, arch, and Linux distro release
    (``/etc/os-release`` ``ID-VERSION_ID``) so OS-specific builds never collide.
  - Requires Playwright\x27s ``INSTALLATION_COMPLETE`` marker inside every stored
    or restored browser directory.
  - Buck2 zero-copy early cutoff (zero dotfiles inside browser dirs): external
    stat+sample stamps in ``<store>/.pw-prism-stamps/`` short-circuit unmodified
    browser dirs with ``bytes_restored=0``; store skips intact already-cached dirs.
  - Hermetic activation guard: activates only when ``CMUX_PLAYWRIGHT_PRISM_STORE``
    or ``PRISM_ARTIFACT_STORE`` is set OR a live ``prismd`` socket is reachable.

Strict fail-open & Rule #0 invariants:
  - Honors Yield-If-Set on ``PRISM_DAEMON_SOCKET`` and ``PRISM_ARTIFACT_BIN``
    (including ``""``).
  - Honors ``CMUX_PRISMD_DISABLE=1``, ``CMUX_PRISM_DAEMON=0|off|false|no``, and
    ``CMUX_PLAYWRIGHT_NO_PRISM_CACHE=1``.
"""
from __future__ import annotations

import argparse
from collections.abc import Mapping, Sequence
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
import subprocess
import sys
import tempfile
import time

try:
    import pwd
except ImportError:  # Windows
    pwd = None

PRISM_AC_SCOPE = "ci-playwright-browsers"
PRISM_AC_SCHEMA = "cmux-playwright-browsers-cas/v1"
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
_SAFE_NAME_RE = re.compile(r"^[A-Za-z0-9._-]+$")
_STAMP_SAMPLE_LIMIT = 8
_STAMP_MAX_SCAN_ENTRIES = 30000
_SUPPORTED_BROWSERS = frozenset({"webkit", "chromium", "chromium-headless-shell", "firefox", "ffmpeg"})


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
    if (e.get("CMUX_PLAYWRIGHT_NO_PRISM_CACHE") or "").strip().lower() in ("1", "true", "yes", "on"):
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
    for var in ("CMUX_PLAYWRIGHT_PRISM_STORE", "PRISM_ARTIFACT_STORE"):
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


def resolve_browsers_root(env: Mapping[str, str] | None = None) -> Path:
    e = os.environ if env is None else env
    pw_path = (e.get("PLAYWRIGHT_BROWSERS_PATH") or "").strip()
    if pw_path and pw_path != "0":
        return Path(pw_path)
    if platform.system() == "Darwin":
        return Path(_real_home(e)) / "Library" / "Caches" / "ms-playwright"
    xdg = (e.get("XDG_CACHE_HOME") or "").strip()
    if xdg:
        return Path(xdg) / "ms-playwright"
    return Path(_real_home(e)) / ".cache" / "ms-playwright"


def detect_host_platform_id(env: Mapping[str, str] | None = None) -> tuple[str, str]:
    """Return (host_platform_id, playwright_override_key)."""
    e = os.environ if env is None else env
    override = (e.get("CMUX_PLAYWRIGHT_HOST_PLATFORM") or "").strip()
    if override:
        return override, override
    sys_name = platform.system().lower()
    arch_raw = platform.machine().lower()
    arch = "arm64" if arch_raw in ("aarch64", "arm64") else ("x64" if arch_raw in ("x86_64", "amd64") else arch_raw)
    if sys_name == "linux":
        distro = "linux"
        ver = ""
        try:
            for line in Path("/etc/os-release").read_text(encoding="utf-8").splitlines():
                if line.startswith("ID="):
                    distro = line.split("=", 1)[1].strip().strip("\"\x27").lower()
                elif line.startswith("VERSION_ID="):
                    ver = line.split("=", 1)[1].strip().strip("\"\x27")
        except OSError:
            pass
        pw_key = f"{distro}{ver}-{arch}" if ver else f"{distro}-{arch}"
        return f"linux-{distro}{ver}-{arch}", pw_key
    if sys_name == "darwin":
        mac_ver = platform.mac_ver()[0].split(".")[0] or "unknown"
        pw_key = f"mac{mac_ver}-arm64" if arch == "arm64" else f"mac{mac_ver}"
        return f"darwin-{mac_ver}-{arch}", pw_key
    return f"{sys_name}-{arch}", f"{sys_name}-{arch}"


def resolve_browser_dirs(
    project_dir: Path,
    requested_browsers: Sequence[str],
    *,
    env: Mapping[str, str] | None = None,
) -> list[str] | None:
    """Resolve exact ms-playwright directory names (e.g. webkit-2336) from browsers.json."""
    browsers = [b for b in requested_browsers if b and not b.startswith("-")]
    if not browsers:
        return None
    for b in browsers:
        if b not in _SUPPORTED_BROWSERS:
            return None
    bjson = project_dir / "node_modules" / "playwright-core" / "browsers.json"
    if not bjson.is_file():
        return None
    try:
        data = json.loads(bjson.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError):
        return None
    entries = {
        str(item.get("name")): item
        for item in (data.get("browsers") or [])
        if isinstance(item, dict) and item.get("name") and item.get("revision")
    }
    _, pw_override_key = detect_host_platform_id(env)

    needed_names: list[str] = []
    for b in browsers:
        if b == "chromium":
            for sub in ("chromium", "chromium-headless-shell", "ffmpeg"):
                if sub in entries and sub not in needed_names:
                    needed_names.append(sub)
        else:
            if b not in entries:
                return None
            if b not in needed_names:
                needed_names.append(b)

    dirs: list[str] = []
    for name in needed_names:
        item = entries.get(name)
        if not item:
            return None
        overrides = item.get("revisionOverrides") or {}
        rev = str(overrides.get(pw_override_key) or item["revision"])
        dir_prefix = name.replace("-", "_")
        dir_name = f"{dir_prefix}-{rev}"
        if not _SAFE_NAME_RE.match(dir_name):
            return None
        dirs.append(dir_name)
    return dirs


def sha256_file(path: Path) -> str:
    if hasattr(hashlib, "file_digest"):
        with path.open("rb") as fh:
            return hashlib.file_digest(fh, "sha256").hexdigest()
    h = hashlib.sha256()
    with path.open("rb") as fh:
        for chunk in iter(lambda: fh.read(1048576), b""):
            h.update(chunk)
    return h.hexdigest()


def artifact_key_for(dir_name: str, host_platform: str) -> str:
    digest = hashlib.sha256(f"{PRISM_AC_SCHEMA}\0{host_platform}\0{dir_name}".encode("utf-8")).hexdigest()
    return f"pw-{dir_name[:40]}-{digest[:16]}"


def ac_digest_for(dir_name: str, host_platform: str) -> str:
    payload = {"dir_name": dir_name, "host_platform": host_platform, "schema": PRISM_AC_SCHEMA}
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


def ac_get_receipt(sock_path: str, digest: str, *, dir_name: str, host_platform: str, art_key: str) -> dict | None:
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
            or data.get("dir_name") != dir_name
            or data.get("host_platform") != host_platform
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


def _dir_fingerprint(root: Path) -> dict | None:
    if root.is_symlink() or not root.is_dir() or not (root / "INSTALLATION_COMPLETE").is_file():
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
    return Path(store_dir) / ".pw-prism-stamps" / f"{dest_key}.json"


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


def store_browsers(
    *,
    project_dir: Path,
    browsers: Sequence[str],
    store_dir: str | None = None,
    env: Mapping[str, str] | None = None,
) -> dict:
    t0 = time.monotonic()
    res: dict = {"stored": False, "items": [], "reason": ""}
    if is_cache_disabled(env):
        res["reason"] = "disabled"
        return res
    dir_names = resolve_browser_dirs(project_dir, browsers, env=env)
    if not dir_names:
        res["reason"] = "unresolved_browsers"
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
    os.makedirs(resolved_store, exist_ok=True)
    host_platform, _ = detect_host_platform_id(env)
    browsers_root = resolve_browsers_root(env)

    all_ok = True
    for dir_name in dir_names:
        src_dir = browsers_root / dir_name
        item_res: dict = {"dir_name": dir_name, "stored": False, "early_cutoff": False}
        if src_dir.is_symlink() or not src_dir.is_dir() or not (src_dir / "INSTALLATION_COMPLETE").is_file():
            item_res["reason"] = "missing_complete_dir"
            res["items"].append(item_res)
            all_ok = False
            continue
        art_key = artifact_key_for(dir_name, host_platform)
        digest = ac_digest_for(dir_name, host_platform)
        if sock_path:
            existing = ac_get_receipt(sock_path, digest, dir_name=dir_name, host_platform=host_platform, art_key=art_key)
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
                    item_res.update({"stored": True, "early_cutoff": True, "manifest_hash": mh})
                    res["items"].append(item_res)
                    continue
        gen_id = f"{int(time.time())}-{os.getpid()}-{secrets.token_hex(4)}"
        rc, data, stderr = _run_prism_artifact(
            bin_path, ["store", "--store", resolved_store, "--target", str(src_dir), "--key", art_key, "--gen", gen_id]
        )
        if rc != 0 or not data:
            item_res["reason"] = f"store_failed:{stderr or rc}"
            res["items"].append(item_res)
            all_ok = False
            continue
        mh = str(data.get("manifest_hash") or "")
        cd = str(data.get("content_digest") or "")
        if not _HEX64_RE.match(mh) or not _HEX64_RE.match(cd):
            item_res["reason"] = "invalid_store_metadata"
            res["items"].append(item_res)
            all_ok = False
            continue
        ac_written = False
        if sock_path:
            ac_written = ac_put_receipt(
                sock_path,
                digest,
                {
                    "artifact_key": art_key,
                    "content_digest": cd,
                    "dir_name": dir_name,
                    "host_platform": host_platform,
                    "manifest_hash": mh,
                    "schema": PRISM_AC_SCHEMA,
                },
            )
        _write_stamp(resolved_store, src_dir, art_key=art_key, manifest_hash=mh, content_digest=cd)
        item_res.update({"stored": True, "ac_written": ac_written, "manifest_hash": mh, "content_digest": cd})
        res["items"].append(item_res)

    res["stored"] = all_ok and bool(res["items"])
    res["elapsed_ms"] = round((time.monotonic() - t0) * 1000.0, 2)
    return res


def restore_browsers(
    *,
    project_dir: Path,
    browsers: Sequence[str],
    store_dir: str | None = None,
    env: Mapping[str, str] | None = None,
) -> dict:
    t0 = time.monotonic()
    res: dict = {"hit": False, "early_cutoff": False, "items": [], "reason": ""}
    if is_cache_disabled(env):
        res["reason"] = "disabled"
        return res
    dir_names = resolve_browser_dirs(project_dir, browsers, env=env)
    if not dir_names:
        res["reason"] = "unresolved_browsers"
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

    host_platform, _ = detect_host_platform_id(env)
    browsers_root = resolve_browsers_root(env)
    browsers_root.mkdir(parents=True, exist_ok=True)

    all_hit = True
    all_cutoff = True
    for dir_name in dir_names:
        dest_dir = browsers_root / dir_name
        art_key = artifact_key_for(dir_name, host_platform)
        digest = ac_digest_for(dir_name, host_platform)
        item_res: dict = {"dir_name": dir_name, "hit": False, "early_cutoff": False, "source": "miss"}

        receipt = (
            ac_get_receipt(sock_path, digest, dir_name=dir_name, host_platform=host_platform, art_key=art_key)
            if sock_path
            else None
        )
        expected_mh = str(receipt["manifest_hash"]) if receipt else ""
        expected_cd = str(receipt["content_digest"]) if receipt else ""

        if expected_mh and expected_cd and _matches_stamp(
            resolved_store, dest_dir, art_key=art_key, manifest_hash=expected_mh, content_digest=expected_cd
        ):
            item_res.update({"hit": True, "early_cutoff": True, "source": "early_cutoff", "bytes_restored": 0})
            res["items"].append(item_res)
            continue

        all_cutoff = False
        selector: list[str] | None = None
        has_data: dict | None = None
        source_kind = "cas_key"

        if receipt:
            rc, cand, _ = _run_prism_artifact(
                bin_path, ["has", "--store", resolved_store, "--manifest", expected_mh, "--check-blobs"]
            )
            if rc == 0 and cand and cand.get("present") is True:
                if str(cand.get("content_digest") or "") != expected_cd:
                    item_res["reason"] = "ac_digest_mismatch"
                    res["items"].append(item_res)
                    all_hit = False
                    continue
                selector = ["--manifest", expected_mh]
                has_data = cand
                source_kind = "prismd_ac+cas"

        if selector is None:
            rc, cand, _ = _run_prism_artifact(
                bin_path, ["has", "--store", resolved_store, "--key", art_key, "--check-blobs"]
            )
            if rc != 0 or not cand or cand.get("present") is not True:
                item_res["reason"] = "cas_miss"
                res["items"].append(item_res)
                all_hit = False
                continue
            if expected_cd and str(cand.get("content_digest") or "") != expected_cd:
                item_res["reason"] = "ac_digest_mismatch"
                res["items"].append(item_res)
                all_hit = False
                continue
            selector = ["--key", art_key]
            has_data = cand
            source_kind = "prismd_verified+cas_key" if expected_cd else "cas_key"

        tmp_dir: Path | None = Path(tempfile.mkdtemp(prefix=f".{dir_name}.prism-tmp.", dir=str(browsers_root)))
        try:
            rc, mat_data, stderr = _run_prism_artifact(
                bin_path, ["materialize", "--store", resolved_store, *selector, "--dest", str(tmp_dir)]
            )
            if rc != 0 or not mat_data or not (tmp_dir / "INSTALLATION_COMPLETE").is_file():
                item_res["reason"] = f"materialize_failed:{stderr or rc}"
                res["items"].append(item_res)
                all_hit = False
                continue
            _atomic_rename_swap_dir(tmp_dir, dest_dir)
            tmp_dir = None
            mh = str((has_data or {}).get("manifest_hash") or expected_mh)
            cd = str((has_data or {}).get("content_digest") or expected_cd)
            if mh and cd:
                _write_stamp(resolved_store, dest_dir, art_key=art_key, manifest_hash=mh, content_digest=cd)
            item_res.update(
                {
                    "hit": True,
                    "source": source_kind,
                    "bytes_restored": int(mat_data.get("bytes_restored") or 0),
                    "cloned_files": int(mat_data.get("cloned_files") or 0),
                }
            )
            res["items"].append(item_res)
        except OSError as exc:
            item_res["reason"] = f"swap_failed:{exc}"
            res["items"].append(item_res)
            all_hit = False
        finally:
            if tmp_dir is not None and tmp_dir.exists():
                shutil.rmtree(tmp_dir, ignore_errors=True)

    res["hit"] = all_hit and bool(res["items"])
    res["early_cutoff"] = res["hit"] and all_cutoff
    res["elapsed_ms"] = round((time.monotonic() - t0) * 1000.0, 2)
    return res


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Prism CAS + prismd L1 AC cache for playwright-install.sh")
    sub = parser.add_subparsers(dest="cmd", required=True)
    for name in ("restore", "store"):
        sp = sub.add_parser(name)
        sp.add_argument("--project-dir", type=Path, default=Path("."))
        sp.add_argument("--store", default=None)
        sp.add_argument("--json", action="store_true")
        sp.add_argument("browsers", nargs=argparse.REMAINDER)

    args = parser.parse_args(argv)
    browsers = [b for b in args.browsers if b != "--"]
    if args.cmd == "restore":
        res = restore_browsers(project_dir=args.project_dir, browsers=browsers, store_dir=args.store)
        if args.json:
            print(json.dumps(res, sort_keys=True))
        return 0 if res.get("hit") else 1
    if args.cmd == "store":
        res = store_browsers(project_dir=args.project_dir, browsers=browsers, store_dir=args.store)
        if args.json:
            print(json.dumps(res, sort_keys=True))
        return 0 if res.get("stored") else 1
    return 2


if __name__ == "__main__":
    raise SystemExit(main())
