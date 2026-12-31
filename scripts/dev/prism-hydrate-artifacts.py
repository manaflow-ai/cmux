#!/usr/bin/env python3
"""Fail-open local dev artifact hydration & ac-run wrapper powered by prism-artifact + prismd.

Allows dev Macs (and fleet hosts) to hydrate warm, content-addressed build artifacts
via ``prism-artifact materialize`` (APFS/reflink CoW clones) + ``prismd`` L1 Action
Cache instead of compiling locally:

  - ``web-bundles``: the 4 Vite/esbuild webview bundles + Chief memory inspector
    (keyed identically to ``scripts/cmux-next/web-bundle-key.py --source`` + bun version,
    sharing the exact ``ci-web-bundles`` scope with CI's ``ensure-web-bundles.sh``).
  - ``ghosttykit``: ``GhosttyKit.xcframework`` keyed by ``ghostty`` submodule SHA,
    build flavor, and pinned checksum in ``scripts/ghosttykit-checksums.txt``.
  - ``acpmux``: prebuilt ``cmux-tui``/``acpmux`` binary bundle keyed by
    ``cmux-tui/Cargo.lock`` (or ``scripts/cmux-tui-client-pin.txt``) + host OS/arch.

Also provides a fail-open ``ac-run`` wrapper around ``prism-artifact ac-run`` that
honors Rule #0 (Yield-If-Set on ``PRISM_DAEMON_SOCKET`` and ``PRISM_ARTIFACT_BIN``)
and falls back cleanly to direct execution whenever Prism is unavailable or disabled.
"""
from __future__ import annotations

import argparse
from collections.abc import Mapping
import concurrent.futures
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

PRISM_CONNECT_TIMEOUT_S = 0.5
PRISM_IO_TIMEOUT_S = 2.0
PRISM_CMD_TIMEOUT_S = 90.0
PRISM_AC_TTL_S = 604800
PRISM_MAX_RECEIPT_BYTES = 16384
PRISM_DEFAULT_SOCKET = "/run/cmux-prismd/prismd.sock"
PRISM_DEFAULT_BINS = ("/opt/cmux/prism/prism-artifact",)
_HEX64_RE = re.compile(r"^[0-9a-f]{64}$")

ARTIFACT_SPECS: dict[str, dict[str, str]] = {
    "web-bundles": {
        "scope": "ci-web-bundles",
        "schema": "cmux-web-bundles-cas/v1",
        "key_prefix": "web-bundles-",
    },
    "ghosttykit": {
        "scope": "ci-ghosttykit",
        "schema": "cmux-ghosttykit-cas/v1",
        "key_prefix": "ghosttykit-",
    },
    "acpmux": {
        "scope": "ci-acpmux-bin",
        "schema": "cmux-acpmux-bin-cas/v1",
        "key_prefix": "acpmux-bin-",
    },
    "app-ffi": {
        "scope": "ci-app-ffi-xcframework",
        "schema": "cmux-app-ffi-xcframework-cas/v1",
        "key_prefix": "app-ffi-xcf-",
    },
    "cmux-tui": {
        "scope": "ci-cmux-tui-bin",
        "schema": "cmux-cmux-tui-bin-cas/v1",
        "key_prefix": "cmux-tui-bin-",
    },
    "screen-sharing-helper": {
        "scope": "ci-screen-sharing-helper",
        "schema": "cmux-screen-sharing-helper-cas/v1",
        "key_prefix": "screen-helper-",
    },
    "optchat-chief": {
        "scope": "ci-optchat-chief",
        "schema": "cmux-optchat-chief-cas/v1",
        "key_prefix": "optchat-chief-",
    },
}

APP_FFI_STAGE_ENTRIES = (
    "CCmuxAppFFI.xcframework",
    "headers",
    ".xcframework.stamp",
    "macos/libcmux_app_ffi.a",
    "macos/libcmux_app_ffi.dylib",
    "macos/libcmux_app_ffi.dylib.dSYM",
)

WEB_BUNDLE_DIRS = (
    "Packages/macOS/CmuxNext/Sources/CmuxNextAgentPane/Resources/agent-pane",
    "Packages/macOS/CmuxNext/Sources/CmuxNextPages/Resources/pages",
    "Packages/macOS/CmuxNext/Sources/CmuxNextAgentActivity/Resources/agent-activity",
    "Resources/markdown-viewer/webviews-app",
)
WEB_BUNDLE_INSPECTOR = "Native/OptChat/optchat-chief/inspector/index.html"
GHOSTTYKIT_DEFAULT_FLAVOR = "crashsubdir-cmux-crash-sentry-off-noi18n-v2"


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


def is_disabled(env: Mapping[str, str] | None = None) -> bool:
    e = os.environ if env is None else env
    if (e.get("CMUX_PRISM_HYDRATE_DISABLE") or "").strip().lower() in ("1", "true", "yes", "on"):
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
    """Resolve live local prismd AF_UNIX socket, honoring Rule #0 (Yield-If-Set)."""
    if not hasattr(socket, "AF_UNIX"):
        return ""
    e = os.environ if env is None else env
    if is_disabled(e):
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
    """Resolve prism-artifact binary, honoring Rule #0 on PRISM_ARTIFACT_BIN."""
    e = os.environ if env is None else env
    if is_disabled(e):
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
    for var in ("CMUX_PRISM_ARTIFACT_STORE", "PRISM_ARTIFACT_STORE"):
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


def artifact_key_for(artifact: str, source_key: str) -> str:
    spec = ARTIFACT_SPECS[artifact]
    digest = hashlib.sha256(f"{spec['schema']}\0{source_key}".encode("utf-8")).hexdigest()
    return f"{spec['key_prefix']}{digest[:32]}"


def ac_digest_for(
    artifact: str,
    source_key: str,
    *,
    system: str | None = None,
    machine: str | None = None,
) -> str:
    spec = ARTIFACT_SPECS[artifact]
    payload = {
        "arch": machine or platform.machine(),
        "os": system or platform.system(),
        "schema": spec["schema"],
        "source_key": source_key,
    }
    raw = json.dumps(payload, sort_keys=True, separators=(",", ":")).encode("utf-8")
    return hashlib.sha256(raw).hexdigest()


