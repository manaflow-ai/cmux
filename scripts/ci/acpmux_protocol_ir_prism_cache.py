#!/usr/bin/env python3
"""Fail-open cross-commit prismd L1 Action Cache for acpmux_protocol_ir_gate.py.

Accelerates ``scripts/ci/acpmux_protocol_ir_gate.py`` (``ci/steps.d/acpmux-protocol-ir-landing.toml``),
which otherwise compiles and runs ``cargo run --locked -q -p acpmux --features protocol-ir --bin
acpmux-protocol-ir -- --check`` whenever a change touches a schema-deriving Rust file.

Keying & soundness invariants:
  - Computes a strictly sound Merkle input key over:
      * ``cmux-tui/Cargo.toml``, ``cmux-tui/Cargo.lock``, ``cmux-tui/rust-toolchain.toml``
      * ``cmux-tui/crates/acpmux/spec/acpmux-protocol.json`` (also verified via ``spec_sha256``)
      * Every file in the transitive local path-dependency closure of ``cmux-tui/crates/acpmux/Cargo.toml``
        (excluding ``dev-dependencies``, ``.git``, ``target``, ``__pycache__``)
      * ``scripts/ci/acpmux_protocol_ir_gate.py`` and this cache module
      * Semantic Cargo/Rust env vars (``RUSTFLAGS``, ``CARGO_ENCODED_RUSTFLAGS``, ``CARGO_PROFILE_DEV_*``),
        ``rustc --version``, OS, and architecture.
  - Never caches failed runs (only ``rc == 0``), and re-verifies ``input_key`` + ``spec_sha256``
    before recording to prevent caching a mutated working tree.
  - Strictly fail-open and honors Rule #0 (Yield-If-Set on ``PRISM_DAEMON_SOCKET``, including ``""``),
    ``CMUX_PRISMD_DISABLE=1``, ``CMUX_PRISM_DAEMON=0|off|false|no``, and
    ``CMUX_ACPMUX_IR_NO_PRISM_CACHE=1``.
"""
from __future__ import annotations

from collections.abc import Mapping
import hashlib
import http.client
import json
import os
from pathlib import Path
import platform
import re
import shutil
import socket
import stat
import subprocess
import time

try:
    import pwd
except ImportError:  # Windows
    pwd = None

PRISM_AC_SCOPE = "ci-acpmux-protocol-ir"
PRISM_AC_SCHEMA = "cmux-acpmux-protocol-ir-pass/v1"
PRISM_AC_TTL_S = 604800
PRISM_CONNECT_TIMEOUT_S = 0.5
PRISM_IO_TIMEOUT_S = 2.0
PRISM_MAX_RECEIPT_BYTES = 8192
PRISM_DEFAULT_SOCKET = "/run/cmux-prismd/prismd.sock"
_HEX64_RE = re.compile(r"^[0-9a-f]{64}$")
_SKIP_DIRS = frozenset({".git", "target", "__pycache__", ".build", "node_modules"})
_GENERIC_PATH_RE = re.compile(r"""\bpath\s*=\s*"([^"]+)"(?:\s*[,}\n]|$)""")
_WORKSPACE_DEP_REF_RE = re.compile(r"""^([A-Za-z0-9_-]+)\s*=\s*\{[^}\n]*\bworkspace\s*=\s*true""", re.M)
_WORKSPACE_DEP_DOT_RE = re.compile(r"""^([A-Za-z0-9_-]+)\.workspace\s*=\s*true""", re.M)
_SEMANTIC_ENV_KEYS = ("RUSTFLAGS", "CARGO_ENCODED_RUSTFLAGS")
_SEMANTIC_ENV_PREFIXES = ("CARGO_PROFILE_DEV_",)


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
    if (e.get("CMUX_ACPMUX_IR_NO_PRISM_CACHE") or "").strip().lower() in ("1", "true", "yes", "on"):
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


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as fh:
        for chunk in iter(lambda: fh.read(1048576), b""):
            h.update(chunk)
    return h.hexdigest()


def _parse_workspace_path_deps(workspace_root: Path) -> dict[str, Path]:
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
        if "dev-dependencies" in section or "dependencies" not in section:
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
    rustc_bin = shutil.which("rustc", path=env.get("PATH"))
    if not rustc_bin:
        return "unknown"
    try:
        proc = subprocess.run([rustc_bin, "--version"], env=dict(env), capture_output=True, text=True, timeout=5, check=False)
        if proc.returncode == 0 and proc.stdout.strip():
            return proc.stdout.strip()
    except (OSError, subprocess.SubprocessError):
        pass
    return "unknown"


def _hash_tree_files(h: "hashlib._Hash", root: Path, base: Path) -> bool:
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
                h.update(f"link:{rel}\0{os.readlink(fp)}\0".encode("utf-8"))
            elif stat.S_ISREG(lst.st_mode):
                h.update(f"file:{rel}\0{lst.st_size}\0{sha256_file(fp)}\0".encode("utf-8"))
    return True


