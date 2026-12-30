#!/usr/bin/env python3
"""Fail-open Prism CAS (prism-artifact) + prismd L1 Action Cache & early cutoff for app_ffi_linux.py.

Accelerates ``scripts/ci/app_ffi_linux.py build`` (building ``libcmux_app_ffi.a`` for
Linux SwiftPM jobs such as ``swift-linux-packages.yml`` and ``swift-linux-targets``):

  1. **Transitive Cargo closure input key**: hashes ``cmux-tui/Cargo.toml``,
     ``cmux-tui/Cargo.lock``, ``cmux-tui/rust-toolchain.toml``, all local path-dep
     crates reachable from ``cmux-tui/crates/cmux-app-ffi/Cargo.toml``, build
     scripts, release profile env vars, toolchain version, OS/arch, and the
     ``NATIVE_LIBS`` allowlist. Commits touching Swift, webviews, docs, CI, or
     unrelated Rust crates hit cross-commit in ~10 ms without invoking Cargo or
     bootstrapping rustup.
  2. **Prism CAS + prismd L1 AC**: stores ``libcmux_app_ffi.a`` + ``metadata.json``
     via ``prism-artifact store`` and publishes a compact receipt to ``prismd``
     (``PUT /v1/ac/ci-app-ffi-linux/<digest>``). On restore, verifies ``content_digest``,
     ``lib_sha256``, ``--check-blobs``, and that recorded ``native_libs`` are a subset
     of the caller's ``NATIVE_LIBS``.
  3. **Buck2-style output-digest early cutoff**: before copying a restored or freshly
     built ``libcmux_app_ffi.a`` into ``<out>/lib/``, compares its SHA-256 against the
     existing file on disk. Identical output bytes preserve the existing file's inode
     and mtime so downstream ``swift build`` / ``llbuild`` skips relinking.

Strict fail-open & Rule #0 invariants:
  - Honors Yield-If-Set on ``PRISM_DAEMON_SOCKET`` and ``PRISM_ARTIFACT_BIN``
    (including empty ``""`` as explicit disable).
  - Honors ``CMUX_PRISMD_DISABLE=1``, ``CMUX_PRISM_DAEMON=0|off|false|no``, and
    ``CMUX_APP_FFI_NO_PRISM_CACHE=1``.
"""
from __future__ import annotations

import argparse
from collections.abc import Iterable, Mapping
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

PRISM_AC_SCOPE = "ci-app-ffi-linux"
PRISM_AC_SCHEMA = "cmux-app-ffi-linux-cas/v1"
PRISM_AC_TTL_S = 604800
PRISM_CONNECT_TIMEOUT_S = 0.5
PRISM_IO_TIMEOUT_S = 2.0
PRISM_CMD_TIMEOUT_S = 60.0
PRISM_MAX_RECEIPT_BYTES = 16384
PRISM_DEFAULT_SOCKET = "/run/cmux-prismd/prismd.sock"
PRISM_DEFAULT_BINS = ("/opt/cmux/prism/prism-artifact",)
_HEX64_RE = re.compile(r"^[0-9a-f]{64}$")
_SKIP_DIRS = frozenset({".git", "target", "__pycache__", ".build", "node_modules"})
_PATH_DEP_RE = re.compile(r"""path\s*=\s*"([^"]+)" """)
_PATH_ATTR_RE = re.compile(r"""\bpath\s*=\s*"([^"]+)" """)
_WORKSPACE_DEP_REF_RE = re.compile(r"""^([A-Za-z0-9_-]+)\s*=\s*\{[^}\n]*\bworkspace\s*=\s*true""", re.M)
_WORKSPACE_DEP_DOT_RE = re.compile(r"""^([A-Za-z0-9_-]+)\.workspace\s*=\s*true""", re.M)
_INLINE_PATH_RE = re.compile(r"""\bpath\s*=\s*"([^"]+)" """)
_GENERIC_PATH_RE = re.compile(r"""\bpath\s*=\s*"([^"]+)"(?:\s*[,}\n]|$)""")
_SEMANTIC_ENV_PREFIXES = ("CARGO_PROFILE_RELEASE_",)
_SEMANTIC_ENV_KEYS = ("RUSTFLAGS", "CARGO_ENCODED_RUSTFLAGS", "CC", "CXX", "CFLAGS", "CXXFLAGS")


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
    if (e.get("CMUX_APP_FFI_NO_PRISM_CACHE") or "").strip().lower() in ("1", "true", "yes", "on"):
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
    """Resolve a live local prismd AF_UNIX socket, honoring Rule #0 (Yield-If-Set)."""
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
    """Resolve prism-artifact binary, honoring Rule #0 on PRISM_ARTIFACT_BIN."""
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
    cache_dir: str | None = None,
    env: Mapping[str, str] | None = None,
) -> str:
    if explicit_store:
        return explicit_store
    e = os.environ if env is None else env
    for var in ("CMUX_APP_FFI_PRISM_STORE", "PRISM_ARTIFACT_STORE"):
        val = (e.get(var) or "").strip()
        if val:
            return val
    ci_cache = (e.get("CMUX_CI_CACHE_DIR") or "").strip()
    if ci_cache:
        return os.path.join(ci_cache, "prism-artifacts")
    if cache_dir:
        return os.path.join(cache_dir, "prism-artifacts")
    real_home = _real_home(e)
    if real_home:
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


