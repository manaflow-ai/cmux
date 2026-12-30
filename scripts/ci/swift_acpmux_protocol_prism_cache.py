#!/usr/bin/env python3
"""Fail-open cross-commit prismd L1 Action Cache for check-swift-acpmux-protocol.py.

Accelerates ``scripts/ci/check-swift-acpmux-protocol.py`` (``swift-acpmux-protocol.yml``),
which otherwise reads and comment-strips thousands of Swift files under
``Packages/macOS/CmuxNext/Sources`` and runs ``gen-agent-pane-policy-swift.py``.

Soundness & speed:
  - Uses git tree OID for ``HEAD:Packages/macOS/CmuxNext/Sources`` (when clean) +
    SHA-256 of the exact non-Swift inputs (``acpmux-protocol.json``, ``policy.json``,
    ``gen-agent-pane-policy-swift.py``, ``swift-acpmux-protocol-allowlist.txt``,
    ``check-swift-acpmux-protocol.py``, and this cache module) — sub-10ms key
    computation!
  - If ``Packages/macOS/CmuxNext/Sources`` has dirty/untracked files (or outside a git
    repo), hashes the exact dirty paths (or all ``.swift`` files) so dirty trees are
    either soundly keyed or safely bypassed.
  - Never caches failing runs; re-verifies ``input_key`` + ``protocol_sha256`` before PUT.
  - Strictly fail-open and honors Rule #0 (Yield-If-Set on ``PRISM_DAEMON_SOCKET``,
    including ``""``), ``CMUX_PRISMD_DISABLE=1``, ``CMUX_PRISM_DAEMON=0|off|false|no``,
    and ``CMUX_SWIFT_ACPMUX_NO_PRISM_CACHE=1``.
"""
from __future__ import annotations

from collections.abc import Mapping
import hashlib
import http.client
import json
import os
from pathlib import Path
import re
import socket
import stat
import subprocess
import time

try:
    import pwd
except ImportError:  # Windows
    pwd = None

PRISM_AC_SCOPE = "ci-swift-acpmux-protocol"
PRISM_AC_SCHEMA = "cmux-swift-acpmux-protocol-pass/v1"
PRISM_AC_TTL_S = 604800
PRISM_CONNECT_TIMEOUT_S = 0.5
PRISM_IO_TIMEOUT_S = 2.0
PRISM_MAX_RECEIPT_BYTES = 8192
PRISM_DEFAULT_SOCKET = "/run/cmux-prismd/prismd.sock"
_HEX64_RE = re.compile(r"^[0-9a-f]{64}$")

PROTOCOL_REL = "cmux-tui/crates/acpmux/spec/acpmux-protocol.json"
SOURCES_REL = "Packages/macOS/CmuxNext/Sources"
FIXED_INPUTS = (
    PROTOCOL_REL,
    "cmux-tui/crates/cmux-agent-pane-policy/policy.json",
    "scripts/cmux-next/gen-agent-pane-policy-swift.py",
    "scripts/ci/swift-acpmux-protocol-allowlist.txt",
    "scripts/ci/check-swift-acpmux-protocol.py",
    "scripts/ci/swift_acpmux_protocol_prism_cache.py",
)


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
    if (e.get("CMUX_SWIFT_ACPMUX_NO_PRISM_CACHE") or "").strip().lower() in ("1", "true", "yes", "on"):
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


def _git_clean_subtree_oid(root: Path, rel_dir: str) -> str | None:
    """Return HEAD:<rel_dir> tree OID iff root is a git repo and <rel_dir> is completely clean."""
    try:
        p_tree = subprocess.run(
            ["git", "-C", str(root), "rev-parse", "-q", "--verify", f"HEAD:{rel_dir}^{{tree}}"],
            capture_output=True,
            text=True,
            timeout=5,
            check=False,
        )
        if p_tree.returncode != 0:
            return None
        tree_oid = p_tree.stdout.strip()
        if not tree_oid:
            return None
        p_st = subprocess.run(
            ["git", "-C", str(root), "status", "--porcelain", "--untracked-files=normal", "--", rel_dir],
            capture_output=True,
            text=True,
            timeout=5,
            check=False,
        )
        if p_st.returncode != 0 or p_st.stdout.strip():
            return None
        return tree_oid
    except (OSError, subprocess.SubprocessError):
        return None


