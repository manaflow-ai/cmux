#!/usr/bin/env python3
"""Fast static checks on a feat-cmux-next pull request, scoped to the paths it changes.

ci.yml's "Fast static checks" job (scripts/verify-local.py, the full recipe) skips pull requests into feat-cmux-next
and lane/ branches, so a broken package group, string catalog or Xcode project showed up only after the merge
(hosted#738). This gate runs, from the same recipe, each check whose own declared inputs (its command script plus
verify-local.py's CHECK_INPUTS) the pull request changes. Unlike `verify-local.py --affected`, a path no check
declares selects nothing here: the push-time job still runs the full recipe.

A check that fails on the merge is run again on BASE (a sparse worktree of its inputs). If BASE fails it too, the
failure is a note (::warning), not this pull request's: the base-red owner fixes it, and every pull request that
touches the check's inputs is not held for it.

  fast_gate_verify_local.py --base BASE [--merge HEAD] [--repo .]
Exit 0: nothing selected, every selected check passed, or every failure is BASE's too. Exit 1: a check this pull
request breaks.
"""

from __future__ import annotations

import argparse
import base64
from concurrent.futures import ThreadPoolExecutor
import fnmatch
import hashlib
import http.client
import importlib.util
import json
import os
import platform
import re
import socket
import subprocess
import sys
import tempfile
import zlib
from pathlib import Path
try:
    import pwd
except ImportError:  # Windows
    pwd = None

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))  # this script's siblings, under `python3 -I` too
from ci_process_tree import run_bounded  # noqa: E402

CHECK_TIMEOUT_S = 600

_PRISM_SUBPROCESS_RUN = subprocess.run
_PRISM_AC_SCOPE = "ci-verify-local"
_PRISM_AC_SCHEMA = "cmux-fast-gate-verify-local/v1"
_PRISM_AC_TTL_S = 604800
_PRISM_CONNECT_TIMEOUT_S = 0.5
_PRISM_IO_TIMEOUT_S = 2.0
_PRISM_MAX_BODY_BYTES = 60000
_PRISM_MAX_DECOMPRESSED_BYTES = 4 * 1024 * 1024
_PRISM_HAS_BATCH_SIZE = 256
_PRISM_DIFF_OR_HISTORY_RE = re.compile(
    r"\bgit\s+(-C\s+\S+\s+)?(diff|log|rev-list|show|blame|merge-base|submodule)\b"
    r"|merge-base|HEAD\^|HEAD~|BASE_SHA|BASE_REF|GITHUB_BASE|GITHUB_EVENT_PATH"
    r"|CI_PATHS_FILE|CMUX_GUARDS_BASE_SHA|CMUX_NEW_RED_ONLY"
)


class _PrismUnixConn(http.client.HTTPConnection):
    def __init__(self, sock_path: str, timeout: float = _PRISM_IO_TIMEOUT_S) -> None:
        super().__init__("localhost", timeout=timeout)
        self._sock_path = sock_path

    def connect(self) -> None:
        s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        s.settimeout(self.timeout)
        s.connect(self._sock_path)
        self.sock = s


class _PrismUnixSession:
    """Reusable HTTP/1.1 keep-alive connection over AF_UNIX to prismd (auto-reconnects once on EOF)."""

    def __init__(self, sock_path: str, timeout: float = _PRISM_IO_TIMEOUT_S) -> None:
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



def _prism_is_disabled(env: dict[str, str] | None = None) -> bool:
    e = os.environ if env is None else env
    if e.get("CMUX_PRISMD_DISABLE", "").strip() == "1":
        return True
    if e.get("CMUX_PRISM_DAEMON", "").strip().lower() in ("0", "off", "false", "no"):
        return True
    if e.get("CMUX_VERIFY_LOCAL_NO_PRISM_CACHE", "").strip().lower() in ("1", "true", "yes"):
        return True
    if e.get("CMUX_NEW_RED_ONLY_RECHECK_PATHS", "").strip():
        return True
    return False