def _parse_workspace_path_deps(workspace_root: Path) -> dict[str, Path]:
    """Extract local path dependencies declared under [workspace.dependencies]."""
    cargo_toml = workspace_root / "Cargo.toml"
    if not cargo_toml.is_file():
        return {}
    text = cargo_toml.read_text(encoding="utf-8", errors="replace")
    deps: dict[str, Path] = {}
    in_ws_deps = False
    for raw in text.splitlines():
        line = raw.split("#", 1)[0].strip()
        if not line:
            continue
        if line.startswith("["):
            in_ws_deps = line == "[workspace.dependencies]"
            continue
        if not in_ws_deps:
            continue
        m_name = re.match(r"^([A-Za-z0-9_-]+)\s*=", line)
        m_path = _GENERIC_PATH_RE.search(line)
        if m_name and m_path:
            deps[m_name.group(1)] = (workspace_root / m_path.group(1)).resolve()
    return deps


def _crate_local_dep_dirs(crate_dir: Path, ws_deps: Mapping[str, Path]) -> list[Path]:
    """Find local path dependencies (direct or workspace-inherited) of one crate."""
    cargo_toml = crate_dir / "Cargo.toml"
    if not cargo_toml.is_file():
        return []
    text = cargo_toml.read_text(encoding="utf-8", errors="replace")
    found: list[Path] = []
    section = ""
    for raw in text.splitlines():
        line = raw.split("#", 1)[0].strip()
        if not line:
            continue
        if line.startswith("["):
            section = line.strip("[]").strip()
            continue
        # Only follow normal/build/target deps, skip [dev-dependencies] (not built by `cargo rustc --lib`).
        if "dev-dependencies" in section:
            continue
        if "dependencies" not in section:
            continue
        m_path = _GENERIC_PATH_RE.search(line)
        if m_path:
            cand = (crate_dir / m_path.group(1)).resolve()
            if (cand / "Cargo.toml").is_file():
                found.append(cand)
        for rx in (_WORKSPACE_DEP_REF_RE, _WORKSPACE_DEP_DOT_RE):
            m_ws = rx.match(line)
            if m_ws and m_ws.group(1) in ws_deps:
                cand = ws_deps[m_ws.group(1)]
                if (cand / "Cargo.toml").is_file():
                    found.append(cand)
    return found


