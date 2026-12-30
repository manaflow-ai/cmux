#!/usr/bin/env python3
"""Fail-open cross-commit prismd L1 Action Cache for scripts/ci/web-bundle-matrix.sh.

Per-job scoped keys under ``/v1/ac/ci-web-bundle-matrix/<digest64>`` with 1-RTT
``POST /v1/ac/has`` preflight BEFORE the serial prelude (``bun install``,
``gen-strings.mjs``, ``protocol:codegen``) and parallel job dispatch.

Input key soundness:
  - Uses ``scripts/cmux-next/web-bundle-key.py <repo> --source`` when present in the
    checkout (covering ``webviews/``, ``schemas/settings``, design/type/motion scales,
    release highlights, ``.xcstrings`` catalogs, ``marked.min.js``, ``acpmux-protocol.json``,
    ``cmux-github-refs``, external relative imports, and ``.node-version``), or falls
    back cleanly to ``HEAD`` git trees for ``webviews``, ``schemas``, ``scripts/cmux-next``,
    ``scripts/build-webviews-app.sh``, and ``Resources/markdown-viewer``.
  - Adds exact matrix-specific tracked inputs via a single ``git cat-file --batch-check``
    call: matrix runner scripts, ``pane-protocol.json``, ``inspector/index.html`` (for
    ``inspector``), and ``sync-app-runtime.sh`` / ``first-party-apps`` / ``samples/apps`` /
    ``AppPlatform`` (for ``store-packages``).
  - Binds each job's exact shell command string, ``bun --version`` (strict semver),
    ``node --version`` (strict semver), OS/arch, and ``ci-stable`` overlay digest
    (``scripts/ci``, ``tests``).

Strict fail-closed invariants:
  - Never caches dirty working trees (only regular files under ``scripts/ci`` / ``tests``
    are hashed into ``overlay_digest``; any other dirty/untracked path or symlink fails
    closed).
  - Requires valid ``HEAD``, tracked ``webviews/package.json`` and ``webviews/bun.lock``,
    and real semver ``bun`` & ``node`` versions (zero interference with stub-bun tests).
  - When ``--allow-bundles`` is NOT set (e.g. caller passed ``--out DIR`` or
    ``CMUX_WEB_MATRIX_KEEP_OUT=1``), refuses to cache ``bundle:*`` and ``store-packages``
    so callers inspecting ``$OUT/bundles`` or store outputs always materialize them.
  - Re-verifies repo cleanliness/overlay digest and ``HEAD`` before every PUT; never
    records failed/killed jobs.
  - Honors Rule #0 (Yield-If-Set on ``PRISM_DAEMON_SOCKET``, including ``""``),
    ``CMUX_PRISMD_DISABLE=1``, ``CMUX_PRISM_DAEMON=0|off|false|no``,
    ``CMUX_WEB_MATRIX_NO_PRISM_CACHE=1``, and ``--no-prism-cache``.
"""
from __future__ import annotations

import argparse
import hashlib
import http.client
import json
import os
from pathlib import Path
import platform
import re
import socket
import stat
import subprocess
import sys
from typing import Iterable, Mapping

try:
    import pwd
except ImportError:  # Windows
    pwd = None

PRISM_AC_SCOPE = "ci-web-bundle-matrix"
PRISM_AC_SCHEMA = "cmux-web-bundle-matrix-job/v1"
PRISM_AC_TTL_S = 604800
PRISM_CONNECT_TIMEOUT_S = 0.5
PRISM_IO_TIMEOUT_S = 2.0
PRISM_HAS_BATCH_SIZE = 256
PRISM_MAX_BODY_BYTES = 8192
PRISM_DEFAULT_SOCKET = "/run/cmux-prismd/prismd.sock"
PRISM_OVERLAY_ROOTS = ("scripts/ci", "tests")

_BUN_SEMVER_RE = re.compile(r"^\d+\.\d+\.\d+(?:[-+][0-9A-Za-z.-]+)?$")
_NODE_SEMVER_RE = re.compile(r"^v?\d+\.\d+\.\d+(?:[-+][0-9A-Za-z.-]+)?$")

_SIDE_EFFECT_JOBS = frozenset({
    "store-packages",
    "bundle:agent-pane",
    "bundle:pages",
    "bundle:webviews-app",
    "bundle:agent-activity",
})

