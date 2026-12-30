#!/usr/bin/env python3
"""Fail-open cross-commit prismd L1 Action Cache for run-webviews-tests.sh.

Two strictly sound cache tiers per webviews test file (relative to webviews/):
  1. ``graph-closed``: for tests proven by ``webviews_affected.Selector`` to have no
     untracked dynamic/fs/browser/Vite/spawn edges (not in ``sel.always`` or
     ``sel.gallery``) and no PR-diff/annotation markers. Keyed on the test file's
     exact transitive import closure + preload closure + global webviews config/lock
     files + runner scripts + ci-stable overlay digest + bun/OS/arch/env identity.
     Survives commits touching unrelated repo files OR unrelated webviews files!
  2. ``repo-tree``: for ``always``/``gallery``/browser/Vite tests (or when the graph
     selector is unavailable), still strictly excluding any PR-diff/annotation test.
     Keyed on the full git ``HEAD^{tree}`` OID + ci-stable overlay digest + bun/OS/
     arch/browser/env identity. Survives merges, rebases, retries, and base replays.

Strict fail-closed invariants:
  - Never caches dirty working trees (only ci-stable overlay roots ``scripts/ci`` and
    ``tests`` are hashed into ``overlay_digest``; any other dirty/untracked path or
    symlink disables caching).
  - Requires a valid ``HEAD``, tracked ``webviews/package.json`` and ``webviews/bun.lock``,
    and a real semver ``bun --version`` (prevents interference with synthetic fake-bun
    test harnesses).
  - Never caches tests referencing ``prScope``, ``CMUX_PR_CHANGED_FILES``,
    ``CMUX_PR_BASE``, ``CI_PR_BASE_REF``, ``::warning``, ``::notice``, ``git diff``,
    ``git log``, ``HEAD^1``, or ``HEAD~1`` in their file or import closure.
  - Never records failed, timed-out, retry-only, ran-none, or warning/notice-emitting
    runs. Re-verifies ``HEAD^{tree}`` and ``overlay_digest`` before every PUT.
  - Honors Rule #0 (Yield-If-Set on ``PRISM_DAEMON_SOCKET``, including ``""``),
    ``CMUX_PRISMD_DISABLE=1``, ``CMUX_PRISM_DAEMON=0|off|false|no``,
    ``CMUX_WEB_TEST_NO_PRISM_CACHE=1``, and ``--no-prism-cache``.
  - Strictly fail-open on any daemon/socket/HTTP/payload error; caps PUT bodies
    below prismd's 65,536-byte limit using zlib compression.
"""
from __future__ import annotations

import argparse
import base64
from concurrent.futures import ThreadPoolExecutor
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
import threading
import sys
from typing import Collection, Iterable, Mapping
import zlib

try:
    import pwd
except ImportError:  # Windows
    pwd = None

SCRIPT_DIR = Path(__file__).resolve().parent
if str(SCRIPT_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPT_DIR))

PRISM_AC_SCOPE = "ci-webviews-tests"
PRISM_AC_SCHEMA = "cmux-webviews-test-pass/v1"
PRISM_AC_TTL_S = 604800
PRISM_CONNECT_TIMEOUT_S = 0.5
PRISM_IO_TIMEOUT_S = 2.0
PRISM_HAS_BATCH_SIZE = 256
PRISM_MAX_PAYLOAD_BYTES = 60000
PRISM_MAX_DECOMPRESSED_BYTES = 4 * 1024 * 1024
PRISM_DEFAULT_SOCKET = "/run/cmux-prismd/prismd.sock"
PRISM_OVERLAY_ROOTS = ("scripts/ci", "tests")

_SEMVER_RE = re.compile(r"^\d+\.\d+\.\d+(?:[-+][0-9A-Za-z.-]+)?$")
_ANSI_RE = re.compile(r"\x1b\[[0-9;]*m")
_PASS_LINE_RE = re.compile(r"^\(pass\)\s+")
_FAIL_LINE_RE = re.compile(r"^\(fail\)\s+")
_RAN_RE = re.compile(r"^Ran\s+(\d+)\s+tests?\s+across\s+(\d+)\s+files?\.")
_ANNOTATION_RE = re.compile(r"^::(warning|notice)( |::)")
_UNSAFE_TEST_RE = re.compile(
    r"\bprScope\b"
    r"|\bCMUX_PR_CHANGED_FILES\b"
    r"|\bCMUX_PR_BASE\b"
    r"|\bCI_PR_BASE_REF\b"
    r"|::(?:warning|notice)(?:\s|::)"
    r"|\bgit\s+(?:diff|log|rev-list|merge-base)\b"
    r"|\bHEAD(?:\^1|~1)\b"
)

