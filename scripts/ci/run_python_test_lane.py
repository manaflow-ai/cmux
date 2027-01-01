#!/usr/bin/env python3
"""Run declared Python regression lanes.

Each test runs as its own process. With `--jobs N` the lane runs N tests at a
time, so a test must keep its files and sockets in its own temporary
directory or pid-scoped names; entries marked `serial = true` in the
registry run first, alone, because they assert wall-clock bounds that a busy
machine could miss. Every test runs even after a failure so one red run names
every failing file, and each test's output prints as one block when it ends.

With `--shard K/N` it runs only the K-th of N parts of the lanes' tests, so N
machines can share a lane. With `--budget S` no test starts once S seconds have passed: the ones left are named
as not run (a warning, not a failure), and a test still running then gets BUDGET_GRACE_SECONDS more before it is
killed, so a wide selection ends with a verdict on what ran instead of its step's timeout (BUDGET, below). The parts are balanced by the seconds each test took
in CI (SECONDS_FILE; a test without a record counts UNKNOWN_SECONDS), longest
first onto the least loaded part, and each part keeps registry order.
"""

from __future__ import annotations

import argparse
import ast
from datetime import datetime, timezone
import hashlib
import http.client
import json
import math
import os
import platform
import re
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import time
try:
    import pwd
except ImportError:  # Windows
    pwd = None
from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass
from pathlib import Path

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))  # this script's siblings, under `python3 -I` too
from test_execution_registry import load_tree  # noqa: E402


ROOT = Path(__file__).resolve().parents[2]
NON_RUNNABLE_LANES = {"legacy", "manual"}
SUPPORTED_REQUIREMENTS = {"fish"}
# A hung test must fail on its own rather than hold every later test's
# output until the job times out.
DEFAULT_TIMEOUT_SECONDS = 900
TIMEOUT_EXIT = 124
# Seconds per test on an owned Mac (CI logs' "==> path ok in Ns"); only balances shards.
SECONDS_FILE = ROOT / "scripts" / "ci" / "python-test-lane-seconds.json"
UNKNOWN_SECONDS = 5.0
# Files whose `__main__` delegates to tests/unittest_shard.py fan out across up to this many
# parallel `--shard K/N` workers when `--jobs > 1` so a long multi-case suite (such as
# tests/test_cmux_next_prepush_gate.py, which runs 4x sharded in cmux-next-slow-checks.txt)
# cannot bottleneck the lane past the step timeout.
DEFAULT_FILE_SHARDS = 4
# When a lane/shard runs only a single unittest_shard-capable suite (such as
# tests/test_cmux_next_prepush_gate.py in python-tests-reading-changes-1), allow up to
# MAX_SOLO_FILE_SHARDS workers so idle CPUs cut the straggler wall time.
MAX_SOLO_FILE_SHARDS = 6
# Optional sitecustomize shim that routes yaml.safe_load to CSafeLoader (~11x faster workflow parsing).
FAST_YAML_DIR = Path(__file__).resolve().parent / "fast_yaml"


@dataclass
class Result:
    path: str
    returncode: int
    seconds: float
    output: str
    budget_cut: bool = False  # killed by the --budget grace, not by its own timeout
    cached: bool = False


def environment_for(entry: dict[str, object]) -> dict[str, str]:
    requirements = entry.get("requirements", [])
    if not isinstance(requirements, list) or not all(isinstance(value, str) for value in requirements):
        raise SystemExit(f"{entry.get('path')}: requirements must be a list of strings")
    unknown = sorted(set(requirements) - SUPPORTED_REQUIREMENTS)
    if unknown:
        raise SystemExit(f"{entry.get('path')}: unsupported requirements: {', '.join(unknown)}")

    env = os.environ.copy()
    if "fish" in requirements and shutil.which("fish", path=env.get("PATH")) is None:
        raise SystemExit(f"{entry.get('path')}: lane requires fish on PATH")
    return env


# --budget: a running test's grace past the budget before it is killed (a failure, as any timeout). Why: on the base
# tier python-tests-reading-changes selects by every path changed since the last green tip, so a red streak widened
# the selection until it ran past the step's 900 s with no verdict at all (base linux run 46582641561, 2026-12-01:
# test_app_ffi_release_workflow.py alone took 327 s, then new_red_only.sh ran the whole selection again on the base).
BUDGET_GRACE_SECONDS = 60.0
RETRY_TIMEOUT_SECONDS = 120.0
RETRY_MIN_SECONDS = 30.0
# A test whose recorded time (SECONDS_FILE) is past RETRY_TIMEOUT_SECONDS gets this many times its record when it runs
# alone, or it can never pass the retry: test_app_ffi_release_workflow.py (319.7 s recorded) was killed at 120 s alone on
# cmux#81758, #81636, #81750 and #81541 (2026-12-12) and counted as a new red while the base ran it green in 237-321 s.
RETRY_RECORD_FACTOR = 1.5


def retry_timeout(path: str, seconds: dict[str, float], room: float | None) -> float:
    """Seconds a budget-killed test gets alone: the floor, or 1.5x its recorded time, never past the step's room."""
    want = max(RETRY_TIMEOUT_SECONDS, RETRY_RECORD_FACTOR * seconds.get(path, 0.0))
    return want if room is None else min(want, room)