_COMMON_MATRIX_PATHS = (
    "webviews/package.json",
    "webviews/bun.lock",
    "scripts/ci/web-bundle-matrix.sh",
    "scripts/ci/web_bundle_typecheck.py",
    "scripts/ci/web_bundle_matrix_prism_cache.py",
    "scripts/cmux-next/lib/webviews-install.sh",
    "cmux-tui/crates/cmux-pane-protocol/spec/pane-protocol.json",
)

_FALLBACK_SOURCE_PATHS = (
    "webviews",
    "schemas",
    "scripts/cmux-next",
    "scripts/build-webviews-app.sh",
    "scripts/lib/bun-options.sh",
    "scripts/webviews_bun_version.py",
    "Resources/markdown-viewer",
    "cmux-tui/crates/acpmux/spec/acpmux-protocol.json",
    "cmux-tui/crates/cmux-github-refs",
    "cmux-tui/rust-toolchain.toml",
    ".node-version",
)

_JOB_EXTRA_PATHS: dict[str, tuple[str, ...]] = {
    "inspector": (
        "Native/OptChat/optchat-chief/inspector/index.html",
        "scripts/cmux-next/build-optchat-inspector-web.sh",
    ),
    "store-packages": (
        "scripts/cmux-next/sync-app-runtime.sh",
        "first-party-apps",
        "samples/apps",
        "Packages/macOS/CmuxNext/Sources/CmuxNextApps/Resources/AppPlatform",
    ),
}


class _PrismUnixConn(http.client.HTTPConnection):
    def __init__(self, sock_path: str, timeout: float = PRISM_IO_TIMEOUT_S) -> None:
        super().__init__("localhost", timeout=timeout)
        self._sock_path = sock_path

    def connect(self) -> None:
        sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        sock.settimeout(self.timeout)
        sock.connect(self._sock_path)
        self.sock = sock


class _PrismUnixSession:
    """Reusable HTTP/1.1 keep-alive connection over AF_UNIX to prismd (auto-reconnects once on EOF)."""

    def __init__(self, sock_path: str, timeout: float = PRISM_IO_TIMEOUT_S) -> None:
        self._sock_path = sock_path
        self._timeout = timeout
        self._conn: _PrismUnixConn | None = None

    def close(self) -> None:
        if self._conn is not None:
            try:
                self._conn.close()
            except Exception:  # noqa: BLE001
                pass
            self._conn = None

    def __enter__(self) -> "_PrismUnixSession":
        return self

    def __exit__(self, *_exc: object) -> None:
        self.close()

    def request(
        self,
        method: str,
        path: str,
        *,
        body: bytes | None = None,
        headers: dict[str, str] | None = None,
        max_read: int = 65536,
    ) -> tuple[int, bytes] | None:
        req_headers = dict(headers) if headers else {}
        req_headers.setdefault("Connection", "keep-alive")
        for attempt in range(2):
            conn = self._conn
            reused = conn is not None
            if conn is None:
                conn = _PrismUnixConn(self._sock_path, timeout=self._timeout)
                self._conn = conn
            try:
                conn.request(method, path, body=body, headers=req_headers)
                resp = conn.getresponse()
                raw = resp.read(max_read + 1)
                if len(raw) > max_read or resp.will_close:
                    self.close()
                return resp.status, raw[:max_read]
            except (
                http.client.RemoteDisconnected,
                http.client.BadStatusLine,
                http.client.CannotSendRequest,
                http.client.ResponseNotReady,
                BrokenPipeError,
                ConnectionResetError,
                EOFError,
            ):
                self.close()
                if reused and attempt == 0:
                    continue
                return None
            except Exception:  # noqa: BLE001
                self.close()
                return None
        return None



def _run_cmd(args: list[str], *, cwd: Path | None = None, input_text: str | None = None, timeout: float = 15.0) -> subprocess.CompletedProcess[str] | None:
    try:
        return subprocess.run(
            args,
            cwd=str(cwd) if cwd is not None else None,
            input=input_text,
            capture_output=True,
            text=True,
            timeout=timeout,
            check=False,
        )
    except (OSError, subprocess.SubprocessError):
        return None


def _run_cmd_bytes(args: list[str], *, cwd: Path | None = None, timeout: float = 15.0) -> subprocess.CompletedProcess[bytes] | None:
    try:
        return subprocess.run(
            args,
            cwd=str(cwd) if cwd is not None else None,
            capture_output=True,
            timeout=timeout,
            check=False,
        )
    except (OSError, subprocess.SubprocessError):
        return None


