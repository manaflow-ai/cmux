#!/usr/bin/env python3
"""Fail-open O(1) HEAD-tree prismd L1 Action Cache verdict adapter for lint_base_cancel.py.

Accelerates repeated runs of ``scripts/ci/lint_base_cancel.py`` (which parses every
``.github/workflows/*.yml`` file with PyYAML and evaluates every concurrency
``cancel-in-progress`` expression across all base branches):

  - O(1) ``HEAD:<dir>`` fast path: when every target directory is inside a clean
    Git subtree (verified via ``git status --porcelain -- <rel>`` so BOTH modified
    tracked workflows and newly added untracked workflow files invalidate cleanly),
    keys on the sorted ``(rel_path, tree_oid)`` pairs, SHA-256 of
    ``lint_base_cancel.py`` and ``gh_expressions.py``, and ``BASE_BRANCHES``.
  - Dirty trees, individual file arguments, or unborn ``HEAD`` skip caching cleanly.
  - Pass-only caching (``ci-lint-base-cancel`` scope) with exact stderr summary
    replay (``lint_base_cancel: N workflow(s), 0 cancel a running base build``).

Strict fail-open & Rule #0 invariants:
  - Honors Yield-If-Set on ``PRISM_DAEMON_SOCKET`` (including ``""``).
  - Honors ``CMUX_PRISMD_DISABLE=1``, ``CMUX_PRISM_DAEMON=0|off|false|no``, and
    ``CMUX_LINT_BASE_CANCEL_NO_PRISM_CACHE=1``.
"""
from __future__ import annotations

from collections.abc import Mapping, Sequence
import hashlib
import http.client
import json
import os
from pathlib import Path
import re
import socket
import stat
import subprocess

try:
    import pwd
except ImportError:  # Windows
    pwd = None

PRISM_AC_SCOPE = "ci-lint-base-cancel"
PRISM_AC_SCHEMA = "cmux-lint-base-cancel-ac/v1"
PRISM_AC_TTL_S = 604800
PRISM_CONNECT_TIMEOUT_S = 0.5
PRISM_IO_TIMEOUT_S = 2.0
PRISM_MAX_RECEIPT_BYTES = 16384
PRISM_DEFAULT_SOCKET = "/run/cmux-prismd/prismd.sock"
_HEX_OID_RE = re.compile(r"^[0-9a-f]{40,64}$")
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
    if (e.get("CMUX_LINT_BASE_CANCEL_NO_PRISM_CACHE") or "").strip().lower() in (
        "1",
        "true",
        "yes",
        "on",
    ):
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


def _sha256_file(path: Path) -> str:
    if not path.is_file():
        return "absent"
    if hasattr(hashlib, "file_digest"):
        with path.open("rb") as fh:
            return hashlib.file_digest(fh, "sha256").hexdigest()
    h = hashlib.sha256()
    with path.open("rb") as fh:
        for chunk in iter(lambda: fh.read(1048576), b""):
            h.update(chunk)
    return h.hexdigest()


def _clean_dir_tree_oid(target_dir: Path) -> tuple[str, str] | None:
    if not target_dir.is_dir():
        return None
    try:
        resolved = target_dir.resolve()
        top = subprocess.run(
            ["git", "-C", str(resolved), "rev-parse", "--show-toplevel"],
            capture_output=True,
            text=True,
            timeout=5,
            check=False,
        )
        if top.returncode != 0 or not top.stdout.strip():
            return None
        repo_root = Path(top.stdout.strip()).resolve()
        try:
            rel = resolved.relative_to(repo_root).as_posix()
        except ValueError:
            return None
        # Check tracked AND untracked files inside this target dir (lint_base_cancel globs disk).
        status_args = ["git", "-C", str(repo_root), "status", "--porcelain", "--untracked-files=normal"]
        if rel != ".":
            status_args.extend(["--", rel])
        st = subprocess.run(status_args, capture_output=True, text=True, timeout=10, check=False)
        if st.returncode != 0 or st.stdout.strip():
            return None
        rev_spec = "HEAD^{tree}" if rel == "." else f"HEAD:{rel}"
        tr = subprocess.run(
            ["git", "-C", str(repo_root), "rev-parse", "--verify", rev_spec],
            capture_output=True,
            text=True,
            timeout=5,
            check=False,
        )
        if tr.returncode != 0:
            return None
        oid = tr.stdout.strip()
        if not _HEX_OID_RE.match(oid):
            return None
        return rel, oid
    except (OSError, subprocess.SubprocessError):
        return None


def compute_ac_key(
    *,
    targets: Sequence[Path],
    base_branches: Sequence[str],
    script_path: Path,
    gh_expressions_path: Path,
) -> tuple[str, dict] | tuple[None, None]:
    if not targets:
        return None, None
    target_trees: list[list[str]] = []
    for t in targets:
        if not t.is_dir():
            return None, None
        res = _clean_dir_tree_oid(t)
        if res is None:
            return None, None
        target_trees.append([res[0], res[1]])
    target_trees.sort()
    payload = {
        "base_branches": list(base_branches),
        "gh_expressions_sha256": _sha256_file(gh_expressions_path),
        "schema": PRISM_AC_SCHEMA,
        "script_sha256": _sha256_file(script_path),
        "target_trees": target_trees,
    }
    raw = json.dumps(payload, sort_keys=True, separators=(",", ":")).encode("utf-8")
    return hashlib.sha256(raw).hexdigest(), payload


def ac_get_verdict(sock_path: str, digest: str, expected: dict) -> dict | None:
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
        if not isinstance(data, dict) or data.get("verdict") != "pass":
            return None
        for field in ("schema", "base_branches", "script_sha256", "gh_expressions_sha256", "target_trees"):
            if data.get(field) != expected.get(field):
                return None
        if not isinstance(data.get("file_count"), int) or data["file_count"] < 0:
            return None
        return data
    except Exception:
        return None
    finally:
        try:
            conn.close()
        except Exception:
            pass


def ac_put_verdict(sock_path: str, digest: str, meta: dict, file_count: int) -> bool:
    if not sock_path or not _HEX64_RE.match(digest):
        return False
    receipt = {**meta, "verdict": "pass", "file_count": int(file_count)}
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