def step_room() -> float | None:
    """Seconds left before CI_STEP_DEADLINE (epoch) less a margin; None when no deadline is set."""
    raw = os.environ.get("CI_STEP_DEADLINE", "")
    try:
        return float(raw) - time.time() - 60.0
    except ValueError:
        return None


def bounded_run(path: str, env: dict[str, str], log_path: Path, timeout: float, deadline: float | None,
                extra_args: tuple[str, ...] = ()) -> Result | None:
    """run_one, or None (not run) once DEADLINE (time.monotonic()) has passed; its timeout ends by the grace."""
    if deadline is not None:
        left = deadline - time.monotonic()
        if left <= 0:
            return None
        if left + BUDGET_GRACE_SECONDS < timeout:
            timeout = left + BUDGET_GRACE_SECONDS
            cut = True
        else:
            cut = False
    else:
        cut = False
    result = run_one(path, env, log_path, timeout, extra_args) if extra_args else run_one(path, env, log_path, timeout)
    result.budget_cut = cut and result.returncode == TIMEOUT_EXIT
    return result


def run_one(path: str, env: dict[str, str], log_path: Path, timeout: float,
            extra_args: tuple[str, ...] = ()) -> Result:
    # TMPDIR stays the inherited private per-user directory: tests keep Unix
    # sockets under it within macOS's 104-byte limit, and the Codex wrapper
    # refuses helpers below a world-writable ancestor such as /tmp.
    # Output goes to a file, not a pipe: a background process the test leaves
    # behind cannot hold the runner open by keeping the pipe's write end.
    # The CLI finds its socket password under Foundation's home directory,
    # which follows CFFIXED_USER_HOME rather than HOME. A runner account that
    # also runs cmux keeps a real password there, and the CLI then sends
    # `auth` to every fake socket fixture first. Give each test an empty home
    # unless the job already sets one; tests may still override it for their
    # own subprocesses.
    if "CFFIXED_USER_HOME" not in env:
        home = log_path.with_suffix(".home")
        home.mkdir(mode=0o700, exist_ok=True)
        env = {**env, "CFFIXED_USER_HOME": str(home)}
    if env.get("CMUX_FAST_YAML") != "0" and FAST_YAML_DIR.is_dir():
        shim = str(FAST_YAML_DIR)
        cur = env.get("PYTHONPATH", "")
        parts = [part for part in cur.split(os.pathsep) if part]
        if shim not in parts:
            env = {**env, "PYTHONPATH": os.pathsep.join([shim, *parts])}
    started = time.monotonic()
    try:
        with log_path.open("wb") as log:
            try:
                process = subprocess.Popen(
                    [sys.executable, str(ROOT / path), *extra_args],
                    cwd=ROOT,
                    env=env,
                    stdin=subprocess.DEVNULL,
                    stdout=log,
                    stderr=subprocess.STDOUT,
                    start_new_session=True,
                )
            except OSError as error:
                return Result(
                    path, 1, time.monotonic() - started,
                    f"run_python_test_lane: could not start test process: {error}\n",
                )
            try:
                returncode = process.wait(timeout=timeout)
                note = ""
                # Whatever the test left running in its group (a fixture's child that never ended) goes with it:
                # nothing a test started outlives it (a lead Mac, 2026-11-10: a fake git spun for hours).
                try:
                    os.killpg(process.pid, signal.SIGKILL)
                except (ProcessLookupError, PermissionError):
                    pass
            except subprocess.TimeoutExpired:
                try:
                    os.killpg(process.pid, signal.SIGKILL)
                except (ProcessLookupError, PermissionError):
                    pass
                process.wait()
                returncode = TIMEOUT_EXIT
                note = f"\nrun_python_test_lane: killed after {timeout:.0f}s timeout\n"
        output = log_path.read_text(encoding="utf-8", errors="replace") + note
    finally:
        log_path.unlink(missing_ok=True)
    return Result(path, returncode, time.monotonic() - started, output)


def shard(paths: list[str], seconds: dict[str, float], index: int, count: int) -> list[str]:
    """The `index`-th (1-based) of `count` parts of `paths`, balanced by `seconds`, in the order of `paths`."""
    loads = [0.0] * count
    part: dict[str, int] = {}
    for path in sorted(set(paths), key=lambda path: (-seconds.get(path, UNKNOWN_SECONDS), path)):
        lightest = min(range(count), key=lambda candidate: (loads[candidate], candidate))
        part[path] = lightest
        loads[lightest] += seconds.get(path, UNKNOWN_SECONDS)
    return [path for path in paths if part[path] == index - 1]


def shard_argument(value: str) -> tuple[int, int]:
    index, _, count = value.partition("/")
    if not (index.isdigit() and count.isdigit()) or not 1 <= int(index) <= int(count):
        raise argparse.ArgumentTypeError(f"--shard takes K/N with 1 <= K <= N, got {value!r}")
    return int(index), int(count)


def recorded_seconds() -> dict[str, float]:
    try:
        return {str(path): float(value) for path, value in json.loads(SECONDS_FILE.read_text()).items()}
    except (OSError, ValueError, AttributeError):
        return {}