def _prism_is_disabled(env: Mapping[str, str] | None = None) -> bool:
    e = os.environ if env is None else env
    if (e.get("CMUX_PRISMD_DISABLE") or "").strip() == "1":
        return True
    if (e.get("CMUX_PRISM_DAEMON") or "").strip().lower() in ("0", "off", "false", "no"):
        return True
    if (e.get("CMUX_WEB_MATRIX_NO_PRISM_CACHE") or "").strip().lower() in ("1", "true", "yes"):
        return True
    return False


def _prism_probe_socket(path: str, timeout_s: float = PRISM_CONNECT_TIMEOUT_S) -> bool:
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


def _resolve_prismd_socket(env: Mapping[str, str] | None = None) -> str:
    if not hasattr(socket, "AF_UNIX"):
        return ""
    e = os.environ if env is None else env
    if _prism_is_disabled(e):
        return ""
    # Rule #0 (Yield-If-Set): preserve explicit PRISM_DAEMON_SOCKET, including "" as explicit disable.
    if "PRISM_DAEMON_SOCKET" in e:
        explicit = (e.get("PRISM_DAEMON_SOCKET") or "").strip()
        return explicit if (explicit and _prism_probe_socket(explicit)) else ""
    candidates: list[str] = []
    cmux_sock = (e.get("CMUX_PRISMD_SOCKET") or "").strip()
    if cmux_sock:
        candidates.append(cmux_sock)
    real_home = ""
    if pwd is not None:
        try:
            real_home = pwd.getpwuid(os.getuid()).pw_dir
        except KeyError:
            real_home = ""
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
        if _prism_probe_socket(cand):
            return cand
    return ""


def _is_overlay_rel(rel: str) -> bool:
    norm = rel.rstrip("/")
    for root in PRISM_OVERLAY_ROOTS:
        if norm == root or norm.startswith(root + "/"):
            return True
    return False


def _is_pycache_rel(rel: str) -> bool:
    parts = rel.rstrip("/").split("/")
    return "__pycache__" in parts or parts[-1].endswith((".pyc", ".pyo"))


def _repo_state(repo: Path) -> tuple[str, str] | None:
    """Return ``(head_tree_oid, overlay_digest)`` or ``None`` if dirty/invalid."""
    if not (repo / ".git").exists():
        return None
    tree_proc = _run_cmd(["git", "-C", str(repo), "rev-parse", "--verify", "-q", "HEAD^{tree}"], timeout=10.0)
    if tree_proc is None or tree_proc.returncode != 0:
        return None
    head_tree = tree_proc.stdout.strip()
    if not head_tree:
        return None

    proc = _run_cmd_bytes(
        ["git", "-C", str(repo), "status", "--porcelain", "-z", "--untracked-files=all"],
        timeout=15.0,
    )
    if proc is None or proc.returncode != 0:
        return None
    if not proc.stdout:
        return head_tree, ""

    records: dict[str, str] = {}
    tokens = proc.stdout.split(b"\0")
    idx = 0
    while idx < len(tokens):
        rec = tokens[idx]
        idx += 1
        if not rec:
            continue
        if len(rec) < 4 or rec[2:3] != b" ":
            return None
        code = rec[:2].decode("ascii", "replace")
        rel = os.fsdecode(rec[3:])
        if not _is_overlay_rel(rel):
            return None
        if code == "??" and _is_pycache_rel(rel):
            continue
        records[rel] = code
        if code[0] in ("R", "C") or code[1] in ("R", "C"):
            if idx >= len(tokens) or not tokens[idx]:
                return None
            orig = os.fsdecode(tokens[idx])
            idx += 1
            if not _is_overlay_rel(orig):
                return None
            records.setdefault(orig, code)

    if not records:
        return head_tree, ""

    try:
        repo_real = os.path.realpath(str(repo))
    except OSError:
        return None

    verified_parents: set[str] = set()
    h = hashlib.sha256()
    for rel in sorted(records):
        code = records[rel]
        parent_rel = os.path.dirname(rel)
        if parent_rel not in verified_parents:
            parent_path = os.path.join(str(repo), parent_rel) if parent_rel else str(repo)
            expected_parent = os.path.join(repo_real, parent_rel) if parent_rel else repo_real
            try:
                if os.path.exists(parent_path) and os.path.realpath(parent_path) != expected_parent:
                    return None
            except OSError:
                return None
            verified_parents.add(parent_rel)
        full = os.path.join(str(repo), rel)
        try:
            st = os.lstat(full)
        except FileNotFoundError:
            h.update(f"D\0{code}\0{rel}\0".encode("utf-8"))
            continue
        except OSError:
            return None
        if not stat.S_ISREG(st.st_mode):
            return None
        fh = hashlib.sha256()
        try:
            with open(full, "rb") as f:
                while True:
                    chunk = f.read(65536)
                    if not chunk:
                        break
                    fh.update(chunk)
        except OSError:
            return None
        h.update(f"F\0{code}\0{rel}\0{fh.hexdigest()}\0".encode("utf-8"))
    return head_tree, h.hexdigest()