def _sha256_file(path: Path) -> str:
    if hasattr(hashlib, "file_digest"):
        with path.open("rb") as fh:
            return hashlib.file_digest(fh, "sha256").hexdigest()
    h = hashlib.sha256()
    with path.open("rb") as fh:
        for chunk in iter(lambda: fh.read(1048576), b""):
            h.update(chunk)
    return h.hexdigest()


def _tree_sha256(root: Path) -> str:
    """Deterministic SHA-256 manifest digest of all files and symlinks under ``root``."""
    h = hashlib.sha256()
    entries: list[tuple[str, Path]] = []
    for dirpath, dirnames, filenames in os.walk(root):
        dirnames.sort()
        filenames.sort()
        rel_dir = os.path.relpath(dirpath, root)
        for name in filenames:
            rel = name if rel_dir == "." else os.path.join(rel_dir, name)
            entries.append((rel.replace(os.sep, "/"), Path(dirpath) / name))
    entries.sort(key=lambda item: item[0])
    for rel, fp in entries:
        if fp.is_symlink():
            h.update(f"L\0{rel}\0{os.readlink(fp)}\0".encode("utf-8"))
        elif fp.is_file():
            st = fp.stat()
            h.update(f"F\0{rel}\0{st.st_size}\0{_sha256_file(fp)}\0".encode("utf-8"))
    return h.hexdigest()


def _git_subtree_and_dirty_digest(
    repo: Path,
    *,
    tree_path: str,
    status_paths: tuple[str, ...],
) -> str:
    """Return O(1) HEAD:<tree_path> OID plus content digest of any dirty files under status_paths."""
    try:
        p = subprocess.run(
            ["git", "-C", str(repo), "rev-parse", f"HEAD:{tree_path}"],
            capture_output=True,
            text=True,
            timeout=10,
            check=False,
        )
    except (OSError, subprocess.SubprocessError):
        return ""
    if p.returncode != 0 or not p.stdout.strip():
        return ""
    tree_oid = p.stdout.strip()
    try:
        st = subprocess.run(
            ["git", "-C", str(repo), "status", "--porcelain", "-z", "--", *status_paths],
            capture_output=True,
            timeout=15,
            check=False,
        )
    except (OSError, subprocess.SubprocessError):
        return ""
    if st.returncode != 0:
        return ""
    if not st.stdout:
        return tree_oid
    h = hashlib.sha256()
    h.update(f"head:{tree_oid}\0".encode("utf-8"))
    tokens = st.stdout.split(b"\0")
    idx = 0
    while idx < len(tokens):
        rec = tokens[idx]
        idx += 1
        if not rec or len(rec) < 4:
            continue
        code = rec[:2].decode("utf-8", errors="replace")
        rel = rec[3:].decode("utf-8", errors="replace")
        if code[0] in ("R", "C") and idx < len(tokens):
            idx += 1
        fp = repo / rel
        if fp.is_symlink():
            h.update(f"D\0{code}\0{rel}\0L:{os.readlink(fp)}\0".encode("utf-8"))
        elif fp.is_file():
            h.update(f"D\0{code}\0{rel}\0F:{_sha256_file(fp)}\0".encode("utf-8"))
        else:
            h.update(f"D\0{code}\0{rel}\0ABSENT\0".encode("utf-8"))
    return f"{tree_oid}-dirty-{h.hexdigest()[:24]}"


def _copy_or_link_file(src: Path, dst: Path) -> None:
    dst.parent.mkdir(parents=True, exist_ok=True)
    if src.is_symlink():
        if dst.exists() or dst.is_symlink():
            dst.unlink()
        os.symlink(os.readlink(src), dst)
        return
    try:
        os.link(src, dst)
    except OSError:
        shutil.copy2(src, dst)


def _stage_app_ffi_outputs(src_root: Path, staging: Path) -> bool:
    """Stage only clean CCmuxAppFFI output artifacts (never Cargo target/slices)."""
    xcf = src_root / "CCmuxAppFFI.xcframework"
    lib_a = src_root / "macos" / "libcmux_app_ffi.a"
    dylib = src_root / "macos" / "libcmux_app_ffi.dylib"
    if not ((xcf / "Info.plist").is_file() and lib_a.is_file() and dylib.is_file()):
        return False
    for rel in APP_FFI_STAGE_ENTRIES:
        src_item = src_root / rel
        dst_item = staging / rel
        if not src_item.exists() and not src_item.is_symlink():
            continue
        if src_item.is_dir() and not src_item.is_symlink():
            for dirpath, _, filenames in os.walk(src_item):
                rel_sub = os.path.relpath(dirpath, src_item)
                for fn in filenames:
                    s_fp = Path(dirpath) / fn
                    d_fp = dst_item / fn if rel_sub == "." else dst_item / rel_sub / fn
                    _copy_or_link_file(s_fp, d_fp)
        else:
            _copy_or_link_file(src_item, dst_item)
    return True


