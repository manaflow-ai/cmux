#!/usr/bin/env python3
"""Fail-open O(1) subtree-OID prismd L1 Action Cache verdict adapter for workflow runs-on linters.

Shared by ``scripts/ci/check_runs_on_pools.py`` (``ci-runs-on-pools`` scope) and
``scripts/ci/check_no_hosted_runs_on.py`` (``ci-no-hosted-runs-on`` scope), both of
which parse every ``.github/workflows/*.yml`` with PyYAML (and a fork pool) on every PR:

  - O(1) ``HEAD:<dir>`` fast path: when every target path is a directory inside a
    clean Git subtree (verified via ``git status --porcelain --untracked-files=normal
    -- <rel>`` so BOTH modified tracked workflows and newly added untracked workflow
    files invalidate cleanly), keys on the sorted ``(rel_path, tree_oid)`` pairs and
    the SHA-256 digests of the checker + helper scripts.
  - Cross-commit reuse: commits that do not touch ``.github/workflows`` share the
    exact same subtree OID and get an O(1) L1 AC hit without importing PyYAML or
    spawning a fork pool.
  - Dirty trees, individual file arguments, ``--count`` mode, or unborn ``HEAD``
    skip caching cleanly.
  - Pass-only caching (both linters emit empty output and exit 0 on pass).

Strict fail-open & Rule #0 invariants:
  - Honors Yield-If-Set on ``PRISM_DAEMON_SOCKET`` (including ``""``).
  - Honors ``CMUX_PRISMD_DISABLE=1``, ``CMUX_PRISM_DAEMON=0|off|false|no``, and
    the per-script opt-out env var.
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
import subprocess

PRISM_AC_SCHEMA = "workflow-runs-on-ac/v1"
PRISM_AC_TTL_S = 14 * 24 * 3600
PRISM_IO_TIMEOUT_S = 2.0
PRISM_MAX_RECEIPT_BYTES = 16384
PRISM_DEFAULT_SOCKET_CANDIDATES = (
    "/run/prismd/prismd.sock",
    "/var/run/prismd/prismd.sock",
    "/tmp/prismd.sock",
)
_HEX64_RE = re.compile(r"^[0-9a-f]{64}$")
_HEX_OID_RE = re.compile(r"^[0-9a-f]{40,64}$")
_SCOPE_RE = re.compile(r"^[a-z0-9][a-z0-9_-]{0,63}$")


def prism_cache_disabled(opt_out_env: str = "", env: Mapping[str, str] | None = None) -> bool:
    e = os.environ if env is None else env
    if opt_out_env and e.get(opt_out_env, "0") == "1":
        return True
    if e.get("CMUX_PRISMD_DISABLE", "0") == "1":
        return True
    daemon_flag = e.get("CMUX_PRISM_DAEMON", "").strip().lower()
    if daemon_flag in ("0", "off", "false", "no"):
        return True
    return False


def resolve_prism_socket(opt_out_env: str = "", env: Mapping[str, str] | None = None) -> str:
    """Resolve prismd Unix socket with strict Rule #0 Yield-If-Set semantics."""
    e = os.environ if env is None else env
    if prism_cache_disabled(opt_out_env=opt_out_env, env=e):
        return ""
    if "PRISM_DAEMON_SOCKET" in e:
        cand = e.get("PRISM_DAEMON_SOCKET", "").strip()
        return cand if (cand and os.path.exists(cand)) else ""
    for cand in PRISM_DEFAULT_SOCKET_CANDIDATES:
        if os.path.exists(cand):
            return cand
    return ""


class _PrismUnixConn(http.client.HTTPConnection):
    def __init__(self, sock_path: str, timeout: float = PRISM_IO_TIMEOUT_S) -> None:
        super().__init__("localhost", timeout=timeout)
        self._sock_path = sock_path

    def connect(self) -> None:
        s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        s.settimeout(self.timeout)
        s.connect(self._sock_path)
        self.sock = s


def _sha256_file(path: Path) -> str:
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
        rev = subprocess.run(
            ["git", "-C", str(resolved), "rev-parse", "--show-toplevel", "--show-prefix", "--verify", "HEAD:./"],
            capture_output=True,
            text=True,
            timeout=5,
            check=False,
        )
        if rev.returncode != 0:
            return None
        lines = rev.stdout.splitlines()
        if len(lines) != 3:
            return None
        repo_root = Path(lines[0].strip()).resolve()
        rel = lines[1].strip().rstrip("/") or "."
        oid = lines[2].strip()
        if not _HEX_OID_RE.match(oid):
            return None
        status_args = [
            "git",
            "-C",
            str(repo_root),
            "status",
            "--porcelain",
            "--untracked-files=normal",
        ]
        if rel != ".":
            status_args.extend(["--", rel])
        st = subprocess.run(status_args, capture_output=True, text=True, timeout=10, check=False)
        if st.returncode != 0 or st.stdout.strip():
            return None
        return rel, oid
    except (OSError, subprocess.SubprocessError):
        return None


def compute_ac_key(
    *,
    scope: str,
    targets: Sequence[Path],
    script_paths: Sequence[Path],
) -> tuple[str, dict] | tuple[None, None]:
    if not _SCOPE_RE.match(scope) or not targets:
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
    script_hashes: list[list[str]] = []
    for sp in script_paths:
        if not sp.is_file():
            return None, None
        script_hashes.append([sp.name, _sha256_file(sp)])
    script_hashes.sort()
    payload = {
        "schema": PRISM_AC_SCHEMA,
        "scope": scope,
        "script_hashes": script_hashes,
        "target_trees": target_trees,
    }
    raw = json.dumps(payload, sort_keys=True, separators=(",", ":")).encode("utf-8")
    return hashlib.sha256(raw).hexdigest(), payload


def ac_get_verdict(sock_path: str, scope: str, digest: str, expected: dict) -> dict | None:
    if not sock_path or not _SCOPE_RE.match(scope) or not _HEX64_RE.match(digest):
        return None
    conn = _PrismUnixConn(sock_path, timeout=PRISM_IO_TIMEOUT_S)
    try:
        conn.request("GET", f"/v1/ac/{scope}/{digest}")
        resp = conn.getresponse()
        body = resp.read(PRISM_MAX_RECEIPT_BYTES + 1)
        if resp.status != 200 or len(body) > PRISM_MAX_RECEIPT_BYTES:
            return None
        data = json.loads(body.decode("utf-8"))
        if not isinstance(data, dict) or data.get("verdict") != "pass":
            return None
        for field in ("schema", "scope", "script_hashes", "target_trees"):
            if data.get(field) != expected.get(field):
                return None
        return data
    except Exception:
        return None
    finally:
        try:
            conn.close()
        except Exception:
            pass


def ac_put_verdict(sock_path: str, scope: str, digest: str, meta: dict) -> bool:
    if not sock_path or not _SCOPE_RE.match(scope) or not _HEX64_RE.match(digest):
        return False
    receipt = {**meta, "verdict": "pass"}
    body = json.dumps(receipt, sort_keys=True, separators=(",", ":")).encode("utf-8")
    if len(body) > PRISM_MAX_RECEIPT_BYTES:
        return False
    conn = _PrismUnixConn(sock_path, timeout=PRISM_IO_TIMEOUT_S)
    try:
        conn.request(
            "PUT",
            f"/v1/ac/{scope}/{digest}",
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