def _detect_toolchain() -> dict[str, str] | None:
    bun_proc = _run_cmd(["bun", "--version"], timeout=5.0)
    if bun_proc is None or bun_proc.returncode != 0:
        return None
    bun_ver = bun_proc.stdout.strip().splitlines()[0].strip() if bun_proc.stdout.strip() else ""
    if not _BUN_SEMVER_RE.match(bun_ver):
        return None

    node_proc = _run_cmd(["node", "--version"], timeout=5.0)
    if node_proc is None or node_proc.returncode != 0:
        return None
    node_ver = node_proc.stdout.strip().splitlines()[0].strip() if node_proc.stdout.strip() else ""
    if not _NODE_SEMVER_RE.match(node_ver):
        return None

    return {
        "bun": bun_ver,
        "node": node_ver,
        "os": platform.system().lower(),
        "arch": platform.machine().lower(),
    }


def _batch_git_oids(repo: Path, paths: Iterable[str]) -> dict[str, str] | None:
    unique = sorted(set(paths))
    if not unique:
        return {}
    specs = "\n".join(f"HEAD:{p}" for p in unique) + "\n"
    proc = _run_cmd(
        ["git", "-C", str(repo), "cat-file", "--batch-check=%(objecttype) %(objectname)"],
        input_text=specs,
        timeout=15.0,
    )
    if proc is None or proc.returncode != 0:
        return None
    lines = proc.stdout.splitlines()
    if len(lines) != len(unique):
        return None
    out: dict[str, str] = {}
    for p, line in zip(unique, lines):
        if line.endswith(" missing"):
            out[p] = "missing"
        else:
            parts = line.split()
            if len(parts) < 2:
                return None
            out[p] = f"{parts[0]}:{parts[1]}"
    return out


def _web_bundle_source_key(repo: Path, oids: dict[str, str]) -> str | None:
    key_script = repo / "scripts" / "cmux-next" / "web-bundle-key.py"
    if key_script.is_file():
        proc = _run_cmd([sys.executable, "-I", str(key_script), str(repo), "--source"], timeout=20.0)
        if proc is not None and proc.returncode == 0:
            val = proc.stdout.strip().splitlines()[-1].strip() if proc.stdout.strip() else ""
            if val:
                return f"wbk:{val}"
        # If web-bundle-key.py is present in the repo but failed, fail closed!
        return None

    # Fallback for repositories without scripts/cmux-next/web-bundle-key.py.
    xcstrings_proc = _run_cmd(["git", "-C", str(repo), "ls-files", "-s", "--", "*.xcstrings"], timeout=10.0)
    if xcstrings_proc is None or xcstrings_proc.returncode != 0:
        return None
    doc = {
        "paths": [[p, oids.get(p, "missing")] for p in sorted(_FALLBACK_SOURCE_PATHS)],
        "xcstrings": hashlib.sha256(xcstrings_proc.stdout.encode("utf-8")).hexdigest(),
    }
    return "fallback:" + hashlib.sha256(json.dumps(doc, sort_keys=True, separators=(",", ":")).encode("utf-8")).hexdigest()


def _compute_job_digests(
    repo: Path,
    jobs: list[tuple[str, str]],
    overlay_digest: str,
    *,
    allow_bundles: bool,
) -> dict[str, str] | None:
    toolchain = _detect_toolchain()
    if toolchain is None:
        return None

    all_paths: set[str] = set(_COMMON_MATRIX_PATHS)
    if not (repo / "scripts" / "cmux-next" / "web-bundle-key.py").is_file():
        all_paths.update(_FALLBACK_SOURCE_PATHS)
    for name, _cmd in jobs:
        all_paths.update(_JOB_EXTRA_PATHS.get(name, ()))

    oids = _batch_git_oids(repo, all_paths)
    if oids is None:
        return None
    if oids.get("webviews/package.json", "missing") == "missing" or oids.get("webviews/bun.lock", "missing") == "missing":
        return None

    source_key = _web_bundle_source_key(repo, oids)
    if not source_key:
        return None

    common_sigs = [[p, oids.get(p, "missing")] for p in sorted(_COMMON_MATRIX_PATHS)]
    digests: dict[str, str] = {}
    for name, cmd in jobs:
        if not allow_bundles and name in _SIDE_EFFECT_JOBS:
            continue
        extra_sigs = [[p, oids.get(p, "missing")] for p in sorted(_JOB_EXTRA_PATHS.get(name, ()))]
        doc = {
            "schema": PRISM_AC_SCHEMA,
            "job": name,
            "cmd": cmd,
            "source_key": source_key,
            "common": common_sigs,
            "extra": extra_sigs,
            "overlay": overlay_digest,
            "toolchain": toolchain,
        }
        digests[name] = hashlib.sha256(json.dumps(doc, sort_keys=True, separators=(",", ":")).encode("utf-8")).hexdigest()
    return digests