def _is_main_guard(node: ast.If) -> bool:
    test = node.test
    if not isinstance(test, ast.Compare) or len(test.ops) != 1 or not isinstance(test.ops[0], ast.Eq):
        return False
    if len(test.comparators) != 1:
        return False
    pair = (test.left, test.comparators[0])
    return any(
        isinstance(lhs, ast.Name) and lhs.id == "__name__"
        and isinstance(rhs, ast.Constant) and rhs.value == "__main__"
        for lhs, rhs in (pair, (pair[1], pair[0]))
    )


def supports_unittest_shard(path: Path) -> bool:
    """True when `path` invokes `unittest_shard.main()` inside its `if __name__ == '__main__':` body."""
    try:
        source = path.read_text(encoding="utf-8")
        # An ASCII source without this identifier cannot contain the call.
        # Non-ASCII identifiers can normalize to unittest_shard in the AST.
        if "unittest_shard" not in source and source.isascii():
            return False
        tree = ast.parse(source)
    except (OSError, UnicodeDecodeError, SyntaxError, ValueError):
        return False
    for node in tree.body:
        if not isinstance(node, ast.If) or not _is_main_guard(node):
            continue
        for stmt in node.body:
            for sub in ast.walk(stmt):
                if (
                    isinstance(sub, ast.Call)
                    and isinstance(sub.func, ast.Attribute)
                    and isinstance(sub.func.value, ast.Name)
                    and sub.func.value.id == "unittest_shard"
                    and sub.func.attr == "main"
                ):
                    return True
    return False


def file_shard_count(path: str, jobs: int, *, max_shards: int = DEFAULT_FILE_SHARDS) -> int:
    if jobs <= 1:
        return 1
    return min(max_shards, jobs) if supports_unittest_shard(ROOT / path) else 1


def combine_shard_results(path: str, shard_results: list[Result]) -> Result:
    returncode = 0
    for result in shard_results:
        if result.returncode == TIMEOUT_EXIT:
            returncode = TIMEOUT_EXIT
            break
        if result.returncode != 0 and returncode == 0:
            returncode = result.returncode
    seconds = max((result.seconds for result in shard_results), default=0.0)
    chunks = [
        result.output if result.output.endswith("\n") else f"{result.output}\n"
        for result in shard_results
        if result.output
    ]
    return Result(path, returncode, seconds, "".join(chunks),
                  budget_cut=any(result.budget_cut for result in shard_results))


def concurrent_submit_order(paths: list[str], seconds: dict[str, float],
                            sharded: set[str] | None = None) -> list[int]:
    """Indices into `paths` ordered sharded files first, then longest recorded runtime first, ties kept in registry order."""
    sharded = sharded or set()
    return sorted(
        range(len(paths)),
        key=lambda i: (0 if paths[i] in sharded else 1, -seconds.get(paths[i], UNKNOWN_SECONDS), i),
    )


def report(result: Result) -> None:
    status = "ok" if result.returncode == 0 else f"FAILED (exit {result.returncode})"
    sys.stdout.write(f"==> {result.path} {status} in {result.seconds:.1f}s\n")
    sys.stdout.write(result.output)
    if result.output and not result.output.endswith("\n"):
        sys.stdout.write("\n")
    sys.stdout.flush()


