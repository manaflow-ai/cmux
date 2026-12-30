#!/usr/bin/env python3
"""Fail-open O(1) subtree-OID prismd L1 Action Cache verdict adapter for check_reusable_workflow_permissions.py.

Accelerates repeated runs of ``scripts/ci/check_reusable_workflow_permissions.py``
(which parses every ``.github/workflows/*.yml`` file with PyYAML and walks every
local reusable-workflow call chain to verify caller permissions cover callee requests):

  - O(1) ``HEAD:<workflows_dir>`` fast path: when ``workflows_dir`` is inside a
    clean Git subtree (verified via ``git status --porcelain --untracked-files=normal
    -- <rel>`` so BOTH modified tracked workflows and newly added untracked workflow
    files invalidate cleanly), keys on ``(rel_path, tree_oid)``,
    ``default_workflow_permissions``, and SHA-256 of
    ``check_reusable_workflow_permissions.py``.
  - Cross-commit reuse: commits that do not touch ``.github/workflows`` share the
    exact same subtree OID and get an O(1) L1 AC hit.
  - Dirty trees, ``--verbose`` mode, or unborn ``HEAD`` skip caching cleanly.
  - Pass-only caching (``ci-reusable-workflow-perms`` scope) with exact stdout
    summary replay (``sites`` call site(s) in ``callers`` caller workflow(s)).

Strict fail-open & Rule #0 invariants:
  - Honors Yield-If-Set on ``PRISM_DAEMON_SOCKET`` (including ``""``).
  - Honors ``CMUX_PRISMD_DISABLE=1``, ``CMUX_PRISM_DAEMON=0|off|false|no``, and
    ``CMUX_REUSABLE_WORKFLOW_PERMS_NO_PRISM_CACHE=1``.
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
import subprocess

PRISM_AC_SCOPE = "ci-reusable-workflow-perms"
PRISM_AC_SCHEMA = "reusable-workflow-perms-ac/v1"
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


def prism_cache_disabled(env: Mapping[str, str] | None = None) -> bool:
    e = os.environ if env is None else env
    if e.get("CMUX_REUSABLE_WORKFLOW_PERMS_NO_PRISM_CACHE", "0") == "1":
        return True
    if e.get("CMUX_PRISMD_DISABLE", "0") == "1":
        return True
    daemon_flag = e.get("CMUX_PRISM_DAEMON", "").strip().lower()
    if daemon_flag in ("0", "off", "false", "no"):
        return True
    return False


def resolve_prism_socket(env: Mapping[str, str] | None = None) -> str:
    """Resolve prismd Unix socket with strict Rule #0 Yield-If-Set semantics."""
    e = os.environ if env is None else env
    if prism_cache_disabled(e):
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
    workflows_dir: Path,
    default_workflow_permissions: str,
    script_path: Path,
) -> tuple[str, dict] | tuple[None, None]:
    res = _clean_dir_tree_oid(workflows_dir)
    if res is None:
        return None, None
    rel, oid = res
    payload = {
        "default_workflow_permissions": str(default_workflow_permissions),
        "schema": PRISM_AC_SCHEMA,
        "script_sha256": _sha256_file(script_path),
        "workflows_rel": rel,
        "workflows_tree_oid": oid,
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
        for field in (
            "schema",
            "default_workflow_permissions",
            "script_sha256",
            "workflows_rel",
            "workflows_tree_oid",
        ):
            if data.get(field) != expected.get(field):
                return None
        if not isinstance(data.get("sites"), int) or data["sites"] < 0:
            return None
        if not isinstance(data.get("callers"), int) or data["callers"] < 0:
            return None
        return data
    except Exception:
        return None
    finally:
        try:
            conn.close()
        except Exception:
            pass


def ac_put_verdict(sock_path: str, digest: str, meta: dict, sites: int, callers: int) -> bool:
    if not sock_path or not _HEX64_RE.match(digest):
        return False
    receipt = {**meta, "verdict": "pass", "sites": int(sites), "callers": int(callers)}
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
