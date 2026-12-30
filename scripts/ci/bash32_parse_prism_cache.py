#!/usr/bin/env python3
"""Fail-open O(1) HEAD-tree prismd L1 Action Cache verdict adapter for check-bash32-parse.sh --every.

Accelerates repeated runs of ``scripts/ci/check-bash32-parse.sh --every`` (which
parses ~1,500 tracked shell scripts with ``bash -n``, ``awk``, and
``bash32_comsub_check.py``):

  - O(1) ``HEAD^{tree}`` fast path: when all tracked files in the repository are
    clean (verified via ``git status --porcelain --untracked-files=no``, which
    also catches any missing sparse-checkout files as deleted), keys on the O(1)
    tree OID of ``--root``, SHA-256 of ``check-bash32-parse.sh`` and
    ``bash32_comsub_check.py``, ``--parse`` (0/1), and the target bash version.
  - Dirty tracked trees or unborn ``HEAD`` skip caching cleanly so local edits
    and sparse checkouts always run live.
  - Pass-only caching with exact stdout replay (``ci-bash32-parse`` scope).

Strict fail-open & Rule #0 invariants:
  - Honors Yield-If-Set on ``PRISM_DAEMON_SOCKET`` (including ``""``).
  - Honors ``CMUX_PRISMD_DISABLE=1``, ``CMUX_PRISM_DAEMON=0|off|false|no``, and
    ``CMUX_BASH32_PARSE_NO_PRISM_CACHE=1``.
"""
from __future__ import annotations

import argparse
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
import sys
import time

try:
    import pwd
except ImportError:  # Windows
    pwd = None

PRISM_AC_SCOPE = "ci-bash32-parse"
PRISM_AC_SCHEMA = "cmux-bash32-parse-ac/v1"
PRISM_AC_TTL_S = 604800
PRISM_CONNECT_TIMEOUT_S = 0.5
PRISM_IO_TIMEOUT_S = 2.0
PRISM_MAX_RECEIPT_BYTES = 131072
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
    if (e.get("CMUX_BASH32_PARSE_NO_PRISM_CACHE") or "").strip().lower() in (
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


def sha256_file_or_absent(path: Path) -> str:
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


def clean_root_tree_oid(root: Path) -> str:
    """Return O(1) tree OID for ``root`` iff tracked worktree files are 100% clean."""
    try:
        st = subprocess.run(
            ["git", "-C", str(root), "status", "--porcelain", "--untracked-files=no"],
            capture_output=True,
            text=True,
            timeout=10,
            check=False,
        )
    except (OSError, subprocess.SubprocessError):
        return ""
    if st.returncode != 0 or st.stdout.strip():
        return ""

    try:
        pref = subprocess.run(
            ["git", "-C", str(root), "rev-parse", "--show-prefix"],
            capture_output=True,
            text=True,
            timeout=5,
            check=False,
        )
    except (OSError, subprocess.SubprocessError):
        return ""
    if pref.returncode != 0:
        return ""
    prefix = pref.stdout.strip().rstrip("/")
    rev_spec = f"HEAD:{prefix}" if prefix else "HEAD^{tree}"
    try:
        tr = subprocess.run(
            ["git", "-C", str(root), "rev-parse", "--verify", rev_spec],
            capture_output=True,
            text=True,
            timeout=5,
            check=False,
        )
    except (OSError, subprocess.SubprocessError):
        return ""
    if tr.returncode != 0:
        return ""
    oid = tr.stdout.strip()
    return oid if _HEX_OID_RE.match(oid) else ""


def compute_ac_key(
    *,
    root: Path,
    script_path: Path,
    comsub_path: Path,
    parse: int,
    bash_version: str,
) -> tuple[str, dict] | tuple[None, None]:
    tree_oid = clean_root_tree_oid(root)
    if not tree_oid:
        return None, None
    payload = {
        "bash_version": bash_version if parse == 1 else "",
        "comsub_sha256": sha256_file_or_absent(comsub_path),
        "parse": int(parse),
        "schema": PRISM_AC_SCHEMA,
        "script_sha256": sha256_file_or_absent(script_path),
        "tree_oid": tree_oid,
    }
    raw = json.dumps(payload, sort_keys=True, separators=(",", ":")).encode("utf-8")
    return hashlib.sha256(raw).hexdigest(), payload


def ac_get_verdict(sock_path: str, digest: str, expected: dict) -> str | None:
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
        if not isinstance(data, dict):
            return None
        if data.get("verdict") != "pass":
            return None
        for field in ("schema", "tree_oid", "script_sha256", "comsub_sha256", "parse", "bash_version"):
            if data.get(field) != expected.get(field):
                return None
        stdout = data.get("stdout")
        if not isinstance(stdout, str):
            return None
        return stdout
    except Exception:
        return None
    finally:
        try:
            conn.close()
        except Exception:
            pass


def ac_put_verdict(sock_path: str, digest: str, meta: dict, stdout: str) -> bool:
    if not sock_path or not _HEX64_RE.match(digest):
        return False
    receipt = {**meta, "verdict": "pass", "stdout": stdout}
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


def check_cached(
    *,
    root: Path,
    script_path: Path,
    comsub_path: Path,
    parse: int,
    bash_version: str,
    env: Mapping[str, str] | None = None,
) -> tuple[bool, str]:
    sock_path = resolve_prismd_socket(env)
    if not sock_path:
        return False, ""
    digest, meta = compute_ac_key(
        root=root,
        script_path=script_path,
        comsub_path=comsub_path,
        parse=parse,
        bash_version=bash_version,
    )
    if not digest or meta is None:
        return False, ""
    stdout = ac_get_verdict(sock_path, digest, meta)
    if stdout is None:
        return False, ""
    return True, stdout


def put_cached(
    *,
    root: Path,
    script_path: Path,
    comsub_path: Path,
    parse: int,
    bash_version: str,
    stdout: str,
    env: Mapping[str, str] | None = None,
) -> bool:
    sock_path = resolve_prismd_socket(env)
    if not sock_path:
        return False
    digest, meta = compute_ac_key(
        root=root,
        script_path=script_path,
        comsub_path=comsub_path,
        parse=parse,
        bash_version=bash_version,
    )
    if not digest or meta is None:
        return False
    return ac_put_verdict(sock_path, digest, meta, stdout)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="O(1) HEAD-tree prismd L1 AC cache for check-bash32-parse.sh --every")
    sub = parser.add_subparsers(dest="cmd", required=True)

    for name in ("check", "put"):
        p = sub.add_parser(name)
        p.add_argument("--root", required=True, type=Path)
        p.add_argument("--script", required=True, type=Path)
        p.add_argument("--comsub", required=True, type=Path)
        p.add_argument("--parse", required=True, type=int, choices=(0, 1))
        p.add_argument("--bash-version", default="")
        if name == "put":
            p.add_argument("--stdout-file", required=True, type=Path)

    args = parser.parse_args(argv)
    if args.cmd == "check":
        hit, stdout = check_cached(
            root=args.root,
            script_path=args.script,
            comsub_path=args.comsub,
            parse=args.parse,
            bash_version=args.bash_version,
        )
        if not hit:
            return 1
        sys.stdout.write(stdout)
        return 0
    if args.cmd == "put":
        try:
            stdout = args.stdout_file.read_text(encoding="utf-8")
        except OSError:
            return 1
        ok = put_cached(
            root=args.root,
            script_path=args.script,
            comsub_path=args.comsub,
            parse=args.parse,
            bash_version=args.bash_version,
            stdout=stdout,
        )
        return 0 if ok else 1
    return 2


if __name__ == "__main__":
    sys.exit(main())