_GLOBAL_RUNNER_SCRIPTS = (
    "scripts/ci/run-webviews-tests.sh",
    "scripts/ci/webviews_prism_cache.py",
    "scripts/ci/webviews_affected.py",
    "scripts/ci/focused_tests.py",
    "scripts/ci/webviews_test_results.py",
    "scripts/ci/webviews_test_shards.py",
)
_WEBVIEWS_OVERLAY_SCRIPTS = frozenset(
    _GLOBAL_RUNNER_SCRIPTS
    + (
        "scripts/ci/ci_process_tree.py",
        "scripts/ci/ensure-web-bundles.sh",
        "scripts/ci/hashlib.sh",
    )
)

_GLOBAL_WEBVIEW_CONFIGS = (
    "webviews/package.json",
    "webviews/bun.lock",
    "webviews/bunfig.toml",
    "webviews/reactCompiler.mjs",
)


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


class _PrismUnixSessionPool:
    """Thread-safe pool of per-thread HTTP/1.1 keep-alive sessions over AF_UNIX."""

    def __init__(self, sock_path: str, timeout: float = PRISM_IO_TIMEOUT_S) -> None:
        self._sock_path = sock_path
        self._timeout = timeout
        self._local = threading.local()
        self._lock = threading.Lock()
        self._sessions: list[_PrismUnixSession] = []

    def get(self) -> _PrismUnixSession:
        sess = getattr(self._local, "session", None)
        if sess is None:
            sess = _PrismUnixSession(self._sock_path, timeout=self._timeout)
            self._local.session = sess
            with self._lock:
                self._sessions.append(sess)
        return sess

    def close_all(self) -> None:
        with self._lock:
            sessions = list(self._sessions)
            self._sessions.clear()
        for sess in sessions:
            sess.close()

    def __enter__(self) -> "_PrismUnixSessionPool":
        return self

    def __exit__(self, *_exc: object) -> None:
        self.close_all()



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
    if (e.get("CMUX_WEB_TEST_NO_PRISM_CACHE") or "").strip().lower() in ("1", "true", "yes"):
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


def _repo_state(
    repo: Path,
    *,
    relevant_paths: Collection[str] | None = _WEBVIEWS_OVERLAY_SCRIPTS,
) -> tuple[str, str] | None:
    """Return ``(head_tree_oid, overlay_digest)`` or ``None`` if repo is dirty/invalid.

    ``overlay_digest`` is ``""`` when clean (or when only unrelated overlay files are dirty
    under ``relevant_paths``), or a sha256 digest when ONLY ci-stable overlay roots
    (``scripts/ci``, ``tests``) have modified/untracked/deleted regular files (no symlinks).
    """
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

    relevant_set = None if relevant_paths is None else frozenset(relevant_paths)
    verified_parents: set[str] = set()
    hashed_any = False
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
        in_scope = relevant_set is None or rel in relevant_set
        try:
            st = os.lstat(full)
        except FileNotFoundError:
            if in_scope:
                hashed_any = True
                h.update(f"D\0{code}\0{rel}\0".encode("utf-8"))
            continue
        except OSError:
            return None
        if not stat.S_ISREG(st.st_mode):
            return None
        if not in_scope:
            continue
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
        hashed_any = True
        h.update(f"F\0{code}\0{rel}\0{fh.hexdigest()}\0".encode("utf-8"))
    return head_tree, (h.hexdigest() if hashed_any else "")


def _detect_bun_version() -> str | None:
    proc = _run_cmd(["bun", "--version"], timeout=5.0)
    if proc is None or proc.returncode != 0:
        return None
    ver = proc.stdout.strip().splitlines()[0].strip() if proc.stdout.strip() else ""
    if not _SEMVER_RE.match(ver):
        return None
    return ver


def _detect_chrome_version(env: Mapping[str, str]) -> str:
    shell_bin = (env.get("CMUX_CHROME_HEADLESS_SHELL") or "").strip()
    cands = [c for c in (shell_bin, "google-chrome", "chromium", "chromium-browser") if c]
    for cand in cands:
        proc = _run_cmd([cand, "--version"], timeout=3.0)
        if proc is not None and proc.returncode == 0 and proc.stdout.strip():
            return proc.stdout.strip().splitlines()[0].strip()[:120]
    return ""