def _hash_swift_sources_fs(root: Path, sources_dir: Path) -> str | None:
    if not sources_dir.is_dir():
        return None
    h = hashlib.sha256()
    for cur, dirs, files in os.walk(sources_dir):
        dirs.sort()
        cur_p = Path(cur)
        for fname in sorted(files):
            if not fname.endswith(".swift"):
                continue
            fp = cur_p / fname
            try:
                rel = fp.relative_to(root).as_posix()
                lst = fp.lstat()
            except OSError:
                return None
            if stat.S_ISLNK(lst.st_mode):
                h.update(f"link:{rel}\0{os.readlink(fp)}\0".encode("utf-8"))
            elif stat.S_ISREG(lst.st_mode):
                h.update(f"file:{rel}\0{lst.st_size}\0{sha256_file(fp)}\0".encode("utf-8"))
    return h.hexdigest()


def compute_input_key(root: Path) -> tuple[str | None, str | None]:
    """Return ``(input_key, protocol_sha256)`` or ``(None, None)`` if inputs are missing."""
    proto_path = root / PROTOCOL_REL
    sources_dir = root / SOURCES_REL
    if not proto_path.is_file() or not sources_dir.is_dir():
        return None, None

    proto_sha = sha256_file(proto_path)
    h = hashlib.sha256()
    h.update(f"schema:{PRISM_AC_SCHEMA}\0".encode("utf-8"))
    h.update(f"protocol:{proto_sha}\0".encode("utf-8"))

    for rel in FIXED_INPUTS:
        fp = root / rel
        if fp.is_file():
            h.update(f"fixed:{rel}\0{sha256_file(fp)}\0".encode("utf-8"))
        else:
            h.update(f"fixed:{rel}\0absent\0".encode("utf-8"))

    tree_oid = _git_clean_subtree_oid(root, SOURCES_REL)
    if tree_oid:
        h.update(f"sources-git-tree:{tree_oid}\0".encode("utf-8"))
    else:
        fs_digest = _hash_swift_sources_fs(root, sources_dir)
        if not fs_digest:
            return None, None
        h.update(f"sources-fs:{fs_digest}\0".encode("utf-8"))

    return h.hexdigest(), proto_sha


def check_cached_pass(root: Path, *, env: Mapping[str, str] | None = None) -> dict:
    t0 = time.monotonic()
    res: dict = {"hit": False, "input_key": "", "protocol_sha256": "", "socket": "", "reason": ""}
    if is_cache_disabled(env):
        res["reason"] = "disabled"
        return res
    sock_path = resolve_prismd_socket(env)
    if not sock_path:
        res["reason"] = "no_prismd_socket"
        return res
    input_key, proto_sha = compute_input_key(root)
    if not input_key or not proto_sha:
        res["reason"] = "key_unavailable"
        return res

    res.update({"input_key": input_key, "protocol_sha256": proto_sha, "socket": sock_path})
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
        or data.get("protocol_sha256") != proto_sha
    ):
        res["reason"] = "receipt_mismatch"
        return res

    res["hit"] = True
    res["elapsed_ms"] = round((time.monotonic() - t0) * 1000.0, 2)
    return res


def record_pass(
    root: Path,
    *,
    expected_input_key: str,
    expected_protocol_sha: str,
    sock_path: str,
    env: Mapping[str, str] | None = None,
) -> bool:
    if not expected_input_key or not expected_protocol_sha or not sock_path or is_cache_disabled(env):
        return False
    cur_key, cur_proto = compute_input_key(root)
    if cur_key != expected_input_key or cur_proto != expected_protocol_sha:
        return False
    receipt = {
        "input_key": expected_input_key,
        "protocol_sha256": expected_protocol_sha,
        "schema": PRISM_AC_SCHEMA,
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