def compute_source_key(artifact: str, repo: Path, env: Mapping[str, str] | None = None) -> tuple[str | None, str]:
    """Compute the exact content-addressed source key for an artifact in ``repo``."""
    e = os.environ if env is None else env
    if artifact == "web-bundles":
        key_script = repo / "scripts" / "cmux-next" / "web-bundle-key.py"
        if not key_script.is_file():
            return None, "missing_web_bundle_key_script"
        try:
            proc = subprocess.run(
                [sys.executable, str(key_script), str(repo), "--source"],
                capture_output=True,
                text=True,
                timeout=30,
                check=False,
            )
        except (OSError, subprocess.SubprocessError) as exc:
            return None, f"web_bundle_key_error:{exc}"
        if proc.returncode != 0 or not proc.stdout.strip():
            return None, f"web_bundle_key_failed:{proc.stderr.strip() or proc.returncode}"
        return proc.stdout.strip(), ""

    if artifact == "ghosttykit":
        ghostty_dir = repo / "ghostty"
        ghostty_sha = ""
        if ghostty_dir.exists():
            try:
                p = subprocess.run(
                    ["git", "-C", str(ghostty_dir), "rev-parse", "HEAD"],
                    capture_output=True,
                    text=True,
                    timeout=10,
                    check=False,
                )
                if p.returncode == 0:
                    ghostty_sha = p.stdout.strip()
            except (OSError, subprocess.SubprocessError):
                pass
        if not ghostty_sha:
            try:
                p = subprocess.run(
                    ["git", "-C", str(repo), "ls-tree", "HEAD", "ghostty"],
                    capture_output=True,
                    text=True,
                    timeout=10,
                    check=False,
                )
                parts = p.stdout.strip().split()
                if p.returncode == 0 and len(parts) >= 3:
                    ghostty_sha = parts[2]
            except (OSError, subprocess.SubprocessError):
                pass
        if not ghostty_sha:
            return None, "missing_ghostty_sha"
        crash_subdir = (e.get("CMUX_GHOSTTYKIT_CRASH_REPORT_SUBDIR") or "cmux/crash").replace("/", "-").replace("=", "-")
        flavor = f"crashsubdir-{crash_subdir}-sentry-off-noi18n-v2"
        pinned = ""
        checksums = repo / "scripts" / "ghosttykit-checksums.txt"
        if checksums.is_file():
            for line in checksums.read_text(encoding="utf-8", errors="replace").splitlines():
                cols = line.strip().split()
                if len(cols) >= 2 and cols[0] == ghostty_sha:
                    pinned = cols[1]
                    break
        dirty_suffix = ""
        if ghostty_dir.is_dir():
            try:
                gst = subprocess.run(
                    ["git", "-C", str(ghostty_dir), "status", "--porcelain", "-z"],
                    capture_output=True,
                    timeout=15,
                    check=False,
                )
                if gst.returncode == 0 and gst.stdout:
                    dh = hashlib.sha256()
                    dh.update(f"head:{ghostty_sha}\0".encode("utf-8"))
                    dirty_count = 0
                    tokens = gst.stdout.split(b"\0")
                    idx = 0
                    while idx < len(tokens):
                        rec = tokens[idx]
                        idx += 1
                        if not rec or len(rec) < 4:
                            continue
                        code = rec[:2].decode("utf-8", errors="replace")
                        rel = rec[3:].decode("utf-8", errors="replace")
                        if code[0] in ("R", "C") and idx < len(tokens):
                            idx += 1
                        rel_norm = rel.rstrip("/")
                        if (
                            rel_norm == "macos"
                            or rel_norm == "macos/GhosttyKit.xcframework"
                            or rel_norm.startswith("macos/GhosttyKit.xcframework/")
                            or rel_norm.startswith("macos/.cmux-hydrate-")
                        ):
                            continue
                        dirty_count += 1
                        fp = ghostty_dir / rel
                        if fp.is_symlink():
                            dh.update(f"D\0{code}\0{rel}\0L:{os.readlink(fp)}\0".encode("utf-8"))
                        elif fp.is_file():
                            dh.update(f"D\0{code}\0{rel}\0F:{_sha256_file(fp)}\0".encode("utf-8"))
                        else:
                            dh.update(f"D\0{code}\0{rel}\0ABSENT\0".encode("utf-8"))
                    if dirty_count > 0:
                        dirty_suffix = f"-dirty-{dh.hexdigest()[:24]}"
            except (OSError, subprocess.SubprocessError):
                pass
        key = f"{ghostty_sha}-{flavor}" + (f"-{pinned[:16]}" if pinned else "") + dirty_suffix
        return key, ""

    if artifact == "acpmux":
        h = hashlib.sha256()
        found_any = False
        for rel in ("scripts/cmux-tui-client-pin.txt", "cmux-tui/Cargo.lock"):
            fp = repo / rel
            if fp.is_file():
                h.update(f"{rel}\0{_sha256_file(fp)}\0".encode("utf-8"))
                found_any = True
        tree_dig = _git_subtree_and_dirty_digest(
            repo,
            tree_path="cmux-tui",
            status_paths=("cmux-tui", "scripts/cmux-tui-client-pin.txt"),
        )
        if tree_dig:
            h.update(f"tree:{tree_dig}\0".encode("utf-8"))
            found_any = True
        if not found_any:
            return None, "missing_acpmux_pin_or_lockfile"
        archs_opt = (e.get("CMUX_NEXT_ACPMUX_ARCHS") or "").strip()
        profile_opt = (e.get("CMUX_NEXT_ACPMUX_PROFILE") or "").strip()
        if archs_opt:
            h.update(f"archs:{archs_opt}\0".encode("utf-8"))
        if profile_opt:
            h.update(f"profile:{profile_opt}\0".encode("utf-8"))
        h.update(f"{platform.system()}\0{platform.machine()}".encode("utf-8"))
        return h.hexdigest(), ""

    if artifact == "app-ffi":
        h = hashlib.sha256()
        archs_raw = (e.get("CMUX_APP_FFI_ARCHS") or platform.machine()).replace(",", " ").split()
        archs_norm = ",".join(sorted("arm64" if a in ("arm64", "aarch64") else a for a in archs_raw))
        lto = (e.get("CMUX_APP_FFI_LTO") or "fat").strip()
        features = (e.get("CMUX_APP_FFI_FEATURES") or "").strip()
        deploy_target = (e.get("MACOSX_DEPLOYMENT_TARGET") or "14.0").strip()
        h.update(
            f"app-ffi\0os={platform.system()}\0archs={archs_norm}\0lto={lto}\0"
            f"features={features}\0deploy={deploy_target}\0".encode("utf-8")
        )
        found_any = False
        for rel in (
            "scripts/cmux-next/build-app-ffi.sh",
            "cmux-tui/Cargo.lock",
            "cmux-tui/Cargo.toml",
            "cmux-tui/rust-toolchain.toml",
            "cmux-tui/crates/cmux-app-ffi/Cargo.toml",
        ):
            fp = repo / rel
            if fp.is_file():
                h.update(f"file:{rel}\0{_sha256_file(fp)}\0".encode("utf-8"))
                found_any = True
        tree_dig = _git_subtree_and_dirty_digest(
            repo,
            tree_path="cmux-tui/crates",
            status_paths=(
                "cmux-tui/crates",
                "cmux-tui/Cargo.toml",
                "cmux-tui/Cargo.lock",
                "cmux-tui/rust-toolchain.toml",
                "scripts/cmux-next/build-app-ffi.sh",
            ),
        )
        if tree_dig:
            h.update(f"tree:{tree_dig}\0".encode("utf-8"))
            found_any = True
        else:
            src_fallback = repo / "cmux-tui" / "crates" / "cmux-app-ffi" / "src"
            if src_fallback.is_dir():
                h.update(f"fallback_src:{_tree_sha256(src_fallback)}\0".encode("utf-8"))
                found_any = True
        if not found_any:
            return None, "missing_app_ffi_inputs"
        return h.hexdigest(), ""

    if artifact == "cmux-tui":
        h = hashlib.sha256()
        found_any = False
        for rel in (
            "scripts/cmux-next/cmux-tui.pin",
            "scripts/cmux-tui-client-pin.txt",
            "cmux-tui/Cargo.lock",
            "cmux-tui/Cargo.toml",
            "cmux-tui/rust-toolchain.toml",
        ):
            fp = repo / rel
            if fp.is_file():
                h.update(f"file:{rel}\0{_sha256_file(fp)}\0".encode("utf-8"))
                found_any = True
        tree_dig = _git_subtree_and_dirty_digest(
            repo,
            tree_path="cmux-tui",
            status_paths=("cmux-tui", "scripts/cmux-next/cmux-tui.pin", "scripts/cmux-tui-client-pin.txt"),
        )
        if tree_dig:
            h.update(f"tree:{tree_dig}\0".encode("utf-8"))
            found_any = True
        if not found_any:
            return None, "missing_cmux_tui_inputs"
        h.update(f"{platform.system()}\0{platform.machine()}".encode("utf-8"))
        return h.hexdigest(), ""

    if artifact == "screen-sharing-helper":
        helper_sh = repo / "scripts" / "cmux-next" / "build-screen-sharing-helper.sh"
        archs_opt = (e.get("CMUX_NEXT_SCREEN_HELPER_ARCHS") or platform.machine()).replace(",", " ").split()
        arch_key = "-".join("arm64" if a in ("arm64", "aarch64") else a for a in archs_opt)
        if helper_sh.is_file():
            try:
                p = subprocess.run(
                    ["bash", str(helper_sh), "--print-key"],
                    cwd=str(repo),
                    capture_output=True,
                    text=True,
                    timeout=20,
                    check=False,
                )
                if p.returncode == 0 and p.stdout.strip():
                    return f"{p.stdout.strip()}-{arch_key}", ""
            except (OSError, subprocess.SubprocessError):
                pass
        tree_dig = _git_subtree_and_dirty_digest(
            repo,
            tree_path="cmux-tui/crates/cmux-rd-host",
            status_paths=("cmux-tui/crates/cmux-rd-host", "scripts/cmux-next/build-screen-sharing-helper.sh"),
        )
        if tree_dig:
            return f"{tree_dig}-{arch_key}", ""
        return None, "missing_screen_sharing_helper_inputs"

    if artifact == "optchat-chief":
        h = hashlib.sha256()
        found_any = False
        for rel in (
            "Native/OptChat/optchat-chief/Cargo.lock",
            "Native/OptChat/optchat-chief/Cargo.toml",
            "scripts/cmux-next/build-optchat-chief.sh",
        ):
            fp = repo / rel
            if fp.is_file():
                h.update(f"file:{rel}\0{_sha256_file(fp)}\0".encode("utf-8"))
                found_any = True
        tree_dig = _git_subtree_and_dirty_digest(
            repo,
            tree_path="Native/OptChat/optchat-chief",
            status_paths=("Native/OptChat/optchat-chief", "scripts/cmux-next/build-optchat-chief.sh"),
        )
        if tree_dig:
            h.update(f"tree:{tree_dig}\0".encode("utf-8"))
            found_any = True
        if not found_any:
            return None, "missing_optchat_chief_inputs"
        archs_opt = (e.get("CMUX_NEXT_OPTCHAT_CHIEF_ARCHS") or platform.machine()).strip()
        h.update(f"{platform.system()}\0{archs_opt}".encode("utf-8"))
        return h.hexdigest(), ""

    return None, f"unknown_artifact:{artifact}"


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