def discover_crate_closure(workspace_root: Path, entry_crate: Path) -> list[Path]:
    """Return sorted list of crate directories in the transitive local-dep closure."""
    ws_deps = _parse_workspace_path_deps(workspace_root)
    visited: set[Path] = set()
    queue: list[Path] = [entry_crate.resolve()]
    while queue:
        cur = queue.pop()
        if cur in visited or not (cur / "Cargo.toml").is_file():
            continue
        visited.add(cur)
        for dep in _crate_local_dep_dirs(cur, ws_deps):
            if dep not in visited:
                queue.append(dep)
    return sorted(visited)


def _rustc_version_string(env: Mapping[str, str]) -> str:
    cargo_bin = env.get("CARGO") or shutil.which("cargo", path=env.get("PATH"))
    rustc_bin = None
    if cargo_bin:
        cand = Path(cargo_bin).with_name("rustc")
        if cand.is_file() and os.access(cand, os.X_OK):
            rustc_bin = str(cand)
    if not rustc_bin:
        rustc_bin = shutil.which("rustc", path=env.get("PATH"))
    if not rustc_bin:
        return "unbootstrapped"
    try:
        proc = subprocess.run([rustc_bin, "--version"], env=dict(env), capture_output=True, text=True, timeout=5, check=False)
        if proc.returncode == 0 and proc.stdout.strip():
            return proc.stdout.strip()
    except (OSError, subprocess.SubprocessError):
        pass
    return "unknown"


def _hash_tree_files(h: "hashlib._Hash", root: Path, base: Path) -> bool:
    """Hash all regular files and symlinks under ``base`` deterministically."""
    if not base.is_dir():
        return False
    for cur, dirs, files in os.walk(base):
        dirs[:] = sorted(d for d in dirs if d not in _SKIP_DIRS)
        cur_path = Path(cur)
        for fname in sorted(files):
            fp = cur_path / fname
            try:
                rel = fp.relative_to(root).as_posix()
            except ValueError:
                rel = fp.as_posix()
            try:
                lst = fp.lstat()
            except OSError:
                return False
            if stat.S_ISLNK(lst.st_mode):
                target = os.readlink(fp)
                h.update(f"link:{rel}\0{target}\0".encode("utf-8"))
            elif stat.S_ISREG(lst.st_mode):
                digest = sha256_file(fp)
                h.update(f"file:{rel}\0{lst.st_size}\0{digest}\0".encode("utf-8"))
    return True


def compute_input_key(
    *,
    repo_root: Path,
    crate_dir: Path,
    native_libs: Iterable[str],
    env: Mapping[str, str] | None = None,
    rustc_version: str | None = None,
) -> str | None:
    """Compute a strictly sound Merkle input key for ``app_ffi_linux.py build``."""
    e = os.environ if env is None else env
    workspace_root = repo_root / "cmux-tui"
    if not (crate_dir / "Cargo.toml").is_file() or not (workspace_root / "Cargo.lock").is_file():
        return None

    h = hashlib.sha256()
    h.update(f"schema:{PRISM_AC_SCHEMA}\0".encode("utf-8"))
    h.update(f"os:{platform.system()}\0arch:{platform.machine()}\0".encode("utf-8"))
    h.update(f"native_libs:{','.join(sorted(set(native_libs)))}\0".encode("utf-8"))
    rv = rustc_version if rustc_version is not None else _rustc_version_string(e)
    h.update(f"rustc:{rv}\0".encode("utf-8"))

    # Semantic compiler/profile environment variables
    sem_env: dict[str, str] = {}
    for k in sorted(e.keys()):
        if k in _SEMANTIC_ENV_KEYS or any(k.startswith(p) for p in _SEMANTIC_ENV_PREFIXES):
            sem_env[k] = e[k]
    h.update(f"env:{json.dumps(sem_env, sort_keys=True, separators=(',', ':'))}\0".encode("utf-8"))

    # Workspace & script files
    fixed_files = (
        "cmux-tui/Cargo.toml",
        "cmux-tui/Cargo.lock",
        "cmux-tui/rust-toolchain.toml",
        "scripts/cmux-next/build-app-ffi.sh",
        "scripts/ci/app_ffi_linux.py",
        "scripts/ci/app_ffi_prism_cache.py",
    )
    for rel in fixed_files:
        fp = repo_root / rel
        if fp.is_file():
            h.update(f"fixed:{rel}\0{sha256_file(fp)}\0".encode("utf-8"))
        else:
            h.update(f"fixed:{rel}\0absent\0".encode("utf-8"))

    # Transitive crate closure
    closure = discover_crate_closure(workspace_root, crate_dir)
    if not closure:
        return None
    for cdir in closure:
        try:
            crel = cdir.relative_to(repo_root).as_posix()
        except ValueError:
            crel = cdir.as_posix()
        h.update(f"crate:{crel}\0".encode("utf-8"))
        if not _hash_tree_files(h, repo_root, cdir):
            return None

    return h.hexdigest()


