#!/usr/bin/env python3
"""Fail-open O(1) HEAD-tree prismd L1 Action Cache verdict adapter for workflow_paths_cover_inputs.py.

``scripts/ci/workflow_paths_cover_inputs.py`` parses every path-filtered
``.github/workflows/*.yml`` and walks the transitive Python/shell/test input
graph across the entire checkout (~4.7 s cold on OVH Linux):

  - O(1) clean ``HEAD^{tree}`` fast path: verifies ``root`` is the exact root of
    a clean Git checkout (via ``git rev-parse --show-toplevel --verify HEAD^{tree}``
    and ``git status --porcelain --untracked-files=normal``), then keys on
    ``(tree_oid, json_mode, unknown_mode, script_digests)``.
  - Cross-commit reuse: commits/rebases with identical ``HEAD^{tree}`` share the
    exact same verdict key and replay stdout in ~10 ms without parsing YAML or
    walking ASTs.
  - Dirty trees (tracked or untracked changes), non-repo-root directories, or
    unborn ``HEAD`` skip caching cleanly.
  - Pass-only caching (only ``gaps == []`` / exit 0 verdicts are stored).

Strict fail-open & Rule #0 invariants:
  - Honors Yield-If-Set on ``PRISM_DAEMON_SOCKET`` (including ``""``).
  - Honors ``CMUX_PRISMD_DISABLE=1``, ``CMUX_PRISM_DAEMON=0|off|false|no``, and
    ``CMUX_WORKFLOW_PATHS_COVER_INPUTS_NO_PRISM_CACHE=1``.
"""
from __future__ import annotations

import base64
from collections.abc import Mapping, Sequence
import hashlib
import http.client
import json
import os
from pathlib import Path
import re
import socket
import subprocess
import zlib

PRISM_AC_SCOPE = "ci-workflow-paths-cover-inputs"
PRISM_AC_SCHEMA = "workflow-paths-cover-inputs-ac/v1"
PRISM_AC_TTL_S = 14 * 24 * 3600
PRISM_CONNECT_TIMEOUT_S = 0.5
PRISM_IO_TIMEOUT_S = 2.0
PRISM_MAX_RECEIPT_BYTES = 60000
PRISM_MAX_DECOMPRESSED_BYTES = 4 * 1024 * 1024
PRISM_DEFAULT_SOCKET_CANDIDATES = (
    "/run/cmux-prismd/prismd.sock",
    "/run/prismd/prismd.sock",
    "/var/run/prismd/prismd.sock",
    "/tmp/prismd.sock",
)
_HEX64_RE = re.compile(r"^[0-9a-f]{64}$")
_HEX_OID_RE = re.compile(r"^[0-9a-f]{40,64}$")


def prism_cache_disabled(env: Mapping[str, str] | None = None) -> bool:
    e = os.environ if env is None else env
    if (e.get("CMUX_WORKFLOW_PATHS_COVER_INPUTS_NO_PRISM_CACHE") or "").strip().lower() in (
        "1",
        "true",
        "yes",
        "on",
    ):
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


def resolve_prism_socket(env: Mapping[str, str] | None = None) -> str:
    """Resolve prismd Unix socket with strict Rule #0 Yield-If-Set semantics."""
    if not hasattr(socket, "AF_UNIX"):
        return ""
    e = os.environ if env is None else env
    if prism_cache_disabled(e):
        return ""
    if "PRISM_DAEMON_SOCKET" in e:
        cand = (e.get("PRISM_DAEMON_SOCKET") or "").strip()
        return cand if (cand and probe_socket(cand)) else ""
    candidates: list[str] = []
    explicit_cmux = (e.get("CMUX_PRISMD_SOCKET") or "").strip()
    if explicit_cmux:
        candidates.append(explicit_cmux)
    candidates.extend(PRISM_DEFAULT_SOCKET_CANDIDATES)
    seen: set[str] = set()
    for cand in candidates:
        if not cand or cand in seen:
            continue
        seen.add(cand)
        if probe_socket(cand):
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


def _clean_repo_tree_oid(root: Path) -> str | None:
    if not root.is_dir():
        return None
    try:
        resolved = root.resolve()
        rev = subprocess.run(
            ["git", "-C", str(resolved), "rev-parse", "--show-toplevel", "--verify", "HEAD^{tree}"],
            capture_output=True,
            text=True,
            timeout=5,
            check=False,
        )
        if rev.returncode != 0:
            return None
        lines = rev.stdout.splitlines()
        if len(lines) != 2:
            return None
        repo_root = Path(lines[0].strip()).resolve()
        if repo_root != resolved:
            return None
        oid = lines[1].strip()
        if not _HEX_OID_RE.match(oid):
            return None
        st = subprocess.run(
            ["git", "-C", str(repo_root), "status", "--porcelain", "--untracked-files=normal"],
            capture_output=True,
            text=True,
            timeout=10,
            check=False,
        )
        if st.returncode != 0 or st.stdout.strip():
            return None
        return oid
    except (OSError, subprocess.SubprocessError):
        return None


def compute_ac_key(
    *,
    root: Path,
    json_mode: bool,
    unknown_mode: bool,
    script_paths: Sequence[Path],
) -> tuple[str, dict] | tuple[None, None]:
    tree_oid = _clean_repo_tree_oid(root)
    if not tree_oid:
        return None, None
    scripts = sorted([p.name, _sha256_file(p)] for p in script_paths)
    scripts.append([Path(__file__).name, _sha256_file(Path(__file__).resolve())])
    scripts.sort()
    payload = {
        "json_mode": bool(json_mode),
        "schema": PRISM_AC_SCHEMA,
        "scripts": scripts,
        "tree_oid": tree_oid,
        "unknown_mode": bool(unknown_mode),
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
        for field in ("schema", "tree_oid", "json_mode", "unknown_mode", "scripts"):
            if data.get(field) != expected.get(field):
                return None
        if "stdout_z" in data:
            sz = data.get("stdout_z")
            if not isinstance(sz, str):
                return None
            raw_z = base64.b64decode(sz.encode("ascii"), validate=True)
            decomp = zlib.decompressobj()
            raw_s = decomp.decompress(raw_z, PRISM_MAX_DECOMPRESSED_BYTES + 1)
            if len(raw_s) > PRISM_MAX_DECOMPRESSED_BYTES or not decomp.eof:
                return None
            data["stdout"] = raw_s.decode("utf-8")
        elif not isinstance(data.get("stdout"), str):
            return None
        return data
    except Exception:
        return None
    finally:
        try:
            conn.close()
        except Exception:
            pass


def ac_put_verdict(sock_path: str, digest: str, meta: dict, stdout_text: str) -> bool:
    if not sock_path or not _HEX64_RE.match(digest):
        return False
    receipt = {**meta, "verdict": "pass", "stdout": stdout_text}
    body = json.dumps(receipt, sort_keys=True, separators=(",", ":")).encode("utf-8")
    if len(body) > PRISM_MAX_RECEIPT_BYTES:
        raw_s = stdout_text.encode("utf-8")
        if len(raw_s) > PRISM_MAX_DECOMPRESSED_BYTES:
            return False
        sz = base64.b64encode(zlib.compress(raw_s, level=6)).decode("ascii")
        receipt = {**meta, "verdict": "pass", "stdout_z": sz}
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