def _prism_probe_socket(path: str, timeout_s: float = _PRISM_CONNECT_TIMEOUT_S) -> bool:
    if not path or not hasattr(socket, "AF_UNIX"):
        return False
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    s.settimeout(timeout_s)
    try:
        s.connect(path)
        return True
    except OSError:
        return False
    finally:
        try:
            s.close()
        except OSError:
            pass


def _prism_resolve_socket(env: dict[str, str] | None = None) -> str:
    if not hasattr(socket, "AF_UNIX"):
        return ""
    e = os.environ if env is None else env
    if _prism_is_disabled(e):
        return ""
    # Rule #0 (Yield-If-Set): preserve explicit PRISM_DAEMON_SOCKET, including "".
    if "PRISM_DAEMON_SOCKET" in e:
        explicit = e.get("PRISM_DAEMON_SOCKET", "").strip()
        return explicit if (explicit and _prism_probe_socket(explicit)) else ""
    candidates: list[str] = []
    if e.get("CMUX_PRISMD_SOCKET"):
        candidates.append(e["CMUX_PRISMD_SOCKET"].strip())
    real_home = ""
    if pwd is not None:
        try:
            real_home = pwd.getpwuid(os.getuid()).pw_dir
        except KeyError:
            real_home = ""
    if real_home:
        candidates.append(os.path.join(real_home, "Library", "Caches", "cmux-prismd", "prismd.sock"))
    env_home = e.get("HOME", "")
    if env_home and env_home != real_home:
        candidates.append(os.path.join(env_home, "Library", "Caches", "cmux-prismd", "prismd.sock"))
    candidates.append("/run/cmux-prismd/prismd.sock")
    if e.get("XDG_RUNTIME_DIR"):
        candidates.append(os.path.join(e["XDG_RUNTIME_DIR"], "cmux-prismd", "prismd.sock"))
    seen: set[str] = set()
    for candidate in candidates:
        if not candidate or candidate in seen:
            continue
        seen.add(candidate)
        if _prism_probe_socket(candidate):
            return candidate
    return ""


def _prism_ac_has(
    sock_path: str,
    digests: list[str],
    *,
    session: _PrismUnixSession | None = None,
) -> set[str]:
    if not sock_path or not digests:
        return set()
    present: set[str] = set()
    scope_prefix = f"{_PRISM_AC_SCOPE}/"
    unique = list(dict.fromkeys(digests))
    own_session = _PrismUnixSession(sock_path, timeout=_PRISM_IO_TIMEOUT_S) if session is None else None
    active = session if session is not None else own_session
    try:
        for i in range(0, len(unique), _PRISM_HAS_BATCH_SIZE):
            chunk = unique[i : i + _PRISM_HAS_BATCH_SIZE]
            body = json.dumps({"keys": [f"{scope_prefix}{d}" for d in chunk]}).encode("utf-8")
            res = active.request(
                "POST",
                "/v1/ac/has",
                body=body,
                headers={"Content-Type": "application/json", "Content-Length": str(len(body))},
                max_read=262144,
            )
            if res is None or res[0] != 200:
                continue
            try:
                data = json.loads(res[1].decode("utf-8"))
            except Exception:  # noqa: BLE001
                continue
            raw_present = data.get("present") if isinstance(data, dict) else None
            if isinstance(raw_present, list):
                for item in raw_present:
                    if not isinstance(item, str):
                        continue
                    present.add(item[len(scope_prefix):] if item.startswith(scope_prefix) else item)
        return present
    finally:
        if own_session is not None:
            own_session.close()