def artifact_key_for_input(input_key: str) -> str:
    return f"app-ffi-linux-{input_key[:32]}"


def ac_digest_for_input(input_key: str) -> str:
    return hashlib.sha256(f"{PRISM_AC_SCHEMA}\0{input_key}".encode("utf-8")).hexdigest()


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


def ac_get_receipt(sock_path: str, digest: str, input_key: str, art_key: str) -> dict | None:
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
    if data.get("input_key") != input_key or data.get("artifact_key") != art_key:
        return None
    for field in ("manifest_hash", "content_digest", "lib_sha256"):
        if not _HEX64_RE.match(str(data.get(field) or "")):
            return None
    if not isinstance(data.get("native_libs"), list):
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


def install_lib_with_early_cutoff(src_lib: Path, lib_dir: Path, lib_name: str = "libcmux_app_ffi.a") -> dict:
    """Install ``src_lib`` into ``lib_dir / lib_name`` preserving mtime on identical bytes.

    Buck2-style output-digest early cutoff: if the destination library already exists
    with identical SHA-256 bytes, we do NOT rewrite it, preserving its inode and mtime
    so downstream ``swift build`` / ``llbuild`` skips unnecessary relinking.
    """
    lib_dir.mkdir(parents=True, exist_ok=True)
    dest = lib_dir / lib_name
    digest_file = lib_dir / ".app-ffi-output.digest"
    new_sha = sha256_file(src_lib)

    if dest.is_file() and not dest.is_symlink():
        try:
            if sha256_file(dest) == new_sha:
                if not digest_file.is_file() or digest_file.read_text(encoding="utf-8").strip() != new_sha:
                    digest_file.write_text(new_sha + "\n", encoding="utf-8")
                return {"installed": True, "early_cutoff": True, "output_digest": new_sha, "dest": str(dest)}
        except OSError:
            pass

    tmp_dest = lib_dir / f".{lib_name}.tmp.{os.getpid()}.{secrets.token_hex(4)}"
    try:
        shutil.copy2(src_lib, tmp_dest)
        os.replace(tmp_dest, dest)
    except BaseException:
        tmp_dest.unlink(missing_ok=True)
        raise
    digest_file.write_text(new_sha + "\n", encoding="utf-8")
    return {"installed": True, "early_cutoff": False, "output_digest": new_sha, "dest": str(dest)}


