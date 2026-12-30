#!/usr/bin/env python3
"""Fail-open O(1) HEAD-tree prismd L1 Action Cache verdict adapter for check_classical_crypto.py.

Caches pure exit-0 verdicts of ``scripts/ci/check_classical_crypto.py`` in ``prismd``'s
L1 Action Cache (``ci-classical-crypto`` scope):

  - **O(1) git HEAD tree-OID key:** when the repository is clean (verified via
    ``git status --porcelain --untracked-files=all``), the input digest hashes only
    ``check_classical_crypto.py``, ``classical-crypto-allowlist.json``, the ``--deadlines``
    flag, today's ISO date (for exact deadline warnings/errors), and
    ``git rev-parse HEAD^{tree}`` — skipping the full-repo regex scan across ~15,000
    tracked files.
  - **Dirty trees skip caching cleanly:** any untracked or modified file bypasses the AC
    so local edits always run live.
  - **Pass-only caching with exact stdout replay:** only exit-0 verdicts are published,
    storing their bounded stdout lines (summary / deadline warnings / stale notices) so a
    warm hit replays identical output and exit code 0.

Strict fail-open & Rule #0 invariants:
  - Honors Yield-If-Set on ``PRISM_DAEMON_SOCKET`` (including ``""``).
  - Honors ``CMUX_PRISMD_DISABLE=1``, ``CMUX_PRISM_DAEMON=0|off|false|no``, and
    ``CMUX_CLASSICAL_CRYPTO_NO_PRISM_CACHE=1``.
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

PRISM_AC_SCOPE = "ci-classical-crypto"
PRISM_AC_SCHEMA = "cmux-classical-crypto-ac/v1"
PRISM_AC_TTL_S = 604800
PRISM_CONNECT_TIMEOUT_S = 0.5
PRISM_IO_TIMEOUT_S = 2.0
PRISM_GIT_TIMEOUT_S = 5.0
PRISM_MAX_RECEIPT_BYTES = 16384
PRISM_DEFAULT_SOCKET = "/run/cmux-prismd/prismd.sock"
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
    if (e.get("CMUX_CLASSICAL_CRYPTO_NO_PRISM_CACHE") or "").strip().lower() in ("1", "true", "yes", "on"):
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
    h = hashlib.sha256()
    with path.open("rb") as fh:
        for chunk in iter(lambda: fh.read(262144), b""):
            h.update(chunk)
    return h.hexdigest()


def _run_git(cwd: Path, args: list[str]) -> tuple[int, str]:
    try:
        proc = subprocess.run(
            ["git", *args],
            cwd=str(cwd),
            capture_output=True,
            text=True,
            timeout=PRISM_GIT_TIMEOUT_S,
            check=False,
        )
    except (OSError, subprocess.SubprocessError):
        return -1, ""
    return proc.returncode, proc.stdout


def clean_head_tree_oid(repo_root: Path) -> str:
    """Return ``HEAD^{tree}`` OID if all tracked files in ``repo_root`` are clean, else ``""``.

    ``check_classical_crypto.py`` scans only git-tracked files (``git grep`` / ``git ls-files``),
    so ``--untracked-files=no`` is both exact and avoids false misses from untracked build
    artifacts or ``__pycache__``.
    """
    if not repo_root.is_dir():
        return ""
    rc, oid_out = _run_git(repo_root, ["rev-parse", "--verify", "HEAD^{tree}"])
    if rc != 0:
        return ""
    tree_oid = oid_out.strip()
    if not tree_oid:
        return ""
    rc, status_out = _run_git(repo_root, ["status", "--porcelain", "--untracked-files=no"])
    if rc != 0 or status_out.strip():
        return ""
    return tree_oid


def compute_input_digest(
    *,
    repo_root: Path,
    script_path: Path,
    allowlist_path: Path,
    deadlines: bool,
    today_iso: str,
) -> str:
    tree_oid = clean_head_tree_oid(repo_root)
    if not tree_oid:
        return ""
    allow_sha = _sha256_file(allowlist_path) if allowlist_path.is_file() else "missing"
    payload = {
        "allowlist_sha256": allow_sha,
        "deadlines": bool(deadlines),
        "head_tree_oid": tree_oid,
        "schema": PRISM_AC_SCHEMA,
        "script_sha256": _sha256_file(script_path),
        "today_iso": today_iso,
    }
    raw = json.dumps(payload, sort_keys=True, separators=(",", ":")).encode("utf-8")
    return hashlib.sha256(raw).hexdigest()


def probe_verdict(
    *,
    repo_root: Path,
    script_path: Path,
    allowlist_path: Path,
    deadlines: bool,
    today_iso: str,
    env: Mapping[str, str] | None = None,
) -> dict:
    t0 = time.monotonic()
    res: dict = {"hit": False, "digest": "", "lines": [], "reason": ""}
    sock_path = resolve_prismd_socket(env)
    if not sock_path:
        res["reason"] = "no_prismd"
        return res
    try:
        digest = compute_input_digest(
            repo_root=repo_root,
            script_path=script_path,
            allowlist_path=allowlist_path,
            deadlines=deadlines,
            today_iso=today_iso,
        )
    except OSError as exc:
        res["reason"] = f"digest_error:{exc}"
        return res
    if not digest:
        res["reason"] = "dirty_or_non_git"
        return res
    res["digest"] = digest

    conn = _PrismUnixConn(sock_path, timeout=PRISM_IO_TIMEOUT_S)
    try:
        conn.request("GET", f"/v1/ac/{PRISM_AC_SCOPE}/{digest}")
        resp = conn.getresponse()
        raw = resp.read(PRISM_MAX_RECEIPT_BYTES + 1)
    except Exception:
        res["reason"] = "prismd_io_error"
        return res
    finally:
        try:
            conn.close()
        except Exception:
            pass

    if resp.status != 200 or not raw or len(raw) > PRISM_MAX_RECEIPT_BYTES:
        res["reason"] = "ac_miss"
        return res
    try:
        data = json.loads(raw.decode("utf-8"))
    except (UnicodeDecodeError, ValueError):
        res["reason"] = "invalid_receipt"
        return res
    if (
        isinstance(data, dict)
        and data.get("schema") == PRISM_AC_SCHEMA
        and data.get("digest") == digest
        and data.get("rc") == 0
        and isinstance(data.get("lines"), list)
        and all(isinstance(line, str) for line in data["lines"])
    ):
        res["hit"] = True
        res["lines"] = data["lines"]
        res["elapsed_ms"] = round((time.monotonic() - t0) * 1000.0, 2)
        return res
    res["reason"] = "receipt_mismatch"
    return res


def publish_pass(
    *,
    digest: str,
    lines: list[str],
    env: Mapping[str, str] | None = None,
) -> bool:
    if not _HEX64_RE.match(digest):
        return False
    sock_path = resolve_prismd_socket(env)
    if not sock_path:
        return False
    receipt = {
        "digest": digest,
        "lines": lines,
        "rc": 0,
        "schema": PRISM_AC_SCHEMA,
    }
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
