#!/usr/bin/env python3
"""Fail-open O(1) subtree-OID prismd L1 Action Cache verdict adapter for check_cmux_tui_tree_inputs.py.

``scripts/ci/check_cmux_tui_tree_inputs.py`` scans every Rust source file in
``cmux-tui`` for ``include_str!``/``include_bytes!`` macros (~656 embedded files,
~307 ms cold on OVH Linux) across ``cmux-next-base-autofix.yml`` and
``cmux-next-pr-autofix.yml``:

  - Strict 3-path content-addressed closure: verifies clean Git status across
    the exact 3 repo paths the checker reads (``cmux-tui``,
    ``scripts/cmux-next/cmux-tui-tree-inputs.txt``,
    ``first-party-apps/cloud/server/Cargo.lock``) via scoped ``git status
    --porcelain --untracked-files=normal`` and resolves their OIDs in a single
    ``git ls-tree -d HEAD`` fork, hashed with
    ``[check_cmux_tui_tree_inputs.py, cmux_tui_tree_inputs_prism_cache.py]``.
  - Cross-commit reuse: every Swift, iOS, webviews, docs, or CI commit outside
    those 3 paths shares identical OIDs and replays the exact pass summary line
    in O(1).
  - Dirty inputs, non-repo-root dirs, or failures (``rc != 0``) skip caching.

Strict fail-open & Rule #0 invariants:
  - Honors Yield-If-Set on ``PRISM_DAEMON_SOCKET`` (including ``""``).
  - Honors ``CMUX_PRISMD_DISABLE=1``, ``CMUX_PRISM_DAEMON=0|off|false|no``, and
    ``CMUX_TUI_TREE_INPUTS_NO_PRISM_CACHE=1``.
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

PRISM_AC_SCOPE = "ci-cmux-tui-tree-inputs"
PRISM_AC_SCHEMA = "cmux-tui-tree-inputs-ac/v1"
PRISM_AC_TTL_S = 14 * 24 * 3600
PRISM_CONNECT_TIMEOUT_S = 0.5
PRISM_IO_TIMEOUT_S = 2.0
PRISM_MAX_RECEIPT_BYTES = 16384
PRISM_DEFAULT_SOCKET_CANDIDATES = (
    "/run/cmux-prismd/prismd.sock",
    "/run/prismd/prismd.sock",
    "/var/run/prismd/prismd.sock",
    "/tmp/prismd.sock",
)
INPUT_TREE_PATHS = ("cmux-tui",)
INPUT_BLOB_PATHS = (
    "scripts/cmux-next/cmux-tui-tree-inputs.txt",
    "first-party-apps/cloud/server/Cargo.lock",
)
INPUT_PATHS = INPUT_TREE_PATHS + INPUT_BLOB_PATHS
_HEX64_RE = re.compile(r"^[0-9a-f]{64}$")
_HEX_OID_RE = re.compile(r"^[0-9a-f]{40,64}$")


def prism_cache_disabled(env: Mapping[str, str] | None = None) -> bool:
    e = os.environ if env is None else env
    if (e.get("CMUX_TUI_TREE_INPUTS_NO_PRISM_CACHE") or "").strip().lower() in ("1", "true", "yes", "on"):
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


def compute_ac_key(
    *,
    root: Path,
    script_paths: Sequence[Path],
) -> tuple[str, dict] | tuple[None, None]:
    if not root.is_dir():
        return None, None
    try:
        resolved = root.resolve()
        top = subprocess.run(
            ["git", "-C", str(resolved), "rev-parse", "--show-toplevel", "HEAD^{commit}"],
            capture_output=True,
            text=True,
            timeout=5,
            check=False,
        )
        if top.returncode != 0:
            return None, None
        lines = top.stdout.splitlines()
        if len(lines) != 2 or Path(lines[0].strip()).resolve() != resolved:
            return None, None
        st = subprocess.run(
            ["git", "-C", str(resolved), "status", "--porcelain", "--untracked-files=normal", "--", *INPUT_PATHS],
            capture_output=True,
            text=True,
            timeout=10,
            check=False,
        )
        if st.returncode != 0 or st.stdout.strip():
            return None, None
        found: dict[str, str] = {}
        for ls_cmd in (
            ["git", "-C", str(resolved), "ls-tree", "-d", "HEAD", "--", *INPUT_TREE_PATHS],
            ["git", "-C", str(resolved), "ls-tree", "HEAD", "--", *INPUT_BLOB_PATHS],
        ):
            lt = subprocess.run(ls_cmd, capture_output=True, text=True, timeout=5, check=False)
            if lt.returncode != 0:
                return None, None
            for line in lt.stdout.splitlines():
                if "\t" not in line:
                    continue
                meta_part, path = line.split("\t", 1)
                parts = meta_part.split()
                if len(parts) == 3 and _HEX_OID_RE.match(parts[2]):
                    found[path] = parts[2]
        entries = [[p, found.get(p, "absent")] for p in sorted(INPUT_PATHS)]
    except (OSError, subprocess.SubprocessError):
        return None, None

    scripts = sorted([p.name, _sha256_file(p)] for p in script_paths)
    scripts.append([Path(__file__).name, _sha256_file(Path(__file__).resolve())])
    scripts.sort()
    payload = {
        "entries": entries,
        "schema": PRISM_AC_SCHEMA,
        "scripts": scripts,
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
        for key, val in expected.items():
            if data.get(key) != val:
                return None
        tc = data.get("target_count")
        if not isinstance(tc, int) or isinstance(tc, bool) or tc < 0:
            return None
        return data
    except Exception:
        return None
    finally:
        try:
            conn.close()
        except Exception:
            pass


def ac_put_verdict(sock_path: str, digest: str, meta: dict, *, target_count: int) -> bool:
    if not sock_path or not _HEX64_RE.match(digest):
        return False
    receipt = {**meta, "verdict": "pass", "target_count": int(target_count)}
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