def ac_get_receipt(sock_path: str, artifact: str, digest: str, source_key: str, art_key: str) -> dict | None:
    if not sock_path or not _HEX64_RE.match(digest):
        return None
    spec = ARTIFACT_SPECS[artifact]
    conn = _PrismUnixConn(sock_path, timeout=PRISM_IO_TIMEOUT_S)
    try:
        conn.request("GET", f"/v1/ac/{spec['scope']}/{digest}")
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
    if data.get("schema") != spec["schema"]:
        return None
    if data.get("source_key") != source_key or data.get("artifact_key") != art_key:
        return None
    if not _HEX64_RE.match(str(data.get("manifest_hash") or "")):
        return None
    if not _HEX64_RE.match(str(data.get("content_digest") or "")):
        return None
    return data


def ac_put_receipt(sock_path: str, artifact: str, digest: str, receipt: dict) -> bool:
    if not sock_path or not _HEX64_RE.match(digest):
        return False
    spec = ARTIFACT_SPECS[artifact]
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
            f"/v1/ac/{spec['scope']}/{digest}",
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
    for _, _, fnames in os.walk(path):
        if fnames:
            return True
    return False


def _stage_in_tree_web_bundles(repo: Path, staging: Path) -> bool:
    inspector = repo / WEB_BUNDLE_INSPECTOR
    if not inspector.is_file():
        return False
    for rel in WEB_BUNDLE_DIRS:
        src = repo / rel
        if not _dir_has_files(src):
            return False
        dst = staging / rel
        dst.parent.mkdir(parents=True, exist_ok=True)
        shutil.copytree(src, dst, symlinks=True)
        gen_md = dst / "GENERATED.md"
        if gen_md.exists():
            gen_md.unlink()
    dst_insp = staging / WEB_BUNDLE_INSPECTOR
    dst_insp.parent.mkdir(parents=True, exist_ok=True)
    shutil.copy2(inspector, dst_insp)
    return True