def _runtime_identities(env: Mapping[str, str], *, include_browser_probe: bool) -> tuple[dict[str, object], dict[str, object]] | None:
    bun_ver = _detect_bun_version()
    if not bun_ver:
        return None
    sys_name = platform.system().lower()
    arch = platform.machine().lower()
    ci_on = (env.get("CI") or "").strip() == "true"
    gha_on = (env.get("GITHUB_ACTIONS") or "").strip() == "true"
    step_key = (env.get("CMUX_CI_STEP_KEY") or "").strip()
    browser_lane_on = (env.get("CMUX_BROWSER_TESTS") or "").strip() == "1" or (ci_on and not step_key)
    if not gha_on and sys_name == "darwin":
        browser_lane_on = False

    core: dict[str, object] = {
        "bun": bun_ver,
        "os": sys_name,
        "arch": arch,
        "ci": 1 if ci_on else 0,
        "gha": 1 if gha_on else 0,
        "browser_lane": 1 if browser_lane_on else 0,
        "style_guards": (env.get("CMUX_NEXT_STYLE_GUARDS") or "").strip(),
        "node_env": (env.get("NODE_ENV") or "").strip(),
        "tz": (env.get("TZ") or "").strip(),
        "lc_all": (env.get("LC_ALL") or "").strip(),
        "lang": (env.get("LANG") or "").strip(),
        "skip_unlaunchable": 1 if (env.get("CMUX_BROWSER_SKIP_UNLAUNCHABLE") or "").strip() == "1" else 0,
    }
    full = dict(core)
    full["playwright_path"] = (env.get("PLAYWRIGHT_BROWSERS_PATH") or "").strip()
    full["chrome_headless_shell"] = (env.get("CMUX_CHROME_HEADLESS_SHELL") or "").strip()
    if include_browser_probe and browser_lane_on:
        full["chrome_version"] = _detect_chrome_version(env)
    return core, full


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
            continue
        parts = line.split()
        if len(parts) >= 2:
            out[p] = f"{parts[0]}:{parts[1]}"
    return out


def _read_text_safe(path: Path) -> str | None:
    try:
        return path.read_text(encoding="utf-8", errors="replace")
    except OSError:
        return None


def _load_selector(repo: Path):
    try:
        import webviews_affected as wa  # type: ignore

        return wa.Selector(repo)
    except Exception:
        return None