def store_app_ffi(
    *,
    input_key: str,
    built_lib: Path,
    native_libs: Iterable[str],
    store_dir: str | None = None,
    cache_dir: str | None = None,
    env: Mapping[str, str] | None = None,
) -> dict:
    t0 = time.monotonic()
    art_key = artifact_key_for_input(input_key)
    digest = ac_digest_for_input(input_key)
    res: dict = {
        "stored": False,
        "ac_written": False,
        "input_key": input_key,
        "artifact_key": art_key,
        "ac_digest": digest,
        "reason": "",
    }
    if not input_key or is_cache_disabled(env):
        res["reason"] = "disabled"
        return res
    if not built_lib.is_file() or built_lib.stat().st_size <= 0:
        res["reason"] = "missing_lib"
        return res
    bin_path = resolve_prism_artifact_bin(env)
    if not bin_path:
        res["reason"] = "no_prism_artifact"
        return res

    resolved_store = resolve_artifact_store(explicit_store=store_dir, cache_dir=cache_dir, env=env)
    try:
        os.makedirs(resolved_store, exist_ok=True)
    except OSError as exc:
        res["reason"] = f"store_mkdir_failed:{exc}"
        return res

    lib_sha = sha256_file(built_lib)
    norm_libs = sorted(set(native_libs))
    stage = Path(tempfile.mkdtemp(prefix="app-ffi-prism-stage-"))
    try:
        shutil.copy2(built_lib, stage / built_lib.name)
        meta_obj = {
            "schema": PRISM_AC_SCHEMA,
            "input_key": input_key,
            "lib_name": built_lib.name,
            "lib_sha256": lib_sha,
            "native_libs": norm_libs,
        }
        (stage / "metadata.json").write_text(json.dumps(meta_obj, sort_keys=True) + "\n", encoding="utf-8")

        gen_id = f"{int(time.time())}-{os.getpid()}-{secrets.token_hex(4)}"
        rc, data, stderr = _run_prism_artifact(
            bin_path,
            ["store", "--store", resolved_store, "--target", str(stage), "--key", art_key, "--gen", gen_id],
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
                "lib_sha256": lib_sha,
                "files": int(data.get("files") or 0),
                "logical_bytes": int(data.get("logical_bytes") or 0),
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
                "input_key": input_key,
                "lib_name": built_lib.name,
                "lib_sha256": lib_sha,
                "manifest_hash": manifest_hash,
                "native_libs": norm_libs,
                "os": platform.system(),
                "schema": PRISM_AC_SCHEMA,
            }
            res["ac_written"] = ac_put_receipt(sock_path, digest, receipt)

        res["elapsed_ms"] = round((time.monotonic() - t0) * 1000.0, 2)
        return res
    finally:
        shutil.rmtree(stage, ignore_errors=True)