def _prism_ac_has(
    sock_path: str,
    digests: list[str],
    *,
    session: _PrismUnixSession | None = None,
) -> set[str]:
    present: set[str] = set()
    if not digests:
        return present
    own_session = _PrismUnixSession(sock_path, timeout=PRISM_IO_TIMEOUT_S) if session is None else None
    active = session if session is not None else own_session
    try:
        for start in range(0, len(digests), PRISM_HAS_BATCH_SIZE):
            chunk = digests[start : start + PRISM_HAS_BATCH_SIZE]
            keys = [f"{PRISM_AC_SCOPE}/{d}" for d in chunk]
            body = json.dumps({"keys": keys}, separators=(",", ":")).encode("utf-8")
            res = active.request(
                "POST",
                "/v1/ac/has",
                body=body,
                headers={"Content-Type": "application/json", "Content-Length": str(len(body))},
                max_read=2 * 1024 * 1024,
            )
            if res is None or res[0] != 200:
                continue
            try:
                data = json.loads(res[1].decode("utf-8"))
            except ValueError:
                continue
            found = data.get("present") if isinstance(data, dict) else None
            if not isinstance(found, list):
                continue
            prefix = f"{PRISM_AC_SCOPE}/"
            for item in found:
                if isinstance(item, str) and item.startswith(prefix):
                    present.add(item[len(prefix) :])
        return present
    finally:
        if own_session is not None:
            own_session.close()


def _prism_ac_get(
    sock_path: str,
    digest_hex: str,
    expected_job: str,
    expected_overlay: str,
    *,
    session: _PrismUnixSession | None = None,
) -> bool:
    own_session = _PrismUnixSession(sock_path, timeout=PRISM_IO_TIMEOUT_S) if session is None else None
    active = session if session is not None else own_session
    try:
        res = active.request(
            "GET",
            f"/v1/ac/{PRISM_AC_SCOPE}/{digest_hex}",
            max_read=PRISM_MAX_BODY_BYTES + 1024,
        )
        if res is None or res[0] != 200:
            return False
        data = json.loads(res[1].decode("utf-8"))
        return (
            isinstance(data, dict)
            and data.get("schema") == PRISM_AC_SCHEMA
            and data.get("job") == expected_job
            and (data.get("overlay") or "") == expected_overlay
            and data.get("ok") is True
        )
    except (OSError, http.client.HTTPException, ValueError):
        return False
    finally:
        if own_session is not None:
            own_session.close()


def _prism_ac_put(
    sock_path: str,
    digest_hex: str,
    job_name: str,
    overlay_digest: str,
    *,
    session: _PrismUnixSession | None = None,
) -> bool:
    body = json.dumps(
        {
            "schema": PRISM_AC_SCHEMA,
            "job": job_name,
            "overlay": overlay_digest,
            "ok": True,
        },
        sort_keys=True,
        separators=(",", ":"),
    ).encode("utf-8")
    if len(body) > PRISM_MAX_BODY_BYTES:
        return False
    own_session = _PrismUnixSession(sock_path, timeout=PRISM_IO_TIMEOUT_S) if session is None else None
    active = session if session is not None else own_session
    try:
        res = active.request(
            "PUT",
            f"/v1/ac/{PRISM_AC_SCOPE}/{digest_hex}",
            body=body,
            headers={
                "Content-Type": "application/json",
                "Content-Length": str(len(body)),
                "X-Prism-TTL-Seconds": str(PRISM_AC_TTL_S),
            },
            max_read=4096,
        )
        return res is not None and 200 <= res[0] < 300
    except (OSError, http.client.HTTPException):
        return False
    finally:
        if own_session is not None:
            own_session.close()