def _compute_file_entries(
    repo: Path,
    rel_files: list[str],
    head_tree: str,
    overlay_digest: str,
    env: Mapping[str, str],
) -> dict[str, dict[str, str]] | None:
    """Compute ``{rel: {"digest": hex64, "tier": "graph-closed"|"repo-tree"}}``."""
    sel = _load_selector(repo)

    # First identify tsconfig*.json files under webviews/ from git ls-tree (fast, HEAD-only).
    tsconfig_paths: list[str] = []
    ls_proc = _run_cmd(["git", "-C", str(repo), "ls-tree", "--name-only", "HEAD:webviews"], timeout=10.0)
    if ls_proc is None or ls_proc.returncode != 0:
        return None
    for entry in ls_proc.stdout.splitlines():
        name = entry.strip()
        if name.startswith("tsconfig") and name.endswith(".json"):
            tsconfig_paths.append(f"webviews/{name}")

    # Classify files into Tier 1 (graph-closed) vs Tier 2 (repo-tree) vs unsafe.
    tier1_closures: dict[str, set[str]] = {}
    tier2_files: list[str] = []
    all_needed_paths: set[str] = set(_GLOBAL_WEBVIEW_CONFIGS) | set(tsconfig_paths) | set(_GLOBAL_RUNNER_SCRIPTS)

    preload_set: set[str] = set()
    preload_unsafe = False
    if sel is not None:
        raw_preload = set(getattr(sel, "preload", set()) or set())
        preload_set = {p for p in raw_preload if p in sel.text or (repo / p).is_file()}
        all_needed_paths.update(preload_set)
        for p in preload_set:
            txt = sel.text.get(p)
            if txt is None:
                txt = _read_text_safe(repo / p)
            if txt is None or _UNSAFE_TEST_RE.search(txt):
                preload_unsafe = True
                break

    text_unsafe_cache: dict[str, bool] = {}

    def is_path_unsafe(repo_rel: str) -> bool:
        cached = text_unsafe_cache.get(repo_rel)
        if cached is not None:
            return cached
        txt = sel.text.get(repo_rel) if sel is not None else None
        if txt is None:
            txt = _read_text_safe(repo / repo_rel)
        bad = txt is None or bool(_UNSAFE_TEST_RE.search(txt))
        text_unsafe_cache[repo_rel] = bad
        return bad

    for rel in rel_files:
        repo_rel = f"webviews/{rel}"
        all_needed_paths.add(repo_rel)
        if is_path_unsafe(repo_rel):
            continue
        if (
            sel is not None
            and not preload_unsafe
            and repo_rel in sel.graph.tests
            and repo_rel not in sel.always
            and repo_rel not in sel.gallery
        ):
            closure = set(sel.closure(repo_rel))
            closure.add(repo_rel)
            if any(is_path_unsafe(p) for p in closure):
                continue
            tier1_closures[rel] = closure
            all_needed_paths.update(closure)
        else:
            # For Tier 2, still inspect static closure (when selector available) to exclude diff/annotation tests.
            if sel is not None and repo_rel in sel.graph.tests:
                closure = set(sel.closure(repo_rel))
                if any(is_path_unsafe(p) for p in closure):
                    continue
            tier2_files.append(rel)

    oids = _batch_git_oids(repo, all_needed_paths)
    if oids is None:
        return None
    # Require tracked webviews/package.json and webviews/bun.lock in HEAD (fail-closed on toy repos).
    if "webviews/package.json" not in oids or "webviews/bun.lock" not in oids:
        return None

    runtimes = _runtime_identities(env, include_browser_probe=bool(tier2_files))
    if runtimes is None:
        return None
    core_rt, full_rt = runtimes

    global_paths = sorted(set(_GLOBAL_WEBVIEW_CONFIGS) | set(tsconfig_paths) | preload_set | set(_GLOBAL_RUNNER_SCRIPTS))
    global_sigs = [[p, oids.get(p, "missing")] for p in global_paths]
    global_digest = hashlib.sha256(
        json.dumps(global_sigs, sort_keys=True, separators=(",", ":")).encode("utf-8")
    ).hexdigest()

    entries: dict[str, dict[str, str]] = {}
    for rel, closure in tier1_closures.items():
        if any(p not in oids for p in closure):
            continue
        closure_sigs = [[p, oids[p]] for p in sorted(closure)]
        doc = {
            "schema": PRISM_AC_SCHEMA,
            "tier": "graph-closed",
            "test": rel,
            "closure": closure_sigs,
            "global": global_digest,
            "overlay": overlay_digest,
            "runtime": core_rt,
        }
        dig = hashlib.sha256(json.dumps(doc, sort_keys=True, separators=(",", ":")).encode("utf-8")).hexdigest()
        entries[rel] = {"digest": dig, "tier": "graph-closed"}

    for rel in tier2_files:
        repo_rel = f"webviews/{rel}"
        if repo_rel not in oids:
            continue
        doc = {
            "schema": PRISM_AC_SCHEMA,
            "tier": "repo-tree",
            "test": rel,
            "head_tree": head_tree,
            "overlay": overlay_digest,
            "runtime": full_rt,
        }
        dig = hashlib.sha256(json.dumps(doc, sort_keys=True, separators=(",", ":")).encode("utf-8")).hexdigest()
        entries[rel] = {"digest": dig, "tier": "repo-tree"}

    return entries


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


def _decompress_bounded(b64_text: str) -> str | None:
    try:
        raw = base64.b64decode(b64_text.encode("ascii"), validate=True)
        decomp = zlib.decompressobj()
        out = decomp.decompress(raw, PRISM_MAX_DECOMPRESSED_BYTES + 1)
        if len(out) > PRISM_MAX_DECOMPRESSED_BYTES or decomp.unconsumed_tail:
            return None
        tail = decomp.flush()
        if len(out) + len(tail) > PRISM_MAX_DECOMPRESSED_BYTES:
            return None
        return (out + tail).decode("utf-8")
    except (ValueError, zlib.error, UnicodeDecodeError):
        return None