def compute_input_key(
    repo_root: Path,
    *,
    env: Mapping[str, str] | None = None,
    rustc_version: str | None = None,
) -> tuple[str | None, str | None]:
    """Return ``(input_key, spec_sha256)`` or ``(None, None)`` if inputs are incomplete."""
    e = os.environ if env is None else env
    workspace_root = repo_root / "cmux-tui"
    acpmux_crate = workspace_root / "crates" / "acpmux"
    spec_file = acpmux_crate / "spec" / "acpmux-protocol.json"
    if not (acpmux_crate / "Cargo.toml").is_file() or not (workspace_root / "Cargo.lock").is_file() or not spec_file.is_file():
        return None, None

    spec_sha = sha256_file(spec_file)
    h = hashlib.sha256()
    h.update(f"schema:{PRISM_AC_SCHEMA}\0".encode("utf-8"))
    h.update(f"os:{platform.system()}\0arch:{platform.machine()}\0".encode("utf-8"))
    rv = rustc_version if rustc_version is not None else _rustc_version_string(e)
    h.update(f"rustc:{rv}\0".encode("utf-8"))
    h.update(f"spec:{spec_sha}\0".encode("utf-8"))

    sem_env = {
        k: e[k]
        for k in sorted(e.keys())
        if k in _SEMANTIC_ENV_KEYS or any(k.startswith(p) for p in _SEMANTIC_ENV_PREFIXES)
    }
    h.update(f"env:{json.dumps(sem_env, sort_keys=True, separators=(',', ':'))}\0".encode("utf-8"))

    for rel in (
        "cmux-tui/Cargo.toml",
        "cmux-tui/Cargo.lock",
        "cmux-tui/rust-toolchain.toml",
        "scripts/ci/acpmux_protocol_ir_gate.py",
        "scripts/ci/acpmux_protocol_ir_prism_cache.py",
    ):
        fp = repo_root / rel
        if fp.is_file():
            h.update(f"fixed:{rel}\0{sha256_file(fp)}\0".encode("utf-8"))
        else:
            h.update(f"fixed:{rel}\0absent\0".encode("utf-8"))

    closure = discover_crate_closure(workspace_root, acpmux_crate)
    if not closure:
        return None, None
    for cdir in closure:
        try:
            crel = cdir.relative_to(repo_root).as_posix()
        except ValueError:
            crel = cdir.as_posix()
        h.update(f"crate:{crel}\0".encode("utf-8"))
        if not _hash_tree_files(h, repo_root, cdir):
            return None, None

    return h.hexdigest(), spec_sha


def check_cached_pass(
    repo_root: Path,
    *,
    env: Mapping[str, str] | None = None,
) -> dict:
    t0 = time.monotonic()
    res: dict = {"hit": False, "input_key": "", "spec_sha256": "", "socket": "", "reason": ""}
    if is_cache_disabled(env):
        res["reason"] = "disabled"
        return res
    sock_path = resolve_prismd_socket(env)
    if not sock_path:
        res["reason"] = "no_prismd_socket"
        return res
    input_key, spec_sha = compute_input_key(repo_root, env=env)
    if not input_key or not spec_sha:
        res["reason"] = "key_unavailable"
        return res

    res.update({"input_key": input_key, "spec_sha256": spec_sha, "socket": sock_path})
    conn = _PrismUnixConn(sock_path, timeout=PRISM_IO_TIMEOUT_S)
    try:
        conn.request("GET", f"/v1/ac/{PRISM_AC_SCOPE}/{input_key}")
        resp = conn.getresponse()
        raw = resp.read(PRISM_MAX_RECEIPT_BYTES + 1)
    except Exception:
        res["reason"] = "prismd_error"
        return res
    finally:
        try:
            conn.close()
        except Exception:
            pass

    if resp.status != 200 or not raw or len(raw) > PRISM_MAX_RECEIPT_BYTES:
        res["reason"] = "miss"
        return res
    try:
        data = json.loads(raw.decode("utf-8"))
    except (UnicodeDecodeError, ValueError):
        res["reason"] = "corrupt_receipt"
        return res
    if not isinstance(data, dict):
        res["reason"] = "corrupt_receipt"
        return res
    if (
        data.get("schema") != PRISM_AC_SCHEMA
        or data.get("status") != "passed"
        or data.get("input_key") != input_key
        or data.get("spec_sha256") != spec_sha
    ):
        res["reason"] = "receipt_mismatch"
        return res

    res["hit"] = True
    res["elapsed_ms"] = round((time.monotonic() - t0) * 1000.0, 2)
    return res


def record_pass(
    repo_root: Path,
    *,
    expected_input_key: str,
    expected_spec_sha: str,
    sock_path: str,
    env: Mapping[str, str] | None = None,
) -> bool:
    if not expected_input_key or not expected_spec_sha or not sock_path or is_cache_disabled(env):
        return False
    cur_key, cur_spec = compute_input_key(repo_root, env=env)
    if cur_key != expected_input_key or cur_spec != expected_spec_sha:
        return False
    receipt = {
        "arch": platform.machine(),
        "input_key": expected_input_key,
        "os": platform.system(),
        "schema": PRISM_AC_SCHEMA,
        "spec_sha256": expected_spec_sha,
        "status": "passed",
    }
    body = json.dumps(receipt, sort_keys=True, separators=(",", ":")).encode("utf-8")
    if len(body) > PRISM_MAX_RECEIPT_BYTES:
        return False
    conn = _PrismUnixConn(sock_path, timeout=PRISM_IO_TIMEOUT_S)
    try:
        conn.request(
            "PUT",
            f"/v1/ac/{PRISM_AC_SCOPE}/{expected_input_key}",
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