def cmd_check(
    repo: Path,
    state_path: Path,
    hits_out: Path,
    jobs: list[tuple[str, str]],
    *,
    allow_bundles: bool,
    no_prism_cache: bool = False,
    env: Mapping[str, str] | None = None,
) -> int:
    e = os.environ if env is None else env
    if no_prism_cache or not jobs:
        return 0
    sock_path = _resolve_prismd_socket(e)
    if not sock_path:
        return 0
    st = _repo_state(repo)
    if st is None:
        return 0
    head_tree, overlay_digest = st

    digests = _compute_job_digests(repo, jobs, overlay_digest, allow_bundles=allow_bundles)
    if not digests:
        return 0

    try:
        state_path.write_text(
            json.dumps(
                {
                    "schema": PRISM_AC_SCHEMA,
                    "head_tree": head_tree,
                    "overlay": overlay_digest,
                    "digests": digests,
                },
                sort_keys=True,
                separators=(",", ":"),
            ),
            encoding="utf-8",
        )
    except OSError:
        pass

    ordered_names = [name for name, _cmd in jobs if name in digests]
    with _PrismUnixSession(sock_path, timeout=PRISM_IO_TIMEOUT_S) as session:
        present = _prism_ac_has(sock_path, [digests[n] for n in ordered_names], session=session)
        if not present:
            return 0
        hits = [
            n
            for n in ordered_names
            if digests[n] in present and _prism_ac_get(sock_path, digests[n], n, overlay_digest, session=session)
        ]
    if hits:
        hits_out.write_text("".join(n + "\n" for n in hits), encoding="utf-8")
    return 0


def cmd_record(
    repo: Path,
    state_path: Path,
    passed_jobs: list[str],
    *,
    no_prism_cache: bool = False,
    env: Mapping[str, str] | None = None,
) -> int:
    e = os.environ if env is None else env
    if no_prism_cache or not passed_jobs or not state_path.is_file():
        return 0
    sock_path = _resolve_prismd_socket(e)
    if not sock_path:
        return 0
    try:
        state = json.loads(state_path.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return 0
    if not isinstance(state, dict) or state.get("schema") != PRISM_AC_SCHEMA:
        return 0
    expected_tree = state.get("head_tree")
    expected_overlay = state.get("overlay")
    digests = state.get("digests")
    if not isinstance(expected_tree, str) or not isinstance(expected_overlay, str) or not isinstance(digests, dict):
        return 0

    current = _repo_state(repo)
    if current is None or current != (expected_tree, expected_overlay):
        return 0

    seen: set[str] = set()
    with _PrismUnixSession(sock_path, timeout=PRISM_IO_TIMEOUT_S) as session:
        for name in passed_jobs:
            if name in seen:
                continue
            seen.add(name)
            dig = digests.get(name)
            if isinstance(dig, str) and dig:
                _prism_ac_put(sock_path, dig, name, expected_overlay, session=session)
    return 0


def _parse_job_specs(raw_specs: list[str]) -> list[tuple[str, str]]:
    out: list[tuple[str, str]] = []
    for item in raw_specs:
        if "=" not in item:
            continue
        name, cmd = item.split("=", 1)
        if name:
            out.append((name, cmd))
    return out


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="prismd L1 Action Cache helper for web-bundle-matrix.sh")
    sub = parser.add_subparsers(dest="cmd", required=True)

    p_check = sub.add_parser("check")
    p_check.add_argument("--repo", required=True, type=Path)
    p_check.add_argument("--state", required=True, type=Path)
    p_check.add_argument("--hits-out", required=True, type=Path)
    p_check.add_argument("--job", action="append", default=[], metavar="NAME=CMD")
    p_check.add_argument("--allow-bundles", action="store_true")
    p_check.add_argument("--no-prism-cache", action="store_true")

    p_rec = sub.add_parser("record")
    p_rec.add_argument("--repo", required=True, type=Path)
    p_rec.add_argument("--state", required=True, type=Path)
    p_rec.add_argument("--passed", nargs="+", default=[])
    p_rec.add_argument("--no-prism-cache", action="store_true")

    args = parser.parse_args(argv)
    if args.cmd == "check":
        return cmd_check(
            args.repo,
            args.state,
            args.hits_out,
            _parse_job_specs(args.job),
            allow_bundles=args.allow_bundles,
            no_prism_cache=args.no_prism_cache,
        )
    if args.cmd == "record":
        return cmd_record(
            args.repo,
            args.state,
            list(args.passed),
            no_prism_cache=args.no_prism_cache,
        )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