def _prism_ac_get(
    sock_path: str,
    digest_hex: str,
    expected_test: str,
    expected_tier: str,
    expected_overlay: str,
    *,
    session: _PrismUnixSession | None = None,
) -> str | None:
    own_session = _PrismUnixSession(sock_path, timeout=PRISM_IO_TIMEOUT_S) if session is None else None
    active = session if session is not None else own_session
    try:
        res = active.request(
            "GET",
            f"/v1/ac/{PRISM_AC_SCOPE}/{digest_hex}",
            max_read=PRISM_MAX_PAYLOAD_BYTES + 8192,
        )
        if res is None or res[0] != 200:
            return None
        data = json.loads(res[1].decode("utf-8"))
        if not isinstance(data, dict):
            return None
        if (
            data.get("schema") != PRISM_AC_SCHEMA
            or data.get("test") != expected_test
            or data.get("tier") != expected_tier
            or (data.get("overlay") or "") != expected_overlay
            or data.get("result") != "PASS"
        ):
            return None
        log_z = data.get("log_z")
        if not isinstance(log_z, str) or not log_z:
            return None
        return _decompress_bounded(log_z)
    except (OSError, http.client.HTTPException, ValueError):
        return None
    finally:
        if own_session is not None:
            own_session.close()


def _prism_ac_put(
    sock_path: str,
    digest_hex: str,
    test_rel: str,
    tier: str,
    overlay_digest: str,
    canonical_log: str,
    *,
    session: _PrismUnixSession | None = None,
) -> bool:
    comp = zlib.compress(canonical_log.encode("utf-8"), level=6)
    payload = {
        "schema": PRISM_AC_SCHEMA,
        "test": test_rel,
        "tier": tier,
        "overlay": overlay_digest,
        "result": "PASS",
        "log_z": base64.b64encode(comp).decode("ascii"),
    }
    body = json.dumps(payload, separators=(",", ":")).encode("utf-8")
    if len(body) > PRISM_MAX_PAYLOAD_BYTES:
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


def extract_canonical_pass_log(log_path: Path, test_rel: str) -> str | None:
    """Extract a compact canonical bun pass log for ``test_rel`` (works for both --one and --batch logs).

    Returns ``None`` (fail-closed) if the log contains workflow annotations, fail lines,
    or zero passing test evidence.
    """
    try:
        raw_text = log_path.read_text(encoding="utf-8", errors="replace")
    except OSError:
        return None
    lines = [_ANSI_RE.sub("", line).rstrip("\r") for line in raw_text.splitlines()]
    if any(_ANNOTATION_RE.match(line) for line in lines):
        return None

    # Detect whether this is a multi-file batch log (pure-batch-XXXX.log or multiple file headers).
    file_headers: list[tuple[int, str]] = []
    for idx, line in enumerate(lines):
        stripped = line.strip()
        if stripped.startswith("::group::"):
            stripped = stripped[len("::group::") :].strip()
        if stripped.endswith(":"):
            cand = stripped[:-1]
            if cand.startswith("./"):
                cand = cand[2:]
            if "/" in cand or cand.endswith((".ts", ".tsx", ".js", ".jsx", ".mjs")):
                file_headers.append((idx, cand))

    unique_headers = {h for _, h in file_headers}
    is_multi_file = len(unique_headers) > 1 or log_path.name.startswith("pure-batch-")

    pass_lines: list[str] = []
    ran_line: str | None = None

    if is_multi_file:
        active: str | None = None
        for line in lines:
            stripped = line.strip()
            if _FAIL_LINE_RE.match(stripped):
                return None
            if _RAN_RE.match(stripped):
                active = None
                continue
            hdr = stripped[len("::group::") :].strip() if stripped.startswith("::group::") else stripped
            if hdr.endswith(":"):
                cand = hdr[:-1]
                if cand.startswith("./"):
                    cand = cand[2:]
                if cand in unique_headers:
                    active = cand
                    continue
            if active == test_rel and _PASS_LINE_RE.match(stripped):
                pass_lines.append(stripped)
        if not pass_lines:
            return None
        n = len(pass_lines)
        unit = "test" if n == 1 else "tests"
        ran_line = f"Ran {n} {unit} across 1 file."
    else:
        for line in lines:
            stripped = line.strip()
            if _FAIL_LINE_RE.match(stripped):
                return None
            if _PASS_LINE_RE.match(stripped):
                pass_lines.append(stripped)
            elif _RAN_RE.match(stripped):
                m = _RAN_RE.match(stripped)
                if m and int(m.group(1)) > 0:
                    ran_line = stripped
        if not pass_lines and ran_line is None:
            return None
        if ran_line is None:
            n = len(pass_lines)
            unit = "test" if n == 1 else "tests"
            ran_line = f"Ran {n} {unit} across 1 file."

    out_lines = [f"{test_rel}:"]
    out_lines.extend(pass_lines)
    p_count = len(pass_lines)
    if p_count > 0:
        out_lines.append("")
        out_lines.append(f" {p_count} pass")
        out_lines.append(" 0 fail")
    out_lines.append(ran_line)
    return "\n".join(out_lines) + "\n"