def restore_app_ffi(
    *,
    input_key: str,
    lib_dir: Path,
    allowed_native_libs: Iterable[str],
    lib_name: str = "libcmux_app_ffi.a",
    store_dir: str | None = None,
    cache_dir: str | None = None,
    env: Mapping[str, str] | None = None,
) -> dict:
    t0 = time.monotonic()
    art_key = artifact_key_for_input(input_key)
    digest = ac_digest_for_input(input_key)
    allowed_set = set(allowed_native_libs)
    res: dict = {
        "hit": False,
        "early_cutoff": False,
        "source": "miss",
        "input_key": input_key,
        "artifact_key": art_key,
        "ac_digest": digest,
        "reason": "",
    }
    if not input_key or is_cache_disabled(env):
        res["reason"] = "disabled"
        return res
    bin_path = resolve_prism_artifact_bin(env)
    if not bin_path:
        res["reason"] = "no_prism_artifact"
        return res
    resolved_store = resolve_artifact_store(explicit_store=store_dir, cache_dir=cache_dir, env=env)
    if not os.path.isdir(resolved_store):
        res["reason"] = "store_missing"
        return res

    sock_path = resolve_prismd_socket(env)
    receipt = ac_get_receipt(sock_path, digest, input_key, art_key) if sock_path else None
    if receipt is not None:
        if not set(receipt["native_libs"]).issubset(allowed_set):
            res["reason"] = "native_libs_disallowed"
            return res

    expected_digest = str(receipt["content_digest"]) if receipt else ""
    expected_lib_sha = str(receipt["lib_sha256"]) if receipt else ""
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

    # Zero-copy Buck2-style early cutoff fast path: if prismd AC gave a verified
    # lib_sha256 (with native_libs & CAS blobs already verified above) and dest
    # on disk already holds those exact bytes, skip materializing altogether!
    dest_lib = lib_dir / lib_name
    if expected_lib_sha and dest_lib.is_file() and not dest_lib.is_symlink():
        try:
            if sha256_file(dest_lib) == expected_lib_sha:
                digest_file = lib_dir / ".app-ffi-output.digest"
                if not digest_file.is_file() or digest_file.read_text(encoding="utf-8").strip() != expected_lib_sha:
                    digest_file.write_text(expected_lib_sha + "\n", encoding="utf-8")
                res.update(
                    {
                        "hit": True,
                        "early_cutoff": True,
                        "source": source_kind,
                        "store": resolved_store,
                        "manifest_hash": str((has_data or {}).get("manifest_hash") or ""),
                        "content_digest": str((has_data or {}).get("content_digest") or expected_digest),
                        "output_digest": expected_lib_sha,
                        "bytes_restored": 0,
                        "elapsed_ms": round((time.monotonic() - t0) * 1000.0, 2),
                    }
                )
                return res
        except OSError:
            pass

    tmp_dir = Path(tempfile.mkdtemp(prefix="app-ffi-prism-restore-"))
    try:
        rc, mat_data, stderr = _run_prism_artifact(
            bin_path, ["materialize", "--store", resolved_store, *selector, "--dest", str(tmp_dir)]
        )
        if rc != 0 or not mat_data:
            res["reason"] = f"materialize_failed:{stderr or rc}"
            return res

        meta_path = tmp_dir / "metadata.json"
        lib_path = tmp_dir / lib_name
        if not meta_path.is_file() or not lib_path.is_file():
            res["reason"] = "incomplete_artifact"
            return res
        try:
            meta = json.loads(meta_path.read_text(encoding="utf-8"))
        except (OSError, ValueError):
            res["reason"] = "corrupt_metadata"
            return res
        if meta.get("schema") != PRISM_AC_SCHEMA or meta.get("input_key") != input_key:
            res["reason"] = "metadata_key_mismatch"
            return res
        meta_libs = meta.get("native_libs")
        if not isinstance(meta_libs, list) or not set(meta_libs).issubset(allowed_set):
            res["reason"] = "native_libs_disallowed"
            return res
        actual_sha = sha256_file(lib_path)
        if actual_sha != meta.get("lib_sha256"):
            res["reason"] = "lib_sha_mismatch"
            return res
        if expected_lib_sha and actual_sha != expected_lib_sha:
            res["reason"] = "ac_lib_sha_mismatch"
            return res

        installed = install_lib_with_early_cutoff(lib_path, lib_dir, lib_name=lib_name)
        res.update(
            {
                "hit": True,
                "early_cutoff": installed["early_cutoff"],
                "source": source_kind,
                "store": resolved_store,
                "manifest_hash": str(mat_data.get("manifest_hash") or (has_data or {}).get("manifest_hash") or ""),
                "content_digest": str((has_data or {}).get("content_digest") or expected_digest),
                "output_digest": installed["output_digest"],
                "bytes_restored": int(mat_data.get("bytes_restored") or 0),
                "elapsed_ms": round((time.monotonic() - t0) * 1000.0, 2),
            }
        )
        return res
    finally:
        shutil.rmtree(tmp_dir, ignore_errors=True)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Prism CAS + prismd L1 AC helper for app_ffi_linux.py")
    parser.add_argument("--repo", type=Path, default=Path(__file__).resolve().parents[2])
    parser.add_argument("--json", action="store_true")
    args = parser.parse_args(argv)
    crate = args.repo / "cmux-tui" / "crates" / "cmux-app-ffi"
    key = compute_input_key(repo_root=args.repo, crate_dir=crate, native_libs=("gcc_s", "util", "rt", "pthread", "m", "dl", "c"))
    out = {
        "input_key": key or "",
        "prism_artifact_bin": resolve_prism_artifact_bin(),
        "prismd_socket": resolve_prismd_socket(),
        "store": resolve_artifact_store(),
    }
    if args.json:
        print(json.dumps(out, sort_keys=True))
    else:
        print(f"app-ffi-linux input_key={out['input_key'][:16] or '-'} bin={out['prism_artifact_bin'] or '-'} sock={out['prismd_socket'] or '-'}")
    return 0 if key else 1


if __name__ == "__main__":
    sys.exit(main())
