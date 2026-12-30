#!/usr/bin/env python3
"""Fail-open prismd L1 Action Cache verdict adapter for swift_build_break_lint.py.

Caches pure exit-0 (0 finding) verdicts of ``scripts/ci/swift_build_break_lint.py`` in
``prismd``'s L1 Action Cache (``ci-swift-build-break-lint`` scope):

  - **O(1) git tree-OID fast path:** when ``--index-root`` and ``--root`` reside in a clean
    git worktree (verified via ``git status --porcelain --untracked-files=all -- ...``), the
    input digest hashes only ``swift_build_break_lint.py``, the CLI parameters, and
    ``git rev-parse HEAD:<rel_index_root>`` / ``HEAD:<rel_root>`` without scanning or parsing
    thousands of ``.swift`` files.
  - **Deterministic dirty / non-git fallback:** hashes all ``.swift`` and ``Package.swift``
    files under ``index_root`` and ``root`` (skipping ``.build`` / ``.git`` / dir symlinks)
    so dirty local runs still get exact invalidation and cache reuse.
  - **Pass-only caching:** only exit-0 verdicts (``findings_count == 0``) are published; any
    finding always executes and prints live diagnostics.

Strict fail-open & Rule #0 invariants:
  - Honors Yield-If-Set on ``PRISM_DAEMON_SOCKET`` (including ``""``).
  - Honors ``CMUX_PRISMD_DISABLE=1``, ``CMUX_PRISM_DAEMON=0|off|false|no``, and
    ``CMUX_SWIFT_BUILD_BREAK_LINT_NO_PRISM_CACHE=1``.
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

PRISM_AC_SCOPE = "ci-swift-build-break-lint"
PRISM_AC_SCHEMA = "cmux-swift-build-break-lint-ac/v1"
PRISM_AC_TTL_S = 604800
PRISM_CONNECT_TIMEOUT_S = 0.5
PRISM_IO_TIMEOUT_S = 2.0
PRISM_GIT_TIMEOUT_S = 5.0
PRISM_MAX_RECEIPT_BYTES = 8192
PRISM_DEFAULT_SOCKET = "/run/cmux-prismd/prismd.sock"
_HEX64_RE = re.compile(r"^[0-9a-f]{64}$")
_SKIP_DIRS = frozenset({".git", ".build", ".swiftpm", "DerivedData", "node_modules"})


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
    if (e.get("CMUX_SWIFT_BUILD_BREAK_LINT_NO_PRISM_CACHE") or "").strip().lower() in ("1", "true", "yes", "on"):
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


def _clean_git_tree_oid(target_dir: Path) -> tuple[str, str] | None:
    """Return ``(rel_posix, tree_oid)`` if ``target_dir`` is a clean tracked subtree in git."""
    if not target_dir.is_dir():
        return None
    rc, top_out = _run_git(target_dir, ["rev-parse", "--show-toplevel"])
    if rc != 0 or not top_out.strip():
        return None
    repo_root = Path(top_out.strip()).resolve()
    resolved = target_dir.resolve()
    try:
        rel = resolved.relative_to(repo_root)
    except ValueError:
        return None
    rel_posix = "." if str(rel) == "." else rel.as_posix()

    rev_spec = "HEAD" if rel_posix == "." else f"HEAD:{rel_posix}"
    rc, oid_out = _run_git(repo_root, ["rev-parse", "--verify", rev_spec])
    if rc != 0:
        return None
    tree_oid = oid_out.strip()
    if not tree_oid:
        return None

    status_args = ["status", "--porcelain", "--untracked-files=all"]
    if rel_posix != ".":
        status_args.extend(["--", rel_posix])
    rc, status_out = _run_git(repo_root, status_args)
    if rc != 0 or status_out.strip():
        return None
    return rel_posix, tree_oid


def _hash_swift_tree(target_dir: Path) -> str:
    """Deterministic fallback hash of all ``.swift`` and ``Package.swift`` files under ``target_dir``."""
    h = hashlib.sha256()
    if not target_dir.is_dir():
        return h.hexdigest()
    root_str = str(target_dir.resolve())
    for dirpath, dirnames, filenames in os.walk(root_str, followlinks=False):
        dirnames[:] = sorted(
            d for d in dirnames
            if d not in _SKIP_DIRS and not os.path.islink(os.path.join(dirpath, d))
        )
        rel_dir = os.path.relpath(dirpath, root_str)
        prefix = "" if rel_dir == "." else rel_dir.replace(os.sep, "/") + "/"
        for fn in sorted(filenames):
            if not (fn.endswith(".swift") or fn == "Package.swift"):
                continue
            full = os.path.join(dirpath, fn)
            if os.path.islink(full):
                continue
            try:
                data = Path(full).read_bytes()
            except OSError:
                continue
            h.update(f"{prefix}{fn}\0".encode("utf-8"))
            h.update(hashlib.sha256(data).digest())
    return h.hexdigest()


def _tree_fingerprint(target_dir: Path) -> dict[str, str]:
    clean = _clean_git_tree_oid(target_dir)
    if clean is not None:
        rel_posix, oid = clean
        return {"mode": "git_tree_oid", "rel": rel_posix, "oid": oid}
    return {"mode": "fs_hash", "sha256": _hash_swift_tree(target_dir)}


def compute_input_digest(
    *,
    script_path: Path,
    root: str,
    index_root: str,
    changed: list[str] | None,
) -> tuple[str, str]:
    """Return ``(ac_digest_hex64, fingerprint_mode)`` for the lint invocation."""
    abs_root = Path(root).resolve()
    abs_index = Path(index_root).resolve()
    index_fp = _tree_fingerprint(abs_index)
    rel_root = os.path.relpath(str(abs_root), str(abs_index)).replace(os.sep, "/")
    if abs_root == abs_index:
        root_fp = index_fp
    elif index_fp["mode"] == "git_tree_oid" and not (rel_root == ".." or rel_root.startswith("../")):
        # abs_root is a subdirectory of an already-verified clean git tree; its content is
        # uniquely determined by (index_fp["oid"], rel_root) without extra git subprocesses.
        root_fp = {"mode": "git_tree_oid", "rel": rel_root, "within_index": index_fp["oid"]}
    else:
        root_fp = _tree_fingerprint(abs_root)
    norm_changed: list[str] | None = None
    if changed is not None:
        norm_changed = sorted(
            os.path.relpath(str(Path(p).resolve()), str(abs_index)).replace(os.sep, "/")
            for p in changed
        )

    payload = {
        "changed": norm_changed,
        "index_fp": index_fp,
        "rel_root": rel_root,
        "root_fp": root_fp,
        "schema": PRISM_AC_SCHEMA,
        "script_sha256": _sha256_file(script_path),
    }
    raw = json.dumps(payload, sort_keys=True, separators=(",", ":")).encode("utf-8")
    mode = "git_tree_oid" if (index_fp["mode"] == "git_tree_oid" and root_fp["mode"] == "git_tree_oid") else "fs_hash"
    return hashlib.sha256(raw).hexdigest(), mode


def probe_verdict(
    *,
    script_path: Path,
    root: str,
    index_root: str,
    changed: list[str] | None,
    env: Mapping[str, str] | None = None,
) -> dict:
    t0 = time.monotonic()
    res: dict = {"hit": False, "digest": "", "mode": "", "reason": ""}
    sock_path = resolve_prismd_socket(env)
    if not sock_path:
        res["reason"] = "no_prismd"
        return res
    try:
        digest, mode = compute_input_digest(
            script_path=script_path,
            root=root,
            index_root=index_root,
            changed=changed,
        )
    except OSError as exc:
        res["reason"] = f"digest_error:{exc}"
        return res
    res["digest"] = digest
    res["mode"] = mode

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
        and data.get("findings_count") == 0
    ):
        res["hit"] = True
        res["elapsed_ms"] = round((time.monotonic() - t0) * 1000.0, 2)
        return res
    res["reason"] = "receipt_mismatch"
    return res


def publish_pass(
    *,
    digest: str,
    mode: str,
    env: Mapping[str, str] | None = None,
) -> bool:
    if not _HEX64_RE.match(digest):
        return False
    sock_path = resolve_prismd_socket(env)
    if not sock_path:
        return False
    receipt = {
        "digest": digest,
        "findings_count": 0,
        "mode": mode,
        "schema": PRISM_AC_SCHEMA,
    }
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