def cmd_check(
    repo: Path,
    files_path: Path,
    state_path: Path,
    hits_summary_path: Path,
    hits_list_path: Path,
    log_dir: Path,
    *,
    env: Mapping[str, str] | None = None,
    no_prism_cache: bool = False,
) -> int:
    e = os.environ if env is None else env
    if no_prism_cache:
        return 0
    sock_path = _resolve_prismd_socket(e)
    if not sock_path:
        return 0
    repo_st = _repo_state(repo)
    if repo_st is None:
        return 0
    head_tree, overlay_digest = repo_st

    try:
        raw_files = files_path.read_bytes()
    except OSError:
        return 0
    listed = [item.decode("utf-8") for item in raw_files.split(b"\0") if item]
    if not listed:
        return 0

    entries = _compute_file_entries(repo, listed, head_tree, overlay_digest, e)
    if not entries:
        return 0

    # Save state for record() even on 0 hits.
    state_doc = {
        "schema": PRISM_AC_SCHEMA,
        "head_tree": head_tree,
        "overlay": overlay_digest,
        "files": entries,
    }
    try:
        state_path.write_text(json.dumps(state_doc, separators=(",", ":")), encoding="utf-8")
    except OSError:
        pass

    digests = [entries[rel]["digest"] for rel in listed if rel in entries]
    verified: dict[str, str] = {}
    with _PrismUnixSessionPool(sock_path, timeout=PRISM_IO_TIMEOUT_S) as session_pool:
        present = _prism_ac_has(sock_path, digests, session=session_pool.get())
        if not present:
            return 0

        hit_candidates = [rel for rel in listed if rel in entries and entries[rel]["digest"] in present]
        if not hit_candidates:
            return 0

        def _fetch(rel: str) -> tuple[str, str | None]:
            info = entries[rel]
            return rel, _prism_ac_get(
                sock_path, info["digest"], rel, info["tier"], overlay_digest, session=session_pool.get()
            )

        if len(hit_candidates) > 1:
            with ThreadPoolExecutor(max_workers=min(8, len(hit_candidates))) as pool:
                for rel, log_text in pool.map(_fetch, hit_candidates):
                    if log_text:
                        verified[rel] = log_text
        else:
            rel, log_text = _fetch(hit_candidates[0])
            if log_text:
                verified[rel] = log_text

    if not verified:
        return 0

    log_dir.mkdir(parents=True, exist_ok=True)
    summary_lines: list[str] = []
    hit_names: list[str] = []
    remaining: list[str] = []
    hit_idx = 0
    for rel in listed:
        log_text = verified.get(rel)
        if log_text is not None:
            hit_idx += 1
            safe_slug = re.sub(r"[^A-Za-z0-9._-]+", "_", rel)[-80:]
            log_file = log_dir / f"prism-{hit_idx:04d}-{safe_slug}.log"
            try:
                log_file.write_text(log_text, encoding="utf-8")
            except OSError:
                remaining.append(rel)
                continue
            summary_lines.append(f"PASS {rel} {log_file}\n")
            hit_names.append(rel + "\n")
        else:
            remaining.append(rel)

    if hit_names:
        hits_summary_path.write_text("".join(summary_lines), encoding="utf-8")
        hits_list_path.write_text("".join(hit_names), encoding="utf-8")
        files_path.write_bytes(b"".join(name.encode("utf-8") + b"\0" for name in remaining))
    return 0


