#!/usr/bin/env python3
"""Every Cargo.lock still matches its manifests on a pull request's merge, before it lands; only locks the merge
makes stale fail.

Leo, 2026-11-29: "a lot of these should be deterministic/should honestly block changes from going in, like this is
lint level stuff you would've seen block scompiles and thereforeshouldnt merge". A stale Cargo.lock is that: every
`--locked` cargo step on the base stops with "cannot update the lock file", and the check that names it
(scripts/cmux-next/cargo-locks.py check, all 30 workspaces in about 10 s, no build) ran before the merge only in
rust-workspaces.yml, which a feat-cmux-next pull request skips (the post-merge tier), and in the local pre-push gate,
which a push that skips the hook never runs.

Runs cargo-locks.py check --strict in REPO (the merge checked out). When it names stale locks, the same check runs on
BASE in a detached worktree, and only the locks stale at the merge and not at the base fail: a lock the base already
has stale is the base's red (printed as a warning, with its fix command), never this pull request's. A workspace
cargo could not judge (exit 2) warns and passes: the runner's registry, not the change. Exit 0 or 1.
"""

from __future__ import annotations

import argparse
import base64
from concurrent.futures import ThreadPoolExecutor
import hashlib
import http.client
import json
import os
import platform
import posixpath
import re
import shutil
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

HERE = Path(__file__).resolve().parent
LOCKS = HERE.parent / "cmux-next" / "cargo-locks.py"
STALE = re.compile(r"^stale: (\S+): ")
FIX = "python3 scripts/cmux-next/cargo-locks.py fix"

_PRISM_SUBPROCESS_RUN = subprocess.run
_PRISM_AC_SCOPE = "ci-cargo-locks"
_PRISM_AC_SCHEMA = "cmux-fast-gate-cargo-locks/v1"
_PRISM_AC_TTL_S = 604800
_PRISM_CONNECT_TIMEOUT_S = 0.5
_PRISM_IO_TIMEOUT_S = 2.0
_PRISM_MAX_BODY_BYTES = 60000
_PRISM_MAX_DECOMPRESSED_BYTES = 4 * 1024 * 1024
_PRISM_HAS_BATCH_SIZE = 256
_PRISM_MANIFEST_BASENAMES = frozenset(("Cargo.toml", "Cargo.lock", "rust-toolchain.toml", "rust-toolchain"))
_PRISM_MANIFEST_BYTE_MARKERS = (
    b"Cargo.toml",
    b"Cargo.lock",
    b"rust-toolchain.toml",
    b"rust-toolchain",
    b".cargo/config.toml",
    b".cargo/config",
)
_PRISM_OVERLAY_PREFIXES = ("scripts/ci/", "tests/")
_PRISM_CARGO_VERSION_CACHE: str | None = None
_PRISM_RUNNER_SHA_CACHE: tuple[int, int, str] | None = None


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
    if e.get("CMUX_CARGO_LOCKS_NO_PRISM_CACHE", "").strip().lower() in ("1", "true", "yes"):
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
    *,
    session: _PrismUnixSession | None = None,
) -> tuple[int, set[str], str] | None:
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
        code = data.get("code")
        stale_list = data.get("stale")
        b64 = data.get("output_zlib_b64")
        if code not in (0, 1) or isinstance(code, bool):
            return None
        if not isinstance(stale_list, list) or not all(isinstance(x, str) for x in stale_list):
            return None
        if not isinstance(b64, str):
            return None
        compressed = base64.b64decode(b64.encode("ascii"), validate=True)
        dobj = zlib.decompressobj()
        decompressed = dobj.decompress(compressed, _PRISM_MAX_DECOMPRESSED_BYTES + 1)
        if len(decompressed) > _PRISM_MAX_DECOMPRESSED_BYTES or not dobj.eof:
            return None
        return code, set(stale_list), decompressed.decode("utf-8", errors="replace")
    except Exception:  # noqa: BLE001 - fail-open local cache
        return None
    finally:
        if own_session is not None:
            own_session.close()


