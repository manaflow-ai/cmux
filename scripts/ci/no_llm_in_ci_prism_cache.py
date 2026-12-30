#!/usr/bin/env python3
"""Fail-open O(1) subtree-OID prismd L1 Action Cache verdict adapter for check_no_llm_in_ci.py.

Accelerates ``scripts/ci/check_no_llm_in_ci.py`` (which scans every workflow,
composite action, ``.github/scripts``, and ``scripts/ci`` file for LLM calls):

  - O(1) subtree-OID fast path: when all 4 scanned subtrees
    (``.github/workflows``, ``.github/actions``, ``.github/scripts``, ``scripts/ci``)
    have zero modified or untracked files under ``--root`` (verified via
    ``git status --porcelain --untracked-files=normal``), keys on the O(1)
    ``HEAD:<subtree>`` OIDs (or ``absent`` when the directory does not exist)
    plus ``check_no_llm_in_ci.py`` SHA-256.
  - Because the key uses only the 4 CI subtree OIDs, PRs touching product code
    outside those 4 directories get cross-commit O(1) L1 AC hits immediately!
  - Dirty CI subtrees, newly added untracked files in those 4 directories, or
    unborn ``HEAD`` skip caching cleanly so local edits always run live.
  - Pass-only caching (``ci-no-llm-in-ci`` scope).

Strict fail-open & Rule #0 invariants:
  - Honors Yield-If-Set on ``PRISM_DAEMON_SOCKET`` (including ``""``).
  - Honors ``CMUX_PRISMD_DISABLE=1``, ``CMUX_PRISM_DAEMON=0|off|false|no``, and
    ``CMUX_NO_LLM_IN_CI_NO_PRISM_CACHE=1``.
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

try:
    import pwd
except ImportError:  # Windows
    pwd = None

PRISM_AC_SCOPE = "ci-no-llm-in-ci"
PRISM_AC_SCHEMA = "cmux-no-llm-in-ci-ac/v1"
PRISM_AC_TTL_S = 604800
PRISM_CONNECT_TIMEOUT_S = 0.5
PRISM_IO_TIMEOUT_S = 2.0
PRISM_MAX_RECEIPT_BYTES = 16384
PRISM_DEFAULT_SOCKET = "/run/cmux-prismd/prismd.sock"
SCANNED_SUBTREES = (
    ".github/workflows",
    ".github/actions",
    ".github/scripts",
    "scripts/ci",
)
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
    if (e.get("CMUX_NO_LLM_IN_CI_NO_PRISM_CACHE") or "").strip().lower() in (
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


def compute_ac_key(
    *,
    root: Path,
    script_path: Path,
) -> tuple[str, dict] | tuple[None, None]:
    try:
        resolved = root.resolve()
        top = subprocess.run(
            ["git", "-C", str(resolved), "rev-parse", "--show-toplevel"],
            capture_output=True,
            text=True,
            timeout=5,
            check=False,
        )
        if top.returncode != 0 or not top.stdout.strip():
            return None, None
        repo_root = Path(top.stdout.strip()).resolve()
        try:
            prefix = resolved.relative_to(repo_root).as_posix()
        except ValueError:
            return None, None
        if prefix == ".":
            prefix = ""

        git_paths = [f"{prefix}/{sub}" if prefix else sub for sub in SCANNED_SUBTREES]
        ls_proc = subprocess.run(
            ["git", "-C", str(repo_root), "ls-tree", "-d", "HEAD", "--", *git_paths],
            capture_output=True,
            text=True,
            timeout=5,
            check=False,
        )
        if ls_proc.returncode != 0:
            return None, None

        st = subprocess.run(
            [
                "git",
                "-C",
                str(repo_root),
                "status",
                "--porcelain",
                "--untracked-files=normal",
                "--",
                *git_paths,
            ],
            capture_output=True,
            text=True,
            timeout=10,
            check=False,
        )
        if st.returncode != 0 or st.stdout.strip():
            return None, None

        found_oids: dict[str, str] = {}
        for line in ls_proc.stdout.splitlines():
            if "\t" not in line:
                continue
            meta_part, path_part = line.split("\t", 1)
            cols = meta_part.split()
            if len(cols) >= 3 and cols[1] == "tree" and _HEX_OID_RE.match(cols[2]):
                found_oids[path_part] = cols[2]

        subtree_oids: dict[str, str] = {}
        for sub, gpath in zip(SCANNED_SUBTREES, git_paths):
            disk_dir = resolved / sub
            oid = found_oids.get(gpath)
            if oid is not None:
                if not disk_dir.is_dir():
                    return None, None
                subtree_oids[sub] = oid
            else:
                if disk_dir.exists():
                    return None, None
                subtree_oids[sub] = "absent"

        payload = {
            "schema": PRISM_AC_SCHEMA,
            "script_sha256": _sha256_file(script_path),
            "subtrees": subtree_oids,
        }
        raw = json.dumps(payload, sort_keys=True, separators=(",", ":")).encode("utf-8")
        return hashlib.sha256(raw).hexdigest(), payload
    except (OSError, subprocess.SubprocessError):
        return None, None


def ac_get_verdict(sock_path: str, digest: str, expected: dict) -> bool:
    if not sock_path or not _HEX64_RE.match(digest):
        return False
    conn = _PrismUnixConn(sock_path, timeout=PRISM_IO_TIMEOUT_S)
    try:
        conn.request("GET", f"/v1/ac/{PRISM_AC_SCOPE}/{digest}")
        resp = conn.getresponse()
        body = resp.read(PRISM_MAX_RECEIPT_BYTES + 1)
        if resp.status != 200 or len(body) > PRISM_MAX_RECEIPT_BYTES:
            return False
        data = json.loads(body.decode("utf-8"))
        if not isinstance(data, dict) or data.get("verdict") != "pass":
            return False
        for field in ("schema", "script_sha256", "subtrees"):
            if data.get(field) != expected.get(field):
                return False
        return True
    except Exception:
        return False
    finally:
        try:
            conn.close()
        except Exception:
            pass


def ac_put_verdict(sock_path: str, digest: str, meta: dict) -> bool:
    if not sock_path or not _HEX64_RE.match(digest):
        return False
    receipt = {**meta, "verdict": "pass"}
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