def _prism_ac_get(
    sock_path: str,
    digest_hex: str,
    expected_name: str,
    *,
    session: _PrismUnixSession | None = None,
) -> tuple[int, str] | None:
    own_session = _PrismUnixSession(sock_path, timeout=_PRISM_IO_TIMEOUT_S) if session is None else None
    active = session if session is not None else own_session
    try:
        res = active.request(
            "GET",
            f"/v1/ac/{_PRISM_AC_SCOPE}/{digest_hex}",
            max_read=_PRISM_MAX_BODY_BYTES + 16384,
        )
        if res is None or res[0] != 200:
            return None
        data = json.loads(res[1].decode("utf-8"))
        if not isinstance(data, dict) or data.get("schema") != _PRISM_AC_SCHEMA:
            return None
        if data.get("name") != expected_name:
            return None
        code = data.get("code")
        b64 = data.get("output_zlib_b64")
        if not isinstance(code, int) or isinstance(code, bool) or code == 124 or code >= 128:
            return None
        if not isinstance(b64, str):
            return None
        compressed = base64.b64decode(b64.encode("ascii"), validate=True)
        dobj = zlib.decompressobj()
        decompressed = dobj.decompress(compressed, _PRISM_MAX_DECOMPRESSED_BYTES + 1)
        if len(decompressed) > _PRISM_MAX_DECOMPRESSED_BYTES or not dobj.eof:
            return None
        return code, decompressed.decode("utf-8", errors="replace")
    except Exception:  # noqa: BLE001 - fail-open local cache
        return None
    finally:
        if own_session is not None:
            own_session.close()


def _prism_ac_put(
    sock_path: str,
    digest_hex: str,
    name: str,
    code: int,
    output: str,
    *,
    session: _PrismUnixSession | None = None,
) -> bool:
    if code == 124 or code >= 128:
        return False
    try:
        compressed = zlib.compress(output.encode("utf-8", errors="replace"), level=6)
        payload = {
            "schema": _PRISM_AC_SCHEMA,
            "name": name,
            "code": code,
            "output_zlib_b64": base64.b64encode(compressed).decode("ascii"),
        }
        body = json.dumps(payload, separators=(",", ":")).encode("utf-8")
    except Exception:  # noqa: BLE001
        return False
    if len(body) > _PRISM_MAX_BODY_BYTES:
        return False
    own_session = _PrismUnixSession(sock_path, timeout=_PRISM_IO_TIMEOUT_S) if session is None else None
    active = session if session is not None else own_session
    try:
        res = active.request(
            "PUT",
            f"/v1/ac/{_PRISM_AC_SCOPE}/{digest_hex}",
            body=body,
            headers={
                "Content-Type": "application/json",
                "Content-Length": str(len(body)),
                "X-Prism-TTL-Seconds": str(_PRISM_AC_TTL_S),
            },
            max_read=4096,
        )
        return res is not None and 200 <= res[0] < 300
    except Exception:  # noqa: BLE001 - fail-open local cache
        return False
    finally:
        if own_session is not None:
            own_session.close()


def _prism_git(repo: Path, *args: str) -> str | None:
    try:
        proc = _PRISM_SUBPROCESS_RUN(
            ["git", "-C", str(repo), *args],
            capture_output=True,
            text=True,
            timeout=10,
            check=False,
        )
    except (OSError, subprocess.SubprocessError):
        return None
    return proc.stdout.strip() if proc.returncode == 0 else None


def _prism_repo_is_clean(repo: Path) -> bool:
    if not (repo / ".git").exists():
        return False
    status = _prism_git(repo, "status", "--porcelain", "--untracked-files=normal")
    return status == ""


def _prism_ls_tree(repo: Path, rev: str) -> list[tuple[str, str, str]] | None:
    try:
        proc = _PRISM_SUBPROCESS_RUN(
            ["git", "-C", str(repo), "ls-tree", "-r", "-z", rev],
            capture_output=True,
            timeout=15,
            check=False,
        )
    except (OSError, subprocess.SubprocessError):
        return None
    if proc.returncode != 0:
        return None
    out: list[tuple[str, str, str]] = []
    for rec in proc.stdout.split(b"\0"):
        if not rec:
            continue
        tab = rec.find(b"\t")
        if tab <= 0:
            return None
        meta = rec[:tab].decode("ascii", "replace").split()
        if len(meta) < 3:
            return None
        rel = os.fsdecode(rec[tab + 1 :])
        out.append((rel, meta[0], meta[2]))
    return out


def _prism_script_arg(argv: list[str]) -> str:
    for tok in argv[1:]:
        if not tok.startswith("-"):
            return tok
    return argv[1] if len(argv) > 1 else ""