_PRISM_LANE_AC_SCOPE = "ci-python-lane"
_PRISM_LANE_AC_SCHEMA = "cmux-python-test-lane/v1"
_PRISM_LANE_AC_TTL_S = 604800
_PRISM_CONNECT_TIMEOUT_S = 0.5
_PRISM_IO_TIMEOUT_S = 2.0
_PRISM_MAX_OUTPUT_BYTES = 56000
_PRISM_MAX_BODY_BYTES = 60000
_PRISM_HAS_BATCH_SIZE = 256
_PRISM_OVERLAY_ROOTS = ("scripts/ci", "tests")
_PRISM_DIFF_OR_HISTORY_RE = re.compile(
    r"\bgit\s+(-C\s+\S+\s+)?(diff|log|rev-list|show|blame|merge-base|submodule)\b"
    r"""|["']git["'],\s*(["']-C["'],\s*[^,]+,\s*)?["'](diff|log|rev-list|show|blame|merge-base|submodule)["']"""
    r"|merge-base|HEAD\^|HEAD~|BASE_SHA|BASE_REF|GITHUB_BASE|GITHUB_EVENT_PATH"
    r"|guard_delta|CI_PATHS_FILE|CMUX_GUARDS_BASE_SHA|CMUX_NEW_RED_ONLY"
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
    if e.get("CMUX_PYTHON_LANE_NO_PRISM_CACHE", "").strip().lower() in ("1", "true", "yes"):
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
        candidates.append(e["CMUX_PRISMD_SOCKET"])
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
    for cand in candidates:
        if _prism_probe_socket(cand):
            return cand
    return ""


def _prism_ac_has_batch(
    sock_path: str,
    digests: list[str],
    *,
    session: _PrismUnixSession | None = None,
) -> set[str] | None:
    if not sock_path or not digests:
        return set()
    prefix = f"{_PRISM_LANE_AC_SCOPE}/"
    present: set[str] = set()
    own_session = _PrismUnixSession(sock_path, timeout=_PRISM_IO_TIMEOUT_S) if session is None else None
    active = session if session is not None else own_session
    try:
        for i in range(0, len(digests), _PRISM_HAS_BATCH_SIZE):
            chunk = digests[i : i + _PRISM_HAS_BATCH_SIZE]
            body = json.dumps({"keys": [prefix + d for d in chunk]}, separators=(",", ":")).encode("utf-8")
            res = active.request(
                "POST",
                "/v1/ac/has",
                body=body,
                headers={"Content-Type": "application/json", "Content-Length": str(len(body))},
                max_read=262144,
            )
            if res is None:
                return None
            status, raw = res
            if status != 200:
                return None
            try:
                data = json.loads(raw.decode("utf-8"))
            except Exception:  # noqa: BLE001
                return None
            if not isinstance(data, dict) or not isinstance(data.get("present"), list):
                return None
            for k in data["present"]:
                if isinstance(k, str):
                    present.add(k[len(prefix):] if k.startswith(prefix) else k)
        return present
    finally:
        if own_session is not None:
            own_session.close()


def _prism_ac_get(
    sock_path: str,
    digest_hex: str,
    *,
    session: _PrismUnixSession | None = None,
) -> dict | None:
    own_session = _PrismUnixSession(sock_path, timeout=_PRISM_IO_TIMEOUT_S) if session is None else None
    active = session if session is not None else own_session
    try:
        res = active.request(
            "GET",
            f"/v1/ac/{_PRISM_LANE_AC_SCOPE}/{digest_hex}",
            max_read=_PRISM_MAX_BODY_BYTES + 16384,
        )
        if res is None or res[0] != 200:
            return None
        data = json.loads(res[1].decode("utf-8"))
        if not isinstance(data, dict):
            return None
        if data.get("schema") != _PRISM_LANE_AC_SCHEMA or data.get("ok") is not True:
            return None
        if not isinstance(data.get("output"), str):
            return None
        return data
    except Exception:  # noqa: BLE001 - fail-open local cache
        return None
    finally:
        if own_session is not None:
            own_session.close()


def _prism_ac_put(
    sock_path: str,
    digest_hex: str,
    payload: dict,
    *,
    session: _PrismUnixSession | None = None,
) -> bool:
    try:
        body = json.dumps(payload, separators=(",", ":")).encode("utf-8")
    except (TypeError, ValueError):
        return False
    if len(body) > _PRISM_MAX_BODY_BYTES:
        return False
    own_session = _PrismUnixSession(sock_path, timeout=_PRISM_IO_TIMEOUT_S) if session is None else None
    active = session if session is not None else own_session
    try:
        res = active.request(
            "PUT",
            f"/v1/ac/{_PRISM_LANE_AC_SCOPE}/{digest_hex}",
            body=body,
            headers={
                "Content-Type": "application/json",
                "Content-Length": str(len(body)),
                "X-Prism-TTL-Seconds": str(_PRISM_LANE_AC_TTL_S),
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
        proc = subprocess.run(
            ["git", "-C", str(repo), *args],
            capture_output=True,
            text=True,
            timeout=10,
            check=False,
        )
    except (OSError, subprocess.SubprocessError):
        return None
    return proc.stdout.strip() if proc.returncode == 0 else None


def _prism_is_overlay_rel(rel: str) -> bool:
    for root in _PRISM_OVERLAY_ROOTS:
        prefix = root.rstrip("/") + "/"
        if rel == root or rel.startswith(prefix):
            return True
    return False


def _prism_is_pycache_rel(rel: str) -> bool:
    parts = rel.rstrip("/").split("/")
    return "__pycache__" in parts or parts[-1].endswith((".pyc", ".pyo"))


def _prism_overlay_scan(repo: Path) -> dict[str, bool] | None:
    """Validate repo cleanliness (only `_PRISM_OVERLAY_ROOTS` dirty, zero symlinks/special files).

    Returns `{rel: exists_as_regular_file}` without eagerly hashing every overlay file's bytes,
    ignoring untracked `__pycache__` / `.pyc` / `.pyo` files created by running Python tests.
    """
    try:
        proc = subprocess.run(
            ["git", "-C", str(repo), "status", "--porcelain", "-z", "--untracked-files=all"],
            capture_output=True,
            timeout=10,
            check=False,
        )
    except (OSError, subprocess.SubprocessError):
        return None
    if proc.returncode != 0:
        return None
    overlay_rels: set[str] = set()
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
        if not _prism_is_overlay_rel(rel):
            return None
        if code == "??" and _prism_is_pycache_rel(rel):
            continue
        overlay_rels.add(rel)
        if code[0] in ("R", "C") or code[1] in ("R", "C"):
            if idx >= len(tokens) or not tokens[idx]:
                return None
            orig = os.fsdecode(tokens[idx])
            idx += 1
            if not _prism_is_overlay_rel(orig):
                return None
            overlay_rels.add(orig)

    scanned: dict[str, bool] = {}
    for rel in sorted(overlay_rels):
        p = repo / rel
        if p.is_symlink():
            return None
        if not p.exists():
            scanned[rel] = False
            continue
        if not p.is_file():
            return None
        scanned[rel] = True
    return scanned


def _prism_hash_overlay_subset(
    repo: Path,
    scanned: dict[str, bool],
    rels: Iterable[str] | None = None,
    cache: dict[str, tuple[str, str]] | None = None,
) -> dict[str, tuple[str, str]] | None:
    target = scanned.keys() if rels is None else (r for r in rels if r in scanned)
    out: dict[str, tuple[str, str]] = {}
    for rel in sorted(set(target)):
        if cache is not None and rel in cache:
            out[rel] = cache[rel]
            continue
        if not scanned[rel]:
            val = ("deleted", "")
        else:
            p = repo / rel
            if p.is_symlink() or not p.is_file():
                return None
            try:
                val = ("overlay-file", hashlib.sha256(p.read_bytes()).hexdigest())
            except OSError:
                return None
        if cache is not None:
            cache[rel] = val
        out[rel] = val
    return out


def _prism_overlay_digest_for_map(overlay_map: dict[str, tuple[str, str]]) -> str:
    return hashlib.sha256(
        json.dumps(sorted(overlay_map.items()), separators=(",", ":")).encode("utf-8")
    ).hexdigest()


def _prism_overlay_state(repo: Path) -> tuple[dict[str, tuple[str, str]], str] | None:
    """Return `(overlay_map, overlay_digest)` when dirty/untracked paths exist ONLY under ci-stable overlay roots.

    ci-stable overlays (RFD 0284) write `scripts/ci/` and `tests/` onto the checkout without committing them.
    Every modified/untracked/deleted overlay path is hashed from disk and merged into `stage_map` (Tier A) and
    `overlay_digest` (Tier B). Any dirty/untracked path outside `scripts/ci/` and `tests/`, or any overlay symlink,
    returns None (fail closed).
    """
    scanned = _prism_overlay_scan(repo)
    if scanned is None:
        return None
    overlay_map = _prism_hash_overlay_subset(repo, scanned)
    if overlay_map is None:
        return None
    return overlay_map, _prism_overlay_digest_for_map(overlay_map)


def _prism_repo_is_clean(repo: Path) -> bool:
    return _prism_overlay_state(repo) is not None


def _prism_stage_map(repo: Path) -> dict[str, tuple[str, str]] | None:
    try:
        proc = subprocess.run(
            ["git", "-C", str(repo), "ls-files", "--stage", "-z"],
            capture_output=True,
            timeout=15,
            check=False,
        )
    except (OSError, subprocess.SubprocessError):
        return None
    if proc.returncode != 0:
        return None
    staged: dict[str, tuple[str, str]] = {}
    for rec in proc.stdout.split(b"\0"):
        if not rec:
            continue
        tab = rec.find(b"\t")
        if tab <= 0:
            return None
        meta = rec[:tab].decode("utf-8", errors="replace").split()
        if len(meta) < 3:
            return None
        rel = os.fsdecode(rec[tab + 1:])
        staged[rel] = (meta[0], meta[1])
    return staged


def _prism_build_test_cache_keys(
    repo: Path,
    entries: list[dict[str, object]],
    *,
    overlay_map: dict[str, tuple[str, str]] | None = None,
    overlay_digest: str = "",
    overlay_scan: dict[str, bool] | None = None,
    overlay_usage: dict[str, object] | None = None,
) -> dict[str, str]:
    """Compute per-test content-addressed prismd AC keys for clean-tree Python lane tests.

    - Fail-closed (omits key) for any test whose source (or reached test helper) reads git history,
      git diffs, CI_PATHS_FILE, BASE_SHA, guard_delta, or GITHUB_EVENT_PATH.
    - Tier A (cross-commit scoped): uses guard_step_inputs.py's audit-verified closed input graph
      (files, data, folders, globs, modules) against a single `git ls-files --stage -z` snapshot
      merged with any ci-stable overlay files under `scripts/ci/` and `tests/`, so unrelated
      edits/commits never invalidate unchanged tests in the same shard!
    - Tier B (whole-tree non-diff-sensitive): keys on `HEAD^{tree}` + `HEAD^1^{tree}` + `overlay_digest`
      when a pure test walks the repo root or has dynamic non-diff reads.
    """
    head_tree = _prism_git(repo, "rev-parse", "--verify", "HEAD^{tree}")
    if not head_tree:
        return {}
    parent_tree = _prism_git(repo, "rev-parse", "--verify", "HEAD^1^{tree}") or "none"
    lazy_scan = overlay_scan
    if overlay_map is None and lazy_scan is None:
        lazy_scan = _prism_overlay_scan(repo)
        if lazy_scan is None:
            return {}
    stage_map = _prism_stage_map(repo)
    if stage_map is None:
        return {}
    ov_cache: dict[str, tuple[str, str]] = {} if overlay_map is None else dict(overlay_map)
    full_overlay_digest: list[str | None] = [overlay_digest if overlay_map is not None else None]
    used_overlay_rels: set[str] = set()
    used_full_overlay = False
    if overlay_map is not None:
        for rel, entry_val in overlay_map.items():
            if entry_val[0] == "deleted":
                stage_map.pop(rel, None)
            else:
                stage_map[rel] = entry_val
    elif lazy_scan:
        for rel, exists_flag in lazy_scan.items():
            if not exists_flag:
                stage_map.pop(rel, None)
            else:
                stage_map[rel] = ("overlay-lazy", "")

    def _resolve_stage_entry(rel: str) -> tuple[str, str] | None:
        val = stage_map[rel]
        if val[0] != "overlay-lazy":
            return val
        assert lazy_scan is not None
        hashed = _prism_hash_overlay_subset(repo, lazy_scan, (rel,), ov_cache)
        if hashed is None or rel not in hashed:
            return None
        resolved = hashed[rel]
        stage_map[rel] = resolved
        used_overlay_rels.add(rel)
        return resolved

    def _get_full_overlay_digest() -> str | None:
        nonlocal used_full_overlay
        used_full_overlay = True
        if full_overlay_digest[0] is not None:
            return full_overlay_digest[0]
        assert lazy_scan is not None
        full_map = _prism_hash_overlay_subset(repo, lazy_scan, None, ov_cache)
        if full_map is None:
            return None
        full_overlay_digest[0] = _prism_overlay_digest_for_map(full_map)
        return full_overlay_digest[0]
    try:
        runner_sha = hashlib.sha256(Path(__file__).resolve().read_bytes()).hexdigest()
    except OSError:
        return {}

    gsi_mod = None
    gsi_tree = None
    try:
        import guard_step_inputs as _gsi  # noqa: PLC0415

        gsi_mod = _gsi
        gsi_tree = _gsi.Tree(repo)
    except Exception:  # noqa: BLE001 - fail-open to whole-tree tier if guard_step_inputs unavailable
        gsi_mod = None
        gsi_tree = None

    cmux_now = os.environ.get("CMUX_NOW_EPOCH", "")
    today_key = {"cmux_now_epoch": cmux_now} if cmux_now else {
        "utc_date": datetime.now(timezone.utc).strftime("%Y-%m-%d")
    }
    fast_yaml_flag = os.environ.get("CMUX_FAST_YAML", "1")
    all_tracked_sorted = sorted(stage_map.keys())
    text_cache: dict[str, str] = {}

    def _read_text(rel: str) -> str:
        if rel not in text_cache:
            try:
                text_cache[rel] = (repo / rel).read_text(encoding="utf-8", errors="replace")
            except OSError:
                text_cache[rel] = ""
        return text_cache[rel]

    keys: dict[str, str] = {}
    for entry in entries:
        path = str(entry["path"])
        test_text = _read_text(path)
        if not test_text or _PRISM_DIFF_OR_HISTORY_RE.search(test_text):
            continue
        reqs = sorted(str(r) for r in (entry.get("requirements") or []))
        base_doc = {
            "schema": _PRISM_LANE_AC_SCHEMA,
            "path": path,
            "runner_sha256": runner_sha,
            "fast_yaml": fast_yaml_flag,
            "requirements": reqs,
            "platform": sys.platform,
            "arch": platform.machine(),
            "py": f"{sys.version_info.major}.{sys.version_info.minor}",
            "today": today_key,
        }

        scoped_inputs: list[list[str]] | None = None
        diff_sensitive = False
        if gsi_mod is not None and gsi_tree is not None:
            try:
                inp = gsi_mod.step_inputs(gsi_tree, f"python3 {path}", None, frozenset())
            except Exception:  # noqa: BLE001
                inp = None
            if inp is not None:
                # Check any reached code files for diff/history markers too.
                for reached_file in inp.files:
                    if reached_file != path and _PRISM_DIFF_OR_HISTORY_RE.search(_read_text(reached_file)):
                        diff_sensitive = True
                        break
                if diff_sensitive:
                    continue
                if not inp.whole and not inp.opaque:
                    matched: list[list[str]] = []
                    resolve_ok = True
                    for rel in all_tracked_sorted:
                        if rel == path or inp.reaches(rel):
                            resolved = _resolve_stage_entry(rel)
                            if resolved is None:
                                resolve_ok = False
                                break
                            matched.append([rel, resolved[0], resolved[1]])
                    if not resolve_ok:
                        continue
                    # Also bind any explicit non-existent files named by inp.files/inp.data
                    for rel in sorted((inp.files | inp.data) - stage_map.keys()):
                        matched.append([rel, "absent", ""])
                    scoped_inputs = matched

        if scoped_inputs is not None:
            key_doc = {**base_doc, "tier": "scoped", "inputs": scoped_inputs}
        else:
            ov_dig = _get_full_overlay_digest()
            if ov_dig is None:
                continue
            key_doc = {
                **base_doc,
                "tier": "repo-tree",
                "head_tree": head_tree,
                "parent_tree": parent_tree,
                "overlay_digest": ov_dig,
            }
        keys[path] = hashlib.sha256(
            json.dumps(key_doc, sort_keys=True, separators=(",", ":")).encode("utf-8")
        ).hexdigest()
    if overlay_usage is not None:
        overlay_usage["rels"] = used_overlay_rels
        overlay_usage["full"] = used_full_overlay
        overlay_usage["full_digest"] = full_overlay_digest[0]
        overlay_usage["bound_map"] = {r: ov_cache[r] for r in used_overlay_rels if r in ov_cache}
    return keys

def main(argv: list[str]) -> int:
    if "--list" not in argv:
        # A fleet host that runs no tests (a person's own Mac) refuses and names the fleet command
        # (tests/fleet_test_host.py; a lead Mac, 2026-11-10).
        sys.path.insert(0, str(ROOT / "tests"))
        import fleet_test_host

        fleet_test_host.refuse_here()
    parser = argparse.ArgumentParser(description=__doc__)
    chosen_lanes = parser.add_mutually_exclusive_group(required=True)
    chosen_lanes.add_argument("--lane", action="append", help="lane to run; repeat to run several together")
    # The manual lane is inventory: no workflow step runs its files, so a red one stayed red unseen
    # (tests/test_ci_fork_runner_routing.py, parked manual while red). The post-merge batch sweeps it
    # at the merged tip (cmux-next-tooling-tests-batch.yml, job manual-lane); a pull request never does.
    chosen_lanes.add_argument("--manual-sweep", action="store_true",
                              help="run every manual-lane test (the post-merge sweep; --lane manual still refuses)")
    parser.add_argument("--jobs", type=int, default=1, help="tests to run at once (serial entries always run alone)")
    parser.add_argument("--timeout", type=float, default=DEFAULT_TIMEOUT_SECONDS, help="seconds before one test is killed")
    parser.add_argument("--budget", type=float, help="seconds after which no test starts (the rest: not run, a warning)")
    parser.add_argument("--list", action="store_true", help="print lane members without executing them")
    parser.add_argument("--shard", type=shard_argument, help="K/N: run only the K-th of N balanced parts")
    parser.add_argument("--path", action="append", default=[],
                        help="run only this registered test (repeatable; before --shard splits them). "
                             "scripts/ci/affected_tests.py passes the tests a change selects")
    parser.add_argument("--no-prism-cache", action="store_true",
                        help="disable fail-open local prismd Action Cache lookup/write for pure Python lane tests")
    args = parser.parse_args(argv)
    if args.jobs < 1:
        raise SystemExit("--jobs must be at least 1")
    if not math.isfinite(args.timeout) or args.timeout <= 0:
        raise SystemExit("--timeout must be a positive finite number")
    if args.budget is not None and (not math.isfinite(args.budget) or args.budget <= 0):
        raise SystemExit("--budget must be a positive finite number")

    for lane in args.lane or []:
        if lane in NON_RUNNABLE_LANES:
            raise SystemExit(f"{lane!r} is inventory, not an executable lane")
    if args.manual_sweep:
        args.lane = ["manual"]

    try:
        entries = load_tree(ROOT)
    except (OSError, ValueError) as error:
        raise SystemExit(str(error)) from error

    tests: list[dict[str, object]] = []
    for lane in args.lane:
        members = [entry for entry in entries if entry.get("lane") == lane]
        if not members:
            raise SystemExit(f"no tests registered for lane {lane!r}")
        tests.extend(members)

    for entry in tests:
        if not isinstance(entry.get("path"), str):
            raise SystemExit(f"lane {entry.get('lane')!r} contains an entry without a string path")
    if args.path:
        unknown = sorted(set(args.path) - {str(entry["path"]) for entry in tests})
        if unknown:
            raise SystemExit(f"not in lanes {', '.join(args.lane)}: {' '.join(unknown)}")
        wanted = set(args.path)
        tests = [entry for entry in tests if entry["path"] in wanted]
    if args.shard:
        chosen = set(shard([str(entry["path"]) for entry in tests], recorded_seconds(), *args.shard))
        tests = [entry for entry in tests if entry["path"] in chosen]
    if args.list:
        for entry in tests:
            print(entry["path"])
        return 0

    # Resolve every environment before starting anything so a missing
    # requirement fails fast instead of after minutes of other tests.
    planned = [(str(entry["path"]), environment_for(entry), entry.get("serial") is True) for entry in tests]
    prism_sock = ""
    prism_head_sha = ""
    prism_overlay_usage: dict[str, object] = {}
    prism_keys: dict[str, str] = {}
    prism_cached_results: dict[str, Result] = {}
    if not args.no_prism_cache and planned:
        prism_sock = _prism_resolve_socket()
        overlay_scan = _prism_overlay_scan(ROOT) if prism_sock else None
        if prism_sock and overlay_scan is not None:
            prism_head_sha = _prism_git(ROOT, "rev-parse", "--verify", "HEAD") or ""
            if prism_head_sha:
                prism_keys = _prism_build_test_cache_keys(
                    ROOT, tests, overlay_scan=overlay_scan, overlay_usage=prism_overlay_usage
                )
                if prism_keys:
                    with _PrismUnixSession(prism_sock, timeout=_PRISM_IO_TIMEOUT_S) as prism_session:
                        present = _prism_ac_has_batch(
                            prism_sock, list(dict.fromkeys(prism_keys.values())), session=prism_session
                        )
                        for path, _, _ in planned:
                            ck = prism_keys.get(path)
                            if ck and (present is None or ck in present):
                                t_hit = time.monotonic()
                                cached_doc = _prism_ac_get(prism_sock, ck, session=prism_session)
                                if cached_doc is not None:
                                    prism_cached_results[path] = Result(
                                        path,
                                        0,
                                        time.monotonic() - t_hit,
                                        cached_doc["output"],
                                        cached=True,
                                    )

    serial = [item for item in planned if item[2]]
    concurrent = [item for item in planned if not item[2]]

    base = Path(tempfile.mkdtemp(prefix="cmux-lane-logs-"))
    started = time.monotonic()
    deadline = None if args.budget is None else started + args.budget
    results: list[Result] = []
    not_run: list[str] = []
    try:
        index = 0

        def slot() -> Path:
            nonlocal index
            index += 1
            return base / f"{index:03d}.log"

        for path, env, _ in serial:
            cached_res = prism_cached_results.get(path)
            if cached_res is not None:
                report(cached_res)
                results.append(cached_res)
                continue
            result = bounded_run(path, env, slot(), args.timeout, deadline)
            if result is None:
                not_run.append(path)
                continue
            if not result.budget_cut:
                report(result)
            results.append(result)

        uncached_concurrent = [item for item in concurrent if item[0] not in prism_cached_results]
        seconds = recorded_seconds()
        max_file_shards = MAX_SOLO_FILE_SHARDS if len(uncached_concurrent) == 1 else DEFAULT_FILE_SHARDS
        shard_counts = {path: file_shard_count(path, args.jobs, max_shards=max_file_shards) for path, _, _ in uncached_concurrent}
        sharded_paths = {path for path, count in shard_counts.items() if count > 1}
        order = concurrent_submit_order([path for path, _, _ in uncached_concurrent], seconds, sharded_paths)
        with ThreadPoolExecutor(max_workers=args.jobs) as pool:
            submitted_by_path = {}
            for i in order:
                path, env, _ = uncached_concurrent[i]
                count = shard_counts[path]
                if count > 1:
                    submitted_by_path[path] = [
                        pool.submit(bounded_run, path, env, slot(), args.timeout, deadline, ("--shard", f"{k}/{count}"))
                        for k in range(1, count + 1)
                    ]
                else:
                    submitted_by_path[path] = [pool.submit(bounded_run, path, env, slot(), args.timeout, deadline)]
            # Print in registry order so logs stay comparable between runs;
            # submitting sharded and longest recorded tests first prevents a late straggler
            # from holding one thread open after the rest of the pool finishes.
            for path, _, _ in concurrent:
                cached_res = prism_cached_results.get(path)
                if cached_res is not None:
                    report(cached_res)
                    results.append(cached_res)
                    continue
                part_results = [future.result() for future in submitted_by_path[path]]
                if any(part is None for part in part_results):
                    # A shard past the budget leaves the test's verdict incomplete: report it not run, not passed.
                    not_run.append(path)
                    continue
                result = combine_shard_results(path, part_results) if len(part_results) > 1 else part_results[0]
                if not result.budget_cut:
                    report(result)
                results.append(result)
        # A budget-grace kill may be contention. Retry alone after the pool drains and report one final result
        # per file, so the base comparison can attribute failures and ignore diagnostics from the cut attempt.
        envs = {path: env for path, env, _ in planned}
        for position, result in enumerate(results):
            if not result.budget_cut:
                continue
            alone_timeout = retry_timeout(result.path, seconds, step_room())
            if alone_timeout < RETRY_MIN_SECONDS:
                print(f"{result.path}: budget kill not retried (no room before the step deadline)")
                report(result)
                continue
            print(f"{result.path}: killed by the budget grace beside other tests; retrying once alone ({alone_timeout:.0f}s)")
            again = run_one(result.path, envs[result.path], slot(), alone_timeout)
            results[position] = again
            report(again)
    finally:
        shutil.rmtree(base, ignore_errors=True)

    if prism_sock and prism_keys and prism_head_sha:
        to_put = [
            (prism_keys[r.path], r.output)
            for r in results
            if not r.cached
            and r.returncode == 0
            and not r.budget_cut
            and r.path in prism_keys
            and len(r.output.encode("utf-8", errors="replace")) <= _PRISM_MAX_OUTPUT_BYTES
        ]
        post_scan = _prism_overlay_scan(ROOT) if to_put else None
        post_ok = False
        if post_scan is not None:
            if prism_overlay_usage.get("full"):
                post_full = _prism_hash_overlay_subset(ROOT, post_scan)
                post_ok = post_full is not None and _prism_overlay_digest_for_map(post_full) == prism_overlay_usage.get("full_digest")
            else:
                bound_rels = prism_overlay_usage.get("rels") or set()
                bound_map = prism_overlay_usage.get("bound_map") or {}
                post_sub = _prism_hash_overlay_subset(ROOT, post_scan, bound_rels)
                post_ok = post_sub == bound_map
        if (
            to_put
            and post_ok
            and _prism_git(ROOT, "rev-parse", "--verify", "HEAD") == prism_head_sha
        ):
            with _PrismUnixSession(prism_sock, timeout=_PRISM_IO_TIMEOUT_S) as prism_session:
                for ck, out_text in to_put:
                    _prism_ac_put(
                        prism_sock,
                        ck,
                        {"schema": _PRISM_LANE_AC_SCHEMA, "ok": True, "output": out_text},
                        session=prism_session,
                    )

    failed = [result for result in results if result.returncode != 0]
    cached_count = sum(1 for result in results if result.cached)
    print(
        f"==> {len(results)} tests in {time.monotonic() - started:.1f}s "
        f"(jobs={args.jobs}, serial={len(serial)}); {len(failed)} failed"
    )
    if cached_count:
        print(f"run_python_test_lane: {cached_count}/{len(results)} tests cached (prismd)")
    for result in failed:
        print(f"FAILED: {result.path} (exit {result.returncode})")
    if not_run:
        print(f"::warning title=test budget::{len(not_run)} of {len(not_run) + len(results)} tests not run: "
              f"past the {args.budget:.0f} s budget")
        for path in not_run:
            print(f"not run (past the budget): {path}")
    return 1 if failed else 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