def cmd_record(
    repo: Path,
    state_path: Path,
    summary_path: Path,
    retry_passed_path: Path | None,
    ran_none_path: Path | None,
    already_hit_path: Path | None,
    *,
    env: Mapping[str, str] | None = None,
    no_prism_cache: bool = False,
) -> int:
    e = os.environ if env is None else env
    if no_prism_cache or not state_path.is_file() or not summary_path.is_file():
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
    entries = state.get("files")
    if not isinstance(expected_tree, str) or not isinstance(expected_overlay, str) or not isinstance(entries, dict):
        return 0

    current = _repo_state(repo)
    if current is None or current != (expected_tree, expected_overlay):
        return 0

    excluded: set[str] = set()
    if retry_passed_path is not None and retry_passed_path.is_file():
        try:
            for line in retry_passed_path.read_text(encoding="utf-8").splitlines():
                name = line.strip().split(" (first run:", 1)[0].strip()
                if name:
                    excluded.add(name)
        except OSError:
            pass
    if ran_none_path is not None and ran_none_path.is_file():
        try:
            for line in ran_none_path.read_text(encoding="utf-8").splitlines():
                name = line.split("\t", 1)[0].strip()
                if name:
                    excluded.add(name)
        except OSError:
            pass
    if already_hit_path is not None and already_hit_path.is_file():
        try:
            for line in already_hit_path.read_text(encoding="utf-8").splitlines():
                name = line.strip()
                if name:
                    excluded.add(name)
        except OSError:
            pass

    to_put: list[tuple[str, str, str, str]] = []
    seen_files: set[str] = set()
    try:
        summary_lines = summary_path.read_text(encoding="utf-8").splitlines()
    except OSError:
        return 0

    for line in summary_lines:
        parts = line.split(" ", 2)
        if len(parts) != 3:
            continue
        result, rel, log_str = parts
        if result != "PASS" or rel in excluded or rel in seen_files:
            continue
        info = entries.get(rel)
        if not isinstance(info, dict):
            continue
        dig = info.get("digest")
        tier = info.get("tier")
        if not isinstance(dig, str) or not isinstance(tier, str):
            continue
        canonical = extract_canonical_pass_log(Path(log_str), rel)
        if canonical is None:
            continue
        seen_files.add(rel)
        to_put.append((dig, rel, tier, canonical))

    if not to_put:
        return 0

    with _PrismUnixSessionPool(sock_path, timeout=PRISM_IO_TIMEOUT_S) as session_pool:
        def _put_one(item: tuple[str, str, str, str]) -> bool:
            dig, rel, tier, canonical = item
            return _prism_ac_put(
                sock_path, dig, rel, tier, expected_overlay, canonical, session=session_pool.get()
            )

        if len(to_put) > 1:
            with ThreadPoolExecutor(max_workers=min(8, len(to_put))) as pool:
                list(pool.map(_put_one, to_put))
        else:
            _put_one(to_put[0])
    return 0


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="prismd L1 Action Cache helper for run-webviews-tests.sh")
    sub = parser.add_subparsers(dest="cmd", required=True)

    p_check = sub.add_parser("check")
    p_check.add_argument("--repo", required=True, type=Path)
    p_check.add_argument("--files", required=True, type=Path)
    p_check.add_argument("--state", required=True, type=Path)
    p_check.add_argument("--hits-summary", required=True, type=Path)
    p_check.add_argument("--hits-list", required=True, type=Path)
    p_check.add_argument("--log-dir", required=True, type=Path)
    p_check.add_argument("--no-prism-cache", action="store_true")

    p_rec = sub.add_parser("record")
    p_rec.add_argument("--repo", required=True, type=Path)
    p_rec.add_argument("--state", required=True, type=Path)
    p_rec.add_argument("--summary", required=True, type=Path)
    p_rec.add_argument("--retry-passed", type=Path, default=None)
    p_rec.add_argument("--ran-none", type=Path, default=None)
    p_rec.add_argument("--already-hit", type=Path, default=None)
    p_rec.add_argument("--no-prism-cache", action="store_true")

    args = parser.parse_args(argv)
    if args.cmd == "check":
        return cmd_check(
            args.repo,
            args.files,
            args.state,
            args.hits_summary,
            args.hits_list,
            args.log_dir,
            no_prism_cache=args.no_prism_cache,
        )
    if args.cmd == "record":
        return cmd_record(
            args.repo,
            args.state,
            args.summary,
            args.retry_passed,
            args.ran_none,
            args.already_hit,
            no_prism_cache=args.no_prism_cache,
        )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