_HAS_FILE_DIGEST = hasattr(hashlib, "file_digest")


def _sha256_file_hex(path: Path) -> str:
    with path.open("rb") as fh:
        if _HAS_FILE_DIGEST:
            return hashlib.file_digest(fh, "sha256").hexdigest()
        h = hashlib.sha256()
        for chunk in iter(lambda: fh.read(1 << 20), b""):
            h.update(chunk)
        return h.hexdigest()


def _prism_base_overlay_digest(repo: Path) -> str:
    """Digest ci-stable overlay state (scripts/ci and tests) applied by staged_tests.lay_base on BASE."""
    h = hashlib.sha256()
    try:
        h.update(Path(__file__).resolve().read_bytes())
    except OSError:
        return ""
    ordered: list[tuple[str, Path]] = []
    for rel_dir in ("scripts/ci", "tests"):
        root_dir = repo / rel_dir
        if not root_dir.is_dir():
            continue
        for dirpath, dirnames, filenames in os.walk(root_dir):
            dirnames[:] = sorted(d for d in dirnames if d != "__pycache__")
            for fn in sorted(filenames):
                if fn.endswith(".pyc"):
                    continue
                fp = Path(dirpath) / fn
                if fp.is_symlink() or not fp.is_file():
                    continue
                ordered.append((fp.relative_to(repo).as_posix(), fp))

    def _hash_one(item: tuple[str, Path]) -> tuple[str, str | None]:
        rel, fp = item
        try:
            return rel, _sha256_file_hex(fp)
        except OSError:
            return rel, None

    if len(ordered) > 8:
        with ThreadPoolExecutor(max_workers=min(8, len(ordered))) as pool:
            digests = list(pool.map(_hash_one, ordered))
    else:
        digests = [_hash_one(item) for item in ordered]
    for rel, dig in digests:
        if dig is None:
            return ""
        h.update(rel.encode("utf-8") + b"\0" + dig.encode("ascii") + b"\n")
    return h.hexdigest()


def _prism_patterns_need_overlay(pats: tuple[str, ...]) -> bool:
    for pat in pats:
        norm = pat.lstrip("./")
        if (
            norm.startswith(("scripts/ci", "tests", "*", "?", "["))
            or "scripts/ci" in norm
            or norm == "scripts"
            or norm.startswith("scripts/*")
        ):
            return True
    return False