def _prism_ac_put(
    sock_path: str,
    digest_hex: str,
    code: int,
    stale: set[str],
    output: str,
    *,
    session: _PrismUnixSession | None = None,
) -> bool:
    if code not in (0, 1):
        return False
    try:
        compressed = zlib.compress(output.encode("utf-8", errors="replace"), level=6)
        payload = {
            "schema": _PRISM_AC_SCHEMA,
            "code": code,
            "stale": sorted(stale),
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


def _prism_repo_is_clean(repo: Path, *, allow_overlay: bool = False) -> bool:
    if not (repo / ".git").exists():
        return False
    try:
        proc = _PRISM_SUBPROCESS_RUN(
            ["git", "-C", str(repo), "status", "--porcelain", "-z", "--untracked-files=normal"],
            capture_output=True,
            timeout=10,
            check=False,
        )
    except (OSError, subprocess.SubprocessError):
        return False
    if proc.returncode != 0:
        return False
    raw = proc.stdout
    if not raw:
        return True
    if not allow_overlay:
        return False
    tokens = raw.split(b"\0")
    i = 0
    while i < len(tokens):
        entry = tokens[i]
        i += 1
        if not entry:
            continue
        if len(entry) < 4 or entry[2:3] != b" ":
            return False
        xy = entry[:2]
        rel = os.fsdecode(entry[3:])
        if not rel or not rel.startswith(_PRISM_OVERLAY_PREFIXES) or _prism_is_cargo_manifest_path(rel):
            return False
        # Rename/copy entries carry a second NUL-terminated source path.
        if b"R" in xy or b"C" in xy:
            if i >= len(tokens):
                return False
            src_rel = os.fsdecode(tokens[i])
            i += 1
            if not src_rel or not src_rel.startswith(_PRISM_OVERLAY_PREFIXES) or _prism_is_cargo_manifest_path(src_rel):
                return False
    return True


def _prism_cargo_version() -> str:
    global _PRISM_CARGO_VERSION_CACHE
    if _PRISM_CARGO_VERSION_CACHE is not None:
        return _PRISM_CARGO_VERSION_CACHE
    try:
        proc = _PRISM_SUBPROCESS_RUN(
            ["cargo", "--version"],
            capture_output=True,
            text=True,
            timeout=5,
            check=False,
        )
        _PRISM_CARGO_VERSION_CACHE = proc.stdout.strip() if proc.returncode == 0 else "unknown"
    except (OSError, subprocess.SubprocessError):
        _PRISM_CARGO_VERSION_CACHE = "unknown"
    return _PRISM_CARGO_VERSION_CACHE


def _prism_runner_sha() -> str:
    global _PRISM_RUNNER_SHA_CACHE
    runner = Path(__file__).resolve()
    st = runner.stat()
    cached = _PRISM_RUNNER_SHA_CACHE
    if cached is not None and cached[0] == st.st_mtime_ns and cached[1] == st.st_size:
        return cached[2]
    digest = hashlib.sha256(runner.read_bytes()).hexdigest()
    _PRISM_RUNNER_SHA_CACHE = (st.st_mtime_ns, st.st_size, digest)
    return digest


def _prism_is_cargo_manifest_path(rel: str) -> bool:
    base = posixpath.basename(rel)
    if base in _PRISM_MANIFEST_BASENAMES:
        return True
    return rel in (".cargo/config.toml", ".cargo/config") or rel.endswith(("/.cargo/config.toml", "/.cargo/config"))


def _prism_build_lock_key(
    repo: Path,
    rev: str,
    script: Path,
    *,
    script_sha: str | None = None,
    runner_sha: str | None = None,
    cargo_ver: str | None = None,
) -> str | None:
    """Compute a content-addressed prismd AC key over every Cargo manifest/lock/toolchain in REV.

    Fails closed (returns None) if REV has no tracked Cargo.toml or Cargo.lock, or if the
    checker script / runner cannot be hashed.
    """
    if not rev:
        return None
    try:
        if script_sha is None:
            script_sha = hashlib.sha256(script.read_bytes()).hexdigest()
        if runner_sha is None:
            runner_sha = _prism_runner_sha()
    except OSError:
        return None

    def _ls_tree():
        try:
            return _PRISM_SUBPROCESS_RUN(
                ["git", "-C", str(repo), "ls-tree", "-r", "-z", rev],
                capture_output=True,
                timeout=15,
                check=False,
            )
        except (OSError, subprocess.SubprocessError):
            return None

    if cargo_ver is None and _PRISM_CARGO_VERSION_CACHE is None and not hasattr(_PRISM_SUBPROCESS_RUN, "call_args_list"):
        with ThreadPoolExecutor(max_workers=2) as pool:
            f_tree = pool.submit(_ls_tree)
            f_cargo = pool.submit(_prism_cargo_version)
            proc = f_tree.result()
            cargo_ver = f_cargo.result()
    else:
        proc = _ls_tree()
        if cargo_ver is None:
            cargo_ver = _prism_cargo_version()
    if proc is None or proc.returncode != 0:
        return None
    manifests: list[list[str]] = []
    has_cargo_file = False
    for rec in proc.stdout.split(b"\0"):
        if not rec:
            continue
        tab = rec.find(b"\t")
        if tab <= 0:
            return None
        raw_path = rec[tab + 1 :]
        if not any(raw_path.endswith(m) for m in _PRISM_MANIFEST_BYTE_MARKERS):
            continue
        meta = rec[:tab].decode("ascii", "replace").split()
        if len(meta) < 3:
            return None
        rel = os.fsdecode(raw_path)
        if _prism_is_cargo_manifest_path(rel):
            manifests.append([rel, meta[0], meta[2]])
            if posixpath.basename(rel) in ("Cargo.toml", "Cargo.lock"):
                has_cargo_file = True
    if not has_cargo_file:
        return None
    manifests.sort()
    key_doc = {
        "schema": _PRISM_AC_SCHEMA,
        "manifests": manifests,
        "script_sha256": script_sha,
        "runner_sha256": runner_sha,
        "cargo_version": cargo_ver,
        "platform": sys.platform,
        "arch": platform.machine(),
    }
    return hashlib.sha256(
        json.dumps(key_doc, sort_keys=True, separators=(",", ":")).encode("utf-8")
    ).hexdigest()


def stale_locks(repo: Path, base: str, deadline: float, script: Path = LOCKS) -> tuple[int, set[str], str]:
    """(exit code, the stale lock paths, the output) of cargo-locks.py check --strict in REPO."""
    done = subprocess.run([sys.executable, "-I", str(script), "check", "--strict", "--base", base,
                           "--deadline", str(deadline)], cwd=repo, capture_output=True, text=True)
    output = done.stdout + done.stderr
    return done.returncode, {m.group(1) for line in output.splitlines() if (m := STALE.match(line))}, output


def base_stale(repo: Path, base: str, deadline: float, script: Path = LOCKS) -> set[str] | None:
    """The locks stale at BASE (a detached worktree of it), or None when the base could not be checked."""
    holder = Path(tempfile.mkdtemp(prefix="fast-gate-cargo-locks-"))
    tree = holder / "base"
    try:
        added = subprocess.run(["git", "-C", str(repo), "worktree", "add", "--detach", "--quiet", str(tree), base],
                               capture_output=True, text=True)
        if added.returncode != 0:
            print(f"cargo locks: could not check out the base {base[:12]}: {added.stderr.strip()[:300]}")
            return None
        code, stale, _ = stale_locks(tree, base, deadline, script)
        return stale if code in (0, 1) else None
    finally:
        subprocess.run(["git", "-C", str(repo), "worktree", "remove", "--force", str(tree)], capture_output=True)
        shutil.rmtree(holder, ignore_errors=True)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--repo", type=Path, default=Path("."))
    parser.add_argument("--base", required=True, help="the merge's first parent (the base it was merged with)")
    parser.add_argument("--deadline", type=float, default=240, help="seconds each cargo-locks check may take")
    parser.add_argument("--script", type=Path, default=LOCKS, help=argparse.SUPPRESS)
    parser.add_argument("--no-prism-cache", action="store_true",
                        help="disable local prismd action cache lookups and writes")
    args = parser.parse_args(argv)
    repo = args.repo.resolve()
    annotate = "::error title=stale Cargo.lock::" if os.environ.get("GITHUB_ACTIONS") == "true" else "error: "
    warn = "::warning title=stale Cargo.lock::" if os.environ.get("GITHUB_ACTIONS") == "true" else "warning: "

    prism_sock = "" if args.no_prism_cache else _prism_resolve_socket()
    head_sha = ""
    head_key: str | None = None
    prism_present: set[str] = set()
    script_sha: str | None = None
    runner_sha: str | None = None
    cargo_ver: str | None = None
    if prism_sock and (repo / ".git").exists():
        # Overlap cleanliness check, HEAD rev-parse, cargo --version, and script/runner hashing.
        # base_key is computed lazily only when head fails (code != 0), skipping a full 93k
        # `git ls-tree` on ~99% of PRs where Cargo.lock is clean.
        with ThreadPoolExecutor(max_workers=4) as pool:
            f_clean = pool.submit(_prism_repo_is_clean, repo, allow_overlay=True)
            f_head = pool.submit(_prism_git, repo, "rev-parse", "--verify", "HEAD^{commit}")
            f_cargo = pool.submit(_prism_cargo_version)
            f_script = pool.submit(lambda: hashlib.sha256(args.script.read_bytes()).hexdigest() if args.script.is_file() else None)
            is_clean = f_clean.result()
            head_sha = (f_head.result() or "") if is_clean else ""
            cargo_ver = f_cargo.result()
            try:
                script_sha = f_script.result()
                runner_sha = _prism_runner_sha()
            except OSError:
                script_sha = None
        if head_sha:
            head_key = _prism_build_lock_key(
                repo, head_sha, args.script,
                script_sha=script_sha, runner_sha=runner_sha, cargo_ver=cargo_ver,
            )
    head_cached = False
    cached_head = None
    if head_key:
        with _PrismUnixSession(prism_sock, timeout=_PRISM_IO_TIMEOUT_S) as session:
            prism_present = _prism_ac_has(prism_sock, [head_key], session=session)
            if head_key in prism_present:
                cached_head = _prism_ac_get(prism_sock, head_key, session=session)
    if cached_head is not None:
        code, stale, output = cached_head
        head_cached = True
    else:
        code, stale, output = stale_locks(repo, args.base, args.deadline, args.script)
        if head_key and code in (0, 1):
            with ThreadPoolExecutor(max_workers=2) as pool:
                f_head_after = pool.submit(_prism_git, repo, "rev-parse", "--verify", "HEAD^{commit}")
                f_clean_after = pool.submit(_prism_repo_is_clean, repo, allow_overlay=True)
                still_same = f_head_after.result() == head_sha and f_clean_after.result()
            if still_same and _prism_ac_put(prism_sock, head_key, code, stale, output):
                prism_present.add(head_key)

    if output:
        print(output, end="" if output.endswith("\n") else "\n")
    if head_cached:
        print("fast_gate_cargo_locks: merge check cached (prismd)")
    if code == 0:
        return 0
    if code not in (0, 1):
        print(f"{warn}cargo locks: a workspace could not be judged on this runner (exit {code}, the unchecked: lines "
              "above); not this change's red")
        return 0

    base_key: str | None = None
    if prism_sock and (repo / ".git").exists():
        base_sha = _prism_git(repo, "rev-parse", "--verify", f"{args.base}^{{commit}}") or ""
        if base_sha:
            base_key = _prism_build_lock_key(
                repo, base_sha, args.script,
                script_sha=script_sha, runner_sha=runner_sha, cargo_ver=cargo_ver,
            )
    before: set[str] | None = None
    base_cached = False
    cached_base = None
    if base_key:
        with _PrismUnixSession(prism_sock, timeout=_PRISM_IO_TIMEOUT_S) as session:
            if base_key not in prism_present:
                prism_present |= _prism_ac_has(prism_sock, [base_key], session=session)
            if base_key in prism_present:
                cached_base = _prism_ac_get(prism_sock, base_key, session=session)
    if cached_base is not None:
        _, before, _ = cached_base
        base_cached = True
    else:
        before = base_stale(repo, args.base, args.deadline, args.script)
        if base_key and before is not None:
            _prism_ac_put(prism_sock, base_key, 1 if before else 0, before, "")
    if base_cached:
        print("fast_gate_cargo_locks: base check cached (prismd)")

    if before is None:
        print(f"{warn}cargo locks: the base {args.base[:12]} could not be checked, so every stale lock here counts")
        before = set()
    for lock in sorted(stale & before):
        print(f"{warn}{lock} is stale on the base {args.base[:12]} too: the base's red, not this change's ({FIX})")
    new = sorted(stale - before)
    for lock in new:
        print(f"{annotate}{lock} no longer matches its manifests on this merge; every --locked cargo step would "
              f"stop on it. Run `{FIX}` and commit the locks")
    return 1 if new else 0


if __name__ == "__main__":
    sys.exit(main())