def publish_artifact(
    *,
    artifact: str,
    repo: Path,
    src_dir: Path | None = None,
    explicit_key: str | None = None,
    store_dir: str | None = None,
    env: Mapping[str, str] | None = None,
) -> dict:
    t0 = time.monotonic()
    res: dict = {"artifact": artifact, "stored": False, "ac_written": False, "reason": ""}
    if is_disabled(env):
        res["reason"] = "disabled"
        return res
    bin_path = resolve_prism_artifact_bin(env)
    if not bin_path:
        res["reason"] = "no_prism_artifact"
        return res

    source_key = explicit_key
    if not source_key:
        source_key, err = compute_source_key(artifact, repo, env)
        if not source_key:
            res["reason"] = err
            return res

    art_key = artifact_key_for(artifact, source_key)
    digest = ac_digest_for(artifact, source_key)
    res.update({"source_key": source_key, "artifact_key": art_key, "ac_digest": digest})

    resolved_store = resolve_artifact_store(explicit_store=store_dir, env=env)
    try:
        os.makedirs(resolved_store, exist_ok=True)
    except OSError as exc:
        res["reason"] = f"store_mkdir_failed:{exc}"
        return res

    tmp_stage: Path | None = None
    target_dir = src_dir
    try:
        if target_dir is None:
            if artifact == "web-bundles":
                tmp_stage = Path(tempfile.mkdtemp(prefix="cmux-prism-stage-wb-"))
                if not _stage_in_tree_web_bundles(repo, tmp_stage):
                    res["reason"] = "in_tree_web_bundles_missing"
                    return res
                target_dir = tmp_stage
            elif artifact == "ghosttykit":
                target_dir = repo / "ghostty" / "macos" / "GhosttyKit.xcframework"
            elif artifact == "acpmux":
                target_dir = repo / ".build" / "hydrated" / "acpmux"
            elif artifact == "app-ffi":
                e = os.environ if env is None else env
                out_env = (e.get("CMUX_APP_FFI_OUT") or "").strip()
                target_dir = Path(out_env) if out_env else (repo / "cmux-tui" / "target" / "cmux-app-ffi")
            elif artifact == "cmux-tui":
                target_dir = repo / ".build" / "hydrated" / "cmux-tui"
            elif artifact == "screen-sharing-helper":
                target_dir = repo / ".build" / "hydrated" / "screen-sharing-helper"
            elif artifact == "optchat-chief":
                target_dir = repo / ".build" / "hydrated" / "optchat-chief"
        if artifact == "app-ffi" and target_dir is not None:
            stage_parent = str(target_dir.parent) if target_dir.parent.is_dir() and os.access(target_dir.parent, os.W_OK) else None
            tmp_stage = Path(tempfile.mkdtemp(prefix=".cmux-prism-stage-app-ffi-", dir=stage_parent))
            if not _stage_app_ffi_outputs(target_dir, tmp_stage):
                res["reason"] = "invalid_or_missing_app_ffi_outputs"
                return res
            target_dir = tmp_stage
        if target_dir is None or not _dir_has_files(target_dir):
            res["reason"] = "empty_or_missing_src"
            return res
        tree_sha = _tree_sha256(target_dir)

        gen_id = f"{int(time.time())}-{os.getpid()}-{secrets.token_hex(4)}"
        rc, data, stderr = _run_prism_artifact(
            bin_path,
            [
                "store",
                "--store",
                resolved_store,
                "--target",
                str(target_dir),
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
        files = int(data.get("files") or 0)
        logical_bytes = int(data.get("logical_bytes") or 0)
        if not _HEX64_RE.match(manifest_hash) or not _HEX64_RE.match(content_digest) or files <= 0:
            res["reason"] = "invalid_store_metadata"
            return res

        res.update(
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
                "schema": ARTIFACT_SPECS[artifact]["schema"],
                "source_key": source_key,
                "tree_sha256": tree_sha,
            }
            res["ac_written"] = ac_put_receipt(sock_path, artifact, digest, receipt)
        res["elapsed_ms"] = round((time.monotonic() - t0) * 1000.0, 2)
        return res
    finally:
        if tmp_stage is not None:
            shutil.rmtree(tmp_stage, ignore_errors=True)


def _probe_artifact(
    *,
    artifact: str,
    repo: Path,
    explicit_key: str | None = None,
    store_dir: str | None = None,
    env: Mapping[str, str] | None = None,
) -> dict:
    source_key = explicit_key
    err = ""
    if not source_key:
        source_key, err = compute_source_key(artifact, repo, env)

    bin_path = resolve_prism_artifact_bin(env)
    sock_path = resolve_prismd_socket(env)
    resolved_store = resolve_artifact_store(explicit_store=store_dir, env=env)
    out: dict = {
        "artifact": artifact,
        "disabled": is_disabled(env),
        "prism_artifact_bin": bin_path,
        "prismd_socket": sock_path,
        "store": resolved_store,
        "source_key": source_key or "",
        "ac_hit": False,
        "cas_hit": False,
        "source": "miss",
        "reason": err,
    }
    if not source_key or out["disabled"]:
        if out["disabled"]:
            out["reason"] = "disabled"
        return out

    art_key = artifact_key_for(artifact, source_key)
    digest = ac_digest_for(artifact, source_key)
    out["artifact_key"] = art_key
    out["ac_digest"] = digest
    if not bin_path:
        out["reason"] = "no_prism_artifact"
        return out
    if not os.path.isdir(resolved_store):
        out["reason"] = "store_missing"
        return out

    receipt = ac_get_receipt(sock_path, artifact, digest, source_key, art_key) if sock_path else None
    out["ac_hit"] = receipt is not None
    expected_digest = str(receipt["content_digest"]) if receipt else ""
    receipt_tree_sha = ""
    if receipt and isinstance(receipt.get("tree_sha256"), str) and _HEX64_RE.match(receipt["tree_sha256"]):
        receipt_tree_sha = receipt["tree_sha256"]

    if receipt:
        manifest_hash = str(receipt["manifest_hash"])
        rc, cand, _ = _run_prism_artifact(
            bin_path,
            ["has", "--store", resolved_store, "--manifest", manifest_hash, "--check-blobs"],
        )
        if rc == 0 and cand and cand.get("present") is True:
            if str(cand.get("content_digest") or "") == expected_digest:
                out.update(
                    {
                        "cas_hit": True,
                        "source": "prismd_ac+cas",
                        "selector": ["--manifest", manifest_hash],
                        "manifest_hash": manifest_hash,
                        "content_digest": expected_digest,
                        "tree_sha256": receipt_tree_sha,
                        "files": int(cand.get("files") or 0),
                        "logical_bytes": int(cand.get("logical_bytes") or 0),
                    }
                )
                return out
            out["reason"] = "ac_digest_mismatch"
            return out

    rc, cand, _ = _run_prism_artifact(
        bin_path,
        ["has", "--store", resolved_store, "--key", art_key, "--check-blobs"],
    )
    if rc != 0 or not cand or cand.get("present") is not True:
        out["reason"] = "cas_miss"
        return out
    cand_digest = str(cand.get("content_digest") or "")
    if expected_digest and cand_digest != expected_digest:
        out["reason"] = "ac_digest_mismatch"
        return out
    out.update(
        {
            "cas_hit": True,
            "source": "prismd_verified+cas_key" if expected_digest else "cas_key",
            "selector": ["--key", art_key],
            "manifest_hash": str(cand.get("manifest_hash") or ""),
            "content_digest": cand_digest,
            "tree_sha256": receipt_tree_sha,
            "files": int(cand.get("files") or 0),
            "logical_bytes": int(cand.get("logical_bytes") or 0),
        }
    )
    return out


def hydrate_artifact(
    *,
    artifact: str,
    repo: Path,
    dest_dir: Path | None = None,
    explicit_key: str | None = None,
    store_dir: str | None = None,
    dry_run: bool = False,
    env: Mapping[str, str] | None = None,
) -> dict:
    t0 = time.monotonic()
    probe = _probe_artifact(
        artifact=artifact,
        repo=repo,
        explicit_key=explicit_key,
        store_dir=store_dir,
        env=env,
    )
    res = {k: v for k, v in probe.items() if k != "selector"}
    res["hydrated"] = False
    if not probe.get("cas_hit"):
        res["elapsed_ms"] = round((time.monotonic() - t0) * 1000.0, 2)
        return res
    if dry_run:
        res["dry_run"] = True
        res["elapsed_ms"] = round((time.monotonic() - t0) * 1000.0, 2)
        return res

    bin_path = str(probe["prism_artifact_bin"])
    resolved_store = str(probe["store"])
    selector = list(probe["selector"])

    # Determine materialization strategy: explicit --dest or default in-repo destination.
    target_dest = dest_dir
    install_via_build_from = False
    if target_dest is None:
        if artifact == "web-bundles":
            install_via_build_from = True
        elif artifact == "ghosttykit":
            target_dest = repo / "ghostty" / "macos" / "GhosttyKit.xcframework"
        elif artifact == "acpmux":
            target_dest = repo / ".build" / "hydrated" / "acpmux"
        elif artifact == "app-ffi":
            e = os.environ if env is None else env
            out_env = (e.get("CMUX_APP_FFI_OUT") or "").strip()
            target_dest = Path(out_env) if out_env else (repo / "cmux-tui" / "target" / "cmux-app-ffi")
        elif artifact == "cmux-tui":
            target_dest = repo / ".build" / "hydrated" / "cmux-tui"
        elif artifact == "screen-sharing-helper":
            target_dest = repo / ".build" / "hydrated" / "screen-sharing-helper"
        elif artifact == "optchat-chief":
            target_dest = repo / ".build" / "hydrated" / "optchat-chief"

    # Buck2 zero-copy output-digest early cutoff: if target_dest already matches
    # the verified AC receipt's tree_sha256, preserve every inode & mtime!
    expected_tree_sha = str(probe.get("tree_sha256") or "")
    if not install_via_build_from and target_dest is not None and expected_tree_sha and target_dest.is_dir():
        try:
            if _tree_sha256(target_dest) == expected_tree_sha:
                res.update(
                    {
                        "hydrated": True,
                        "early_cutoff": True,
                        "installed_to": str(target_dest),
                        "bytes_restored": 0,
                        "cloned_files": 0,
                        "reused_files": int(probe.get("files") or 0),
                        "elapsed_ms": round((time.monotonic() - t0) * 1000.0, 2),
                    }
                )
                return res
        except OSError:
            pass

    tmp_parent = str(target_dest.parent) if target_dest is not None else tempfile.gettempdir()
    os.makedirs(tmp_parent, exist_ok=True)
    tmp_dir = Path(tempfile.mkdtemp(prefix=f".cmux-hydrate-{artifact}-", dir=tmp_parent))
    try:
        rc, mat_data, stderr = _run_prism_artifact(
            bin_path,
            ["materialize", "--store", resolved_store, *selector, "--dest", str(tmp_dir)],
        )
        if rc != 0 or not mat_data or int(mat_data.get("files") or 0) <= 0 or not _dir_has_files(tmp_dir):
            res["reason"] = f"materialize_failed:{stderr or rc}"
            return res

        if artifact == "ghosttykit" and not (tmp_dir / "Info.plist").is_file():
            res["reason"] = "invalid_ghosttykit_bundle"
            return res
        if artifact == "app-ffi" and not (
            (tmp_dir / "CCmuxAppFFI.xcframework" / "Info.plist").is_file()
            and (tmp_dir / "macos" / "libcmux_app_ffi.a").is_file()
            and (tmp_dir / "macos" / "libcmux_app_ffi.dylib").is_file()
        ):
            res["reason"] = "invalid_app_ffi_bundle"
            return res
        if expected_tree_sha and _tree_sha256(tmp_dir) != expected_tree_sha:
            res["reason"] = "tree_sha256_mismatch"
            return res
        for art_name, bin_name in (
            ("acpmux", "acpmux"),
            ("screen-sharing-helper", "cmux-screen-sharing"),
            ("optchat-chief", "optchat-chief"),
        ):
            if artifact == art_name:
                bin_fp = tmp_dir / bin_name
                if bin_fp.is_file() and not bin_fp.is_symlink():
                    try:
                        st_mode = bin_fp.stat().st_mode
                        if not (st_mode & stat.S_IXUSR):
                            os.chmod(bin_fp, st_mode | 0o755)
                    except OSError:
                        pass

        if install_via_build_from:
            builder = repo / "scripts" / "cmux-next" / "build-web-bundles.sh"
            if not builder.is_file():
                res["reason"] = "missing_build_web_bundles_sh"
                return res
            p = subprocess.run(
                ["sh", str(builder), "--from", str(tmp_dir)],
                cwd=str(repo),
                capture_output=True,
                text=True,
                timeout=120,
                check=False,
            )
            if p.returncode != 0:
                res["reason"] = f"install_from_failed:{p.stderr.strip() or p.stdout.strip() or p.returncode}"
                return res
            res["installed_to"] = str(repo)
        else:
            assert target_dest is not None
            if target_dest.exists():
                backup = Path(f"{target_dest}.old.{os.getpid()}.{secrets.token_hex(4)}")
                os.rename(target_dest, backup)
                try:
                    os.rename(tmp_dir, target_dest)
                except BaseException:
                    os.rename(backup, target_dest)
                    raise
                shutil.rmtree(backup, ignore_errors=True)
            else:
                os.rename(tmp_dir, target_dest)
            tmp_dir = None  # moved into place
            res["installed_to"] = str(target_dest)

        res.update(
            {
                "hydrated": True,
                "bytes_restored": int(mat_data.get("bytes_restored") or 0),
                "cloned_files": int(mat_data.get("cloned_files") or 0),
                "reused_files": int(mat_data.get("reused_files") or 0),
                "elapsed_ms": round((time.monotonic() - t0) * 1000.0, 2),
            }
        )
        return res
    finally:
        if tmp_dir is not None and tmp_dir.exists():
            shutil.rmtree(tmp_dir, ignore_errors=True)


def run_ac_run_fail_open(argv: list[str], env: Mapping[str, str] | None = None) -> int:
    """Fail-open wrapper around ``prism-artifact ac-run``.

    Falls back cleanly to executing the command directly whenever ``prism-artifact``
    is unavailable, disabled via Rule #0 / env vars, or fails before running CMD.
    """
    if "--" not in argv:
        print("usage: prism-hydrate-artifacts.py ac-run --scope SCOPE [options] -- CMD [ARGS...]", file=sys.stderr)
        return 2
    sep = argv.index("--")
    ac_opts = argv[:sep]
    cmd = argv[sep + 1 :]
    if not cmd:
        print("error: ac-run requires a command after --", file=sys.stderr)
        return 2

    e = os.environ if env is None else env
    bin_path = resolve_prism_artifact_bin(e)
    if not bin_path or is_disabled(e):
        return subprocess.call(cmd, env=dict(e))

    full_args = [bin_path, "ac-run"]
    has_sock_flag = any(a == "--daemon-socket" or a == "--no-daemon" for a in ac_opts)
    has_local_cache = "--local-cache" in ac_opts
    sock_path = resolve_prismd_socket(e)
    if not has_sock_flag:
        if sock_path:
            full_args.extend(["--daemon-socket", sock_path])
        else:
            full_args.append("--no-daemon")
    if not has_local_cache:
        local_ac_dir = os.path.join(resolve_artifact_store(env=e), "ac-run-local")
        try:
            os.makedirs(local_ac_dir, exist_ok=True)
            full_args.extend(["--local-cache", local_ac_dir])
        except OSError:
            pass
    full_args.extend(ac_opts)
    full_args.append("--")
    full_args.extend(cmd)

    try:
        proc = subprocess.run(full_args, env=dict(e), check=False)
    except OSError:
        return subprocess.call(cmd, env=dict(e))

    # If prism-artifact rejected its own daemon/flags without running cmd, fail open
    # only when --json was NOT requested and returncode indicates tool invocation failure (126/127).
    if proc.returncode in (126, 127):
        return subprocess.call(cmd, env=dict(e))
    return proc.returncode


def _resolve_artifact_list(name: str) -> list[str]:
    raw = (name or "all").strip()
    if raw == "all":
        return list(ARTIFACT_SPECS.keys())
    items: list[str] = []
    seen: set[str] = set()
    for part in raw.split(","):
        tok = part.strip()
        if not tok:
            continue
        if tok == "all":
            return list(ARTIFACT_SPECS.keys())
        if tok not in ARTIFACT_SPECS:
            raise ValueError(f"unknown artifact: {tok} (valid: {', '.join(ARTIFACT_SPECS.keys())}, all)")
        if tok not in seen:
            seen.add(tok)
            items.append(tok)
    if not items:
        raise ValueError("empty --artifact list")
    return items


def _run_parallel_ordered(items: list[str], fn, *, jobs: int) -> list[dict]:
    if len(items) <= 1 or jobs <= 1:
        return [fn(item) for item in items]
    max_workers = max(1, min(jobs, len(items)))
    results: list[dict | None] = [None] * len(items)
    with concurrent.futures.ThreadPoolExecutor(max_workers=max_workers) as pool:
        future_map = {pool.submit(fn, item): idx for idx, item in enumerate(items)}
        for fut in concurrent.futures.as_completed(future_map):
            results[future_map[fut]] = fut.result()
    return [r for r in results if r is not None]


def _format_bytes(n: int) -> str:
    if n >= 1024 * 1024:
        return f"{n / (1024 * 1024):.1f} MiB"
    if n >= 1024:
        return f"{n / 1024:.1f} KiB"
    return f"{n} B"


def _summarize_results(results: list[dict], *, mode: str, wall_ms: float) -> dict:
    total = len(results)
    if mode == "status":
        hits = sum(1 for r in results if r.get("cas_hit"))
        ac_hits = sum(1 for r in results if r.get("ac_hit"))
        return {
            "mode": "status",
            "total": total,
            "cas_hits": hits,
            "ac_hits": ac_hits,
            "hit_rate_pct": round((hits / total) * 100.0, 1) if total else 0.0,
            "wall_ms": round(wall_ms, 2),
        }
    hydrated = sum(1 for r in results if r.get("hydrated"))
    early_cutoff = sum(1 for r in results if r.get("early_cutoff"))
    bytes_restored = sum(int(r.get("bytes_restored") or 0) for r in results)
    return {
        "mode": "hydrate",
        "total": total,
        "hydrated": hydrated,
        "early_cutoff": early_cutoff,
        "hit_rate_pct": round((hydrated / total) * 100.0, 1) if total else 0.0,
        "bytes_restored": bytes_restored,
        "wall_ms": round(wall_ms, 2),
    }


def main(argv: list[str] | None = None) -> int:
    raw_argv = list(sys.argv[1:] if argv is None else argv)
    if raw_argv and raw_argv[0] == "ac-run":
        return run_ac_run_fail_open(raw_argv[1:])

    parser = argparse.ArgumentParser(
        description="Fail-open local dev artifact hydration & ac-run wrapper powered by prism-artifact + prismd",
    )
    sub = parser.add_subparsers(dest="cmd", required=True)

    p_status = sub.add_parser("status", help="inspect keys and Prism CAS/AC availability")
    p_status.add_argument("--repo", type=Path, default=Path.cwd())
    p_status.add_argument("--artifact", default="all", help="artifact name, comma-separated list, or 'all'")
    p_status.add_argument("--key", default=None, help="explicit source key (single artifact only)")
    p_status.add_argument("--store", default=None, help="explicit Prism artifact CAS store dir")
    p_status.add_argument("--jobs", type=int, default=len(ARTIFACT_SPECS), help="parallel worker count for multi-artifact probes")
    p_status.add_argument("--json", action="store_true")

    p_hydrate = sub.add_parser("hydrate", help="hydrate warm artifacts from Prism CAS / prismd L1 AC")
    p_hydrate.add_argument("--repo", type=Path, default=Path.cwd())
    p_hydrate.add_argument("--artifact", default="all", help="artifact name, comma-separated list, or 'all'")
    p_hydrate.add_argument("--key", default=None, help="explicit source key (single artifact only)")
    p_hydrate.add_argument("--dest", type=Path, default=None, help="explicit destination directory (single artifact only)")
    p_hydrate.add_argument("--store", default=None, help="explicit Prism artifact CAS store dir")
    p_hydrate.add_argument("--jobs", type=int, default=len(ARTIFACT_SPECS), help="parallel worker count for multi-artifact hydration")
    p_hydrate.add_argument("--dry-run", action="store_true")
    p_hydrate.add_argument("--strict", action="store_true", help="exit 1 if any requested artifact missed")
    p_hydrate.add_argument("--json", action="store_true")

    p_pub = sub.add_parser("publish", help="store an artifact into local Prism CAS + prismd L1 AC")
    p_pub.add_argument("--repo", type=Path, default=Path.cwd())
    p_pub.add_argument("--artifact", choices=tuple(ARTIFACT_SPECS.keys()), required=True)
    p_pub.add_argument("--src", type=Path, default=None, help="source artifact directory (default: in-tree)")
    p_pub.add_argument("--key", default=None, help="explicit source key")
    p_pub.add_argument("--store", default=None, help="explicit Prism artifact CAS store dir")
    p_pub.add_argument("--json", action="store_true")

    sub.add_parser("ac-run", help="fail-open wrapper around prism-artifact ac-run")

    args = parser.parse_args(raw_argv)
    if args.cmd == "status":
        try:
            items = _resolve_artifact_list(args.artifact)
        except ValueError as exc:
            parser.error(str(exc))
        if args.key and len(items) > 1:
            parser.error("--key requires a single --artifact")
        t_wall = time.monotonic()
        results = _run_parallel_ordered(
            items,
            lambda a: {
                k: v
                for k, v in _probe_artifact(
                    artifact=a, repo=args.repo, explicit_key=args.key, store_dir=args.store
                ).items()
                if k != "selector"
            },
            jobs=args.jobs,
        )
        wall_ms = (time.monotonic() - t_wall) * 1000.0
        if args.json:
            print(json.dumps(results if len(results) > 1 else results[0], sort_keys=True))
        else:
            for r in results:
                state = "HIT" if r["cas_hit"] else "MISS"
                print(
                    f"{r['artifact']:12s} {state:4s} source={r['source']:16s} "
                    f"ac={int(bool(r['ac_hit']))} key={r['source_key'][:16] or '-'}"
                    + (f" ({r['reason']})" if r.get("reason") else "")
                )
            if len(results) > 1:
                s = _summarize_results(results, mode="status", wall_ms=wall_ms)
                print(
                    f"Summary: {s['cas_hits']}/{s['total']} warm in Prism CAS ({s['hit_rate_pct']:.0f}%), "
                    f"ac={s['ac_hits']}/{s['total']}, {s['wall_ms']:.1f}ms wall"
                )
        return 0

    if args.cmd == "hydrate":
        try:
            items = _resolve_artifact_list(args.artifact)
        except ValueError as exc:
            parser.error(str(exc))
        if (args.key or args.dest) and len(items) > 1:
            parser.error("--key and --dest require a single --artifact")
        t_wall = time.monotonic()
        results = _run_parallel_ordered(
            items,
            lambda a: hydrate_artifact(
                artifact=a,
                repo=args.repo,
                dest_dir=args.dest,
                explicit_key=args.key,
                store_dir=args.store,
                dry_run=args.dry_run,
            ),
            jobs=args.jobs,
        )
        wall_ms = (time.monotonic() - t_wall) * 1000.0
        if args.json:
            print(json.dumps(results if len(results) > 1 else results[0], sort_keys=True))
        else:
            for r in results:
                if r.get("hydrated"):
                    ec_tag = ", early_cutoff=true" if r.get("early_cutoff") else ""
                    print(
                        f"hydrated {r['artifact']} from Prism CAS ({r['source']}{ec_tag}, "
                        f"files={r.get('files', 0)}, cloned={r.get('cloned_files', 0)}, "
                        f"{r.get('elapsed_ms', 0.0):.1f}ms)"
                    )
                elif r.get("dry_run") and r.get("cas_hit"):
                    print(f"[dry-run] would hydrate {r['artifact']} ({r['source']}, key={r['source_key'][:16]})")
                else:
                    print(f"miss {r['artifact']}: {r.get('reason') or 'not cached'} (fail-open)")
            if len(results) > 1 and not args.dry_run:
                s = _summarize_results(results, mode="hydrate", wall_ms=wall_ms)
                print(
                    f"Summary: {s['hydrated']}/{s['total']} hydrated ({s['hit_rate_pct']:.0f}%), "
                    f"early_cutoff={s['early_cutoff']}, restored={_format_bytes(s['bytes_restored'])}, "
                    f"{s['wall_ms']:.1f}ms wall"
                )
        if args.strict:
            ok = all(r.get("hydrated") or (args.dry_run and r.get("cas_hit")) for r in results)
            return 0 if ok else 1
        return 0

    if args.cmd == "publish":
        res = publish_artifact(
            artifact=args.artifact,
            repo=args.repo,
            src_dir=args.src,
            explicit_key=args.key,
            store_dir=args.store,
        )
        if args.json:
            print(json.dumps(res, sort_keys=True))
        elif res["stored"]:
            ac_note = " + prismd AC" if res.get("ac_written") else ""
            print(
                f"published {args.artifact} to Prism CAS{ac_note} ("
                f"files={res.get('files', 0)}, new={res.get('new_stored_bytes', 0)}B, "
                f"deduped={res.get('deduped_existing_bytes', 0)}B, {res.get('elapsed_ms', 0.0):.1f}ms)"
            )
        else:
            print(f"skipped publishing {args.artifact}: {res.get('reason') or 'unavailable'} (fail-open)")
        return 0

    return 0


if __name__ == "__main__":
    sys.exit(main())