def _prism_build_check_keys(
    repo: Path,
    rev: str,
    names: list[str],
    by_name: dict[str, list[str]],
    inputs: dict,
    *,
    mode: str,
    overlay_digest: str = "",
    overlay_digest_fn=None,
) -> dict[str, str]:
    """Compute per-check cross-commit content-addressed prismd AC keys for REV.

    - Fails closed (omits key) for any check whose script is missing/unreadable or matches
      _PRISM_DIFF_OR_HISTORY_RE (reads git diff/history/BASE_SHA/CI_PATHS_FILE).
    - Binds every tracked file in REV matching `patterns_for(name, argv, inputs)` PLUS tracked
      files under `scripts/` (capturing verify-local.py and shared helpers), plus `runner_sha256`,
      `overlay_digest` (for BASE), `argv`, `py`, `platform`, and `arch`.
    """
    if not rev or not names:
        return {}
    try:
        runner_sha = hashlib.sha256(Path(__file__).resolve().read_bytes()).hexdigest()
    except OSError:
        return {}
    entries = _prism_ls_tree(repo, rev)
    if entries is None:
        return {}
    scripts_entries = [
        [rel, fmode, oid]
        for rel, fmode, oid in entries
        if rel.startswith("scripts/") and (mode != "base" or not rel.startswith("scripts/ci/"))
    ]
    scripts_entries.sort()

    base_doc = {
        "schema": _PRISM_AC_SCHEMA,
        "mode": mode,
        "runner_sha256": runner_sha,
        "py": f"{sys.version_info.major}.{sys.version_info.minor}",
        "platform": sys.platform,
        "arch": platform.machine(),
    }
    lazy_overlay: list[str | None] = [overlay_digest if overlay_digest else None]

    def _get_overlay() -> str:
        if lazy_overlay[0] is None:
            lazy_overlay[0] = overlay_digest_fn() if overlay_digest_fn is not None else ""
        return lazy_overlay[0]

    keys: dict[str, str] = {}
    for name in names:
        argv = by_name[name]
        pats = patterns_for(name, argv, inputs)
        if not pats:
            continue
        script_rel = _prism_script_arg(argv)
        if not script_rel:
            continue
        script_fp = repo / script_rel
        try:
            script_text = script_fp.read_text(encoding="utf-8", errors="replace")
        except OSError:
            continue
        if not script_text or _PRISM_DIFF_OR_HISTORY_RE.search(script_text):
            continue

        check_overlay = ""
        if mode == "base" and _prism_patterns_need_overlay(pats):
            check_overlay = _get_overlay()
            if not check_overlay:
                continue

        matched: list[list[str]] = []
        for rel, fmode, oid in entries:
            if mode == "base" and (rel.startswith("scripts/ci/") or rel.startswith("tests/")):
                continue
            if any(fnmatch.fnmatchcase(rel, pat) for pat in pats):
                matched.append([rel, fmode, oid])
        matched.sort()
        key_doc = {
            **base_doc,
            "overlay_digest": check_overlay,
            "name": name,
            "argv": argv,
            "scripts": scripts_entries,
            "inputs": matched,
        }
        keys[name] = hashlib.sha256(
            json.dumps(key_doc, sort_keys=True, separators=(",", ":")).encode("utf-8")
        ).hexdigest()
    return keys


def load_recipe(repo: Path):
    """verify-local.py's CHECKS and CHECK_INPUTS, read from REPO (the merge) so a recipe change gates itself."""
    sys.path.insert(0, str(repo / "scripts"))
    spec = importlib.util.spec_from_file_location("verify_local", repo / "scripts" / "verify-local.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module.CHECKS, module.CHECK_INPUTS


def patterns_for(name: str, argv: list[str], inputs: dict) -> tuple[str, ...]:
    return (argv[1],) + tuple(inputs.get(name, ()))


def select(changed: list[str], checks, inputs) -> dict[str, list[str]]:
    """{check name: the changed paths that select it}, in recipe order; only declared inputs select."""
    chosen: dict[str, list[str]] = {}
    for name, _, _, argv in checks:
        hits = [path for path in changed
                if any(fnmatch.fnmatchcase(path, pattern) for pattern in patterns_for(name, argv, inputs))]
        if hits:
            chosen[name] = hits
    return chosen


def run_check(argv: list[str], cwd: Path) -> tuple[int, str]:
    try:
        done = run_bounded(argv, cwd=cwd, capture_output=True, text=True, errors="replace",
                              timeout=CHECK_TIMEOUT_S)
    except subprocess.TimeoutExpired:
        return 124, f"(timed out after {CHECK_TIMEOUT_S} s)\n"
    return done.returncode, done.stdout + done.stderr


def base_worktree(repo: Path, base: str, patterns: list[str], into: Path) -> bool:
    """A sparse worktree of BASE holding PATTERNS and scripts/, tests/; False when git cannot make one."""
    steps = [["git", "-C", str(repo), "-c", "checkout.workers=0", "-c", "gc.auto=0",
              "-c", "maintenance.auto=false", "-c", "core.fsync=none",
              "worktree", "add", "--no-checkout", "--detach", str(into), base],
             ["git", "-C", str(into), "sparse-checkout", "set", "--no-cone", "scripts/", "tests/", *patterns],
             ["git", "-C", str(into), "-c", "checkout.workers=0", "-c", "core.fsync=none",
              "checkout", "--detach", base]]
    for step in steps:
        if subprocess.run(step, capture_output=True, text=True).returncode != 0:
            return False
    # The merge ran with ci-stable laid over scripts/ci and tests/; BASE runs with the same bytes, or a red they cause
    # is charged to the pull request (staged_tests.lay_base, cmux#82289).
    import staged_tests
    try:
        staged_tests.lay_base(into)
    except (SystemExit, OSError) as exc:
        print(f"::warning::static checks: could not lay ci-stable over BASE ({exc}); no red is excused")
        subprocess.run(["git", "-C", str(repo), "worktree", "remove", "--force", str(into)], capture_output=True)
        return False
    return True


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--base", required=True)
    parser.add_argument("--merge", default="HEAD")
    parser.add_argument("--repo", type=Path, default=Path.cwd())
    parser.add_argument("--no-prism-cache", action="store_true",
                        help="disable local prismd action cache lookups and writes")
    args = parser.parse_args(argv)
    repo = args.repo.resolve()

    changed = subprocess.run(["git", "-C", str(repo), "diff", "--name-only", "--no-renames", args.base, args.merge],
                             capture_output=True, text=True, check=True).stdout.split()
    checks, inputs = load_recipe(repo)
    chosen = select(changed, checks, inputs)
    if not chosen:
        print("static checks: no changed path is a declared input of a verify-local check; nothing to run")
        return 0

    by_name = {name: argv for name, _, _, argv in checks}
    chosen_names = list(chosen.keys())

    prism_sock = "" if args.no_prism_cache else _prism_resolve_socket()
    head_sha = ""
    head_keys: dict[str, str] = {}
    head_hits: dict[str, tuple[int, str]] = {}
    if prism_sock:
        with ThreadPoolExecutor(max_workers=3) as pool:
            f_clean = pool.submit(_prism_repo_is_clean, repo)
            f_merge = pool.submit(_prism_git, repo, "rev-parse", "--verify", f"{args.merge}^{{commit}}")
            f_head = pool.submit(_prism_git, repo, "rev-parse", "--verify", "HEAD^{commit}")
            is_clean = f_clean.result()
            merge_sha = f_merge.result() or ""
            actual_head = f_head.result() or ""
    else:
        is_clean, merge_sha, actual_head = False, "", ""
    if is_clean:
        if merge_sha and merge_sha == actual_head:
            head_sha = actual_head
            head_keys = _prism_build_check_keys(repo, head_sha, chosen_names, by_name, inputs, mode="head")
            if head_keys:
                with _PrismUnixSession(prism_sock, timeout=_PRISM_IO_TIMEOUT_S) as session:
                    present = _prism_ac_has(prism_sock, list(head_keys.values()), session=session)
                    for name, digest in head_keys.items():
                        if digest in present:
                            cached = _prism_ac_get(prism_sock, digest, name, session=session)
                            if cached is not None:
                                head_hits[name] = cached

    failed: dict[str, str] = {}
    pending_head_writes: list[tuple[str, int, str]] = []
    uncached_head = [name for name in chosen if name not in head_hits]
    head_outcomes: dict[str, tuple[int, str]] = dict(head_hits)
    if len(uncached_head) > 1:
        with ThreadPoolExecutor(max_workers=min(4, len(uncached_head))) as pool:
            for name, outcome in zip(uncached_head, pool.map(lambda n: run_check(by_name[n], repo), uncached_head)):
                head_outcomes[name] = outcome
    elif len(uncached_head) == 1:
        only = uncached_head[0]
        head_outcomes[only] = run_check(by_name[only], repo)
    for name, hits in chosen.items():
        more = f" (+{len(hits) - 3})" if len(hits) > 3 else ""
        print(f"static checks: {name} (selected by {', '.join(hits[:3])}{more})", flush=True)
        code, output = head_outcomes[name]
        if name not in head_hits and name in head_keys and code != 124 and code < 128:
            pending_head_writes.append((name, code, output))
        if code != 0:
            failed[name] = output
            print(output.rstrip())
            print(f"static checks: {name} failed (exit {code}) on the merge", flush=True)

    if (
        pending_head_writes
        and prism_sock
        and head_sha
        and _prism_git(repo, "rev-parse", "--verify", "HEAD^{commit}") == head_sha
        and _prism_repo_is_clean(repo)
    ):
        with _PrismUnixSession(prism_sock, timeout=_PRISM_IO_TIMEOUT_S) as session:
            for name, code, output in pending_head_writes:
                _prism_ac_put(prism_sock, head_keys[name], name, code, output, session=session)

    if head_hits:
        print(f"static checks: {len(head_hits)}/{len(chosen)} check(s) cached (prismd)", flush=True)

    if not failed:
        print(f"static checks: {len(chosen)} passed: {', '.join(chosen)}")
        return 0

    failed_names = list(failed.keys())
    base_keys: dict[str, str] = {}
    base_hits: dict[str, tuple[int, str]] = {}
    if prism_sock and (repo / ".git").exists():
        base_sha = _prism_git(repo, "rev-parse", "--verify", f"{args.base}^{{commit}}") or ""
        if base_sha:
            base_keys = _prism_build_check_keys(
                repo,
                base_sha,
                failed_names,
                by_name,
                inputs,
                mode="base",
                overlay_digest_fn=lambda: _prism_base_overlay_digest(repo),
            )
            if base_keys:
                with _PrismUnixSession(prism_sock, timeout=_PRISM_IO_TIMEOUT_S) as session:
                    present_base = _prism_ac_has(prism_sock, list(base_keys.values()), session=session)
                    for name, digest in base_keys.items():
                        if digest in present_base:
                            cached = _prism_ac_get(prism_sock, digest, name, session=session)
                            if cached is not None:
                                base_hits[name] = cached

    missing_base = [name for name in failed_names if name not in base_hits]
    base_codes: dict[str, int] = {name: base_hits[name][0] for name in base_hits}
    if missing_base:
        patterns = sorted({p for name in missing_base for p in patterns_for(name, by_name[name], inputs)})
        with tempfile.TemporaryDirectory(prefix="static-base-") as tmp:
            tree = Path(tmp) / "base"
            made = base_worktree(repo, args.base, patterns, tree)
            try:
                if made:
                    if len(missing_base) > 1:
                        with ThreadPoolExecutor(max_workers=min(4, len(missing_base))) as pool:
                            base_results = list(pool.map(lambda n: run_check(by_name[n], tree), missing_base))
                    else:
                        base_results = [run_check(by_name[n], tree) for n in missing_base]
                    pending_base_writes: list[tuple[str, int, str]] = []
                    for name, (bcode, bout) in zip(missing_base, base_results):
                        base_codes[name] = bcode
                        if name in base_keys and bcode != 124 and bcode < 128:
                            pending_base_writes.append((name, bcode, bout))
                    if pending_base_writes and prism_sock:
                        with _PrismUnixSession(prism_sock, timeout=_PRISM_IO_TIMEOUT_S) as session:
                            for name, bcode, bout in pending_base_writes:
                                _prism_ac_put(prism_sock, base_keys[name], name, bcode, bout, session=session)
                else:
                    for name in missing_base:
                        base_codes[name] = 0
            finally:
                if made:
                    if tree.exists():
                        subprocess.run(
                            ["bash", "-c", 'find "$1" -mindepth 2 -maxdepth 2 -print0 2>/dev/null | xargs -0 -P 8 -n 8 rm -rf -- 2>/dev/null || true; rm -rf -- "$1" 2>/dev/null || true', "_", str(tree)],
                            capture_output=True,
                        )
                    subprocess.run(["git", "-C", str(repo), "worktree", "prune"], capture_output=True)

    if base_hits:
        print(f"static checks: {len(base_hits)}/{len(failed_names)} base check(s) cached (prismd)", flush=True)

    ours: list[str] = []
    for name in failed_names:
        if base_codes.get(name, 0) != 0:
            print(f"::warning::static checks: {name} fails on BASE {args.base[:12]} too; "
                  "a note here, the base-red owner's to fix")
        else:
            ours.append(name)

    if ours:
        print(f"static checks: this pull request breaks {', '.join(ours)}; rerun locally: "
              + " ".join(f"python3 scripts/verify-local.py --only {name}" for name in ours))
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
