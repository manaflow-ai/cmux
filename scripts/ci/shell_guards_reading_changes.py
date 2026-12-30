#!/usr/bin/env python3
"""Run the shell guards that read a file this change edits: shell_guards_reading_changes.py [--paths-file F] [--list]

ci-guards.yml runs 79 shell guards (tests/test_*.sh) a feat-cmux-next pull request never ran: they live in its
workflow-guard-tests and workflow-guard-cli-scripts jobs, which reach such a pull request only through
cmux-next-guards.yml's ci-guard-group, a pull_request_skip job (scripts/ci/affected-jobs.json). A change to a file
one of them checks (a workflow, a setup script it greps) merged green and the guard went red on the next push.
python_tests_reading_changes.py closes this for the linux-guard Python tests; this is its shell twin.

A guard reads: itself, every tracked file it spells as a repo-relative path (and one under tests/, scripts/, ci/ or
.github/ that is not tracked yet, so the change that adds it routes here) (`scripts/ci/install-zig.sh`,
`"$ROOT/.github/workflows/nightly.yml"`), and, through every tests/ or scripts/ shell file it spells, what that file
spells in turn. A guard whose path in a spelled file is built from a variable is not followed; its own file and
whatever else it spells still route it.

The change comes from $CI_PATHS_FILE (ci/run sets it), --paths-file, or the merge commit's diff against its first
parent. Nothing selected is a pass. INPUTS (the step's `inputs_from`) is built from the tree where it is used
(ci_steps.load calls derived_inputs), never committed: a committed copy drifted on every base merge and refused the
pull request until someone ran --write by hand (Leo, 2026-10-21: "don't commit generatable files"; cmuxterm-hq RFD
0048). --write writes it, gitignored, for a look; nothing reads the file.
"""
from __future__ import annotations

import argparse
from collections.abc import Sequence
from concurrent.futures import ThreadPoolExecutor, as_completed
from datetime import datetime, timezone
import hashlib
import http.client
import json
import os
import platform
import re
import socket
import subprocess
import sys
import tempfile
from pathlib import Path
try:
    import pwd
except ImportError:  # Windows
    pwd = None
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))  # this script's siblings, under `python3 -I` too
from ci_process_tree import run_bounded, usable_cpus  # noqa: E402

ROOT = Path(__file__).resolve().parents[2]
WORKFLOW = ".github/workflows/ci-guards.yml"
INPUTS = "ci/shell-guard-reads.txt"  # built (ci_steps.BUILT_INPUTS), gitignored
GUARD = re.compile(r"tests/test_[A-Za-z0-9_]+\.sh")
# A repo-relative path: two or more segments. A leading $ROOT/, ${REPO_ROOT}/, "$DIR"/ or ./ is cut by the caller.
PATH = re.compile(r"(?<![\w./-])(?:\.?/)?((?:[A-Za-z0-9_.-]+/)+[A-Za-z0-9_.-]+)")
VAR_PREFIX = re.compile(r"\$\{?[A-Za-z_][A-Za-z0-9_]*\}?\"?/")
FOLLOWED = (".sh", ".bash")
# A submodule a guard reads (`"$ROOT_DIR/ghostty/build.zig.zon"`) is not in the step's checkout: ci-guards.yml
# initializes it before the guard (its "Initialize Ghostty for Zig version guard" step), so this step does too. Without
# it, tests/test_ghostty_zig_version_sync.sh failed every pull request that reached it (sed: can't read
# ghostty/build.zig.zon, exit 2; base red 2026-12-07, run 47726843953).
def submodules(root: Path) -> list[str]:
    try:
        text = (root / ".gitmodules").read_text(encoding="utf-8")
    except OSError:
        return []
    return re.findall(r"^\s*path\s*=\s*(\S+)\s*$", text, re.M)


# A reader that reads a submodule's work tree through data (toolchain_notices.py: toolchains.json names
# ghostty-next, so no path spells ghostty-next/build.zig.zon) says so in its source: `# reads-submodule: NAME`.
# A guard that reaches it (through the files it spells, `reads`) gets the submodule too. Without it,
# tests/test_app_bundle_license_compliance.sh reached toolchain_notices.py check-repo with ghostty-next empty and
# failed "ghostty-next/build.zig.zon: missing" on every pull request that selected it (base 2026-12-10).
READS_SUBMODULE = re.compile(r"^\s*#\s*reads-submodule:\s*(\S+)", re.M)


def submodules_read(guard: str, root: Path = ROOT, closure: set[str] | None = None) -> set[str]:
    """The submodules GUARD reads: one the guard or a shell file it reaches spells a path in, or one a file it
    reaches declares (READS_SUBMODULE)."""
    subs = submodules(root)
    closure = reads(root).get(guard, {guard}) if closure is None else closure
    wanted: set[str] = set()
    for path in closure | {guard}:
        try:
            text = (root / path).read_text(encoding="utf-8", errors="replace")
        except OSError:
            continue
        wanted.update(sub for sub in READS_SUBMODULE.findall(text) if sub in subs)
        if path == guard or path.endswith(FOLLOWED):
            spelled_paths = {m.group(1) for m in PATH.finditer(VAR_PREFIX.sub(" ", text))}
            wanted.update(sub for sub in subs if any(p.startswith(sub + "/") for p in spelled_paths))
    return wanted


def needed_submodules(guard: str, root: Path = ROOT, closure: set[str] | None = None) -> list[str]:
    """The submodules GUARD reads (submodules_read) whose work tree is not checked out here."""
    wanted = submodules_read(guard, root, closure)
    return [sub for sub in submodules(root)
            if sub in wanted and not any((root / sub).iterdir() if (root / sub).is_dir() else [])]


# One guard may not eat the step: a hang fails that guard, and the rest still run.
GUARD_TIMEOUT = int(os.environ.get("SHELL_GUARD_TIMEOUT", "240"))
# Cap parallel guard workers just like python_tests_reading_changes.py so a wide
# selection uses the slot's cgroup-bounded CPUs without oversubscribing sibling steps.
MAX_JOBS = 8


def worker_jobs(requested: int | None = None) -> int:
    """Bounded worker count for parallel shell guard execution."""
    if requested is not None:
        return max(1, requested)
    raw = os.environ.get("SHELL_GUARD_JOBS", "").strip()
    if raw:
        try:
            return max(1, int(raw))
        except ValueError:
            pass
    return max(1, min(MAX_JOBS, usable_cpus()))


def tracked(root: Path) -> set[str]:
    out = subprocess.run(["git", "-C", str(root), "ls-files", "-z"], capture_output=True, check=True).stdout
    return {p for p in out.decode("utf-8", "replace").split("\0") if p}


def guards(root: Path = ROOT) -> list[str]:
    """The shell guards ci-guards.yml runs."""
    text = (root / WORKFLOW).read_text(encoding="utf-8")
    return sorted({g for g in GUARD.findall(text) if (root / g).is_file()})


# A spelled path no file has yet still counts under these trees, when it names a file (an extension): the pull
# request that adds it then routes the step, and its drift test, on its own run. Before, only tracked paths
# counted, so a change that made a spelled path real changed the map with no step to say so (cmux#70115 and
# #70777 landed a minute apart on 2026-12-01; the map missed scripts/ci/check_runs_on_pools.py and every
# pull request's Linux checks went red).
PENDING_TREES = ("tests/", "scripts/", "ci/", ".github/")
PENDING_NAME = re.compile(r"/[A-Za-z0-9_-][A-Za-z0-9_.-]*\.[A-Za-z0-9]+$")


def spelled(text: str, files: set[str]) -> set[str]:
    """The files a shell source spells as repo-relative paths: tracked ones, and ones not tracked yet under
    PENDING_TREES that name a file."""
    text = VAR_PREFIX.sub(" ", text)
    return {m.group(1) for m in PATH.finditer(text)
            if m.group(1) in files or (m.group(1).startswith(PENDING_TREES) and PENDING_NAME.search(m.group(1))
                                       and "*" not in m.group(1))}


def reads(root: Path = ROOT, files: set[str] | None = None) -> dict[str, set[str]]:
    """Per guard: itself and every tracked file it spells, following the shell files it spells."""
    files = tracked(root) if files is None else files
    cache: dict[str, set[str]] = {}

    def of(path: str) -> set[str]:
        if path not in cache:
            try:
                cache[path] = spelled((root / path).read_text(encoding="utf-8", errors="replace"), files)
            except OSError:
                cache[path] = set()
        return cache[path]

    out: dict[str, set[str]] = {}
    for guard in guards(root):
        seen, todo = {guard}, [guard]
        while todo:
            for found in of(todo.pop()):
                if found not in seen:
                    seen.add(found)
                    if found.endswith(FOLLOWED) and found.startswith(("tests/", "scripts/")):
                        todo.append(found)
        out[guard] = seen
    return out


def derived_inputs(root: Path = ROOT) -> list[str]:
    """Every file a shell guard of WORKFLOW reads: the step's `inputs_from`, as ci_steps.load builds it."""
    return sorted(set().union(*reads(root).values()))


def render(root: Path = ROOT) -> str:
    return ("# Built by scripts/ci/shell_guards_reading_changes.py --write, for a look (gitignored): every file a\n"
            "# shell guard of .github/workflows/ci-guards.yml reads. ci_steps.load builds the same list for\n"
            "# shell-guards-reading-changes' `inputs_from`; nothing reads this file.\n"
            + "".join(f"{p}\n" for p in derived_inputs(root)))


_DIFF_SENSITIVE_MARKERS = (
    "CI_PATHS_FILE",
    "CMUX_GUARDS_BASE_SHA",
    "CMUX_GUARDS_HEAD_SHA",
    "git diff",
    "HEAD^",
)


def step_key_scope(
    root: Path,
    paths: Sequence[str],
    inventory: Sequence[str] | None = None,
) -> tuple[tuple[str, ...], tuple[str, ...], bool] | None:
    """Resolve `(selected_guards, extra_input_globs, reads_changed)` for `ci_steps.step_key`.

    Narrows `shell-guards-reading-changes` to ONLY the shell guards selected for PATHS plus the
    exact files/helpers/submodules those guards read. Returns None to fail closed on any unreadable
    selected guard.
    """
    files = sorted({p.strip() for p in paths if p and p.strip()})
    file_set = set(inventory) if inventory is not None else tracked(root)
    closures = reads(root, files=file_set)
    chosen = select(files, root, closures=closures)
    selected_guards = tuple(g for g, _ in chosen)
    if not selected_guards:
        return ((), (), False)

    globs: set[str] = set()
    reads_changed = False
    for guard in selected_guards:
        closure = closures.get(guard, {guard})
        globs.update(closure)
        subs = submodules_read(guard, root, closure)
        if subs:
            globs.add(".gitmodules")
            globs.update(subs)
        for rel in sorted(closure | {guard}):
            if rel != guard and not rel.endswith(FOLLOWED):
                continue
            try:
                text = (root / rel).read_text(encoding="utf-8", errors="replace")
            except OSError:
                if rel == guard:
                    return None
                continue
            if any(marker in text for marker in _DIFF_SENSITIVE_MARKERS):
                reads_changed = True
    if reads_changed:
        globs.update(files)
    return (selected_guards, tuple(sorted(globs)), reads_changed)


def select(changed: list[str], root: Path = ROOT, *,
           closures: dict[str, set[str]] | None = None) -> list[tuple[str, list[str]]]:
    """(guard, the changed files it reads) for each guard a change reaches."""
    want = set(changed)
    closures = reads(root) if closures is None else closures
    return [(g, sorted(r & want)) for g, r in sorted(closures.items()) if r & want]


def changed_paths(paths_file: str | None) -> list[str]:
    if paths_file and Path(paths_file).is_file():
        return sorted({line.strip() for line in Path(paths_file).read_text().splitlines() if line.strip()})
    out = subprocess.run(["git", "-C", str(ROOT), "diff", "--name-only", "HEAD^1", "HEAD"],
                         capture_output=True, text=True, check=True).stdout
    return sorted({line for line in out.splitlines() if line})


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--paths-file", default=os.environ.get("CI_PATHS_FILE"))
    parser.add_argument("--write", action="store_true", help=f"write {INPUTS} (gitignored) for a look")
    parser.add_argument("--list", action="store_true", help="print the selection, run nothing")
    parser.add_argument("--jobs", type=int, default=None,
                        help="max parallel guard workers (default: SHELL_GUARD_JOBS or usable CPUs capped at 8)")
    parser.add_argument("--no-prism-cache", action="store_true",
                        help="disable local prismd action cache lookups and writes")
    args = parser.parse_args(argv)
    if args.write:
        (ROOT / INPUTS).write_text(render(), encoding="utf-8")
        return 0
    files = changed_paths(args.paths_file)
    # Selection and submodule discovery use the same read graph. Rebuilding it
    # after selection re-lists the index and re-reads every guard and helper.
    closures = reads(ROOT)
    chosen = select(files, ROOT, closures=closures)
    for guard, why in chosen:
        print(f"{guard}  <- {', '.join(why[:3])}{' ...' if len(why) > 3 else ''}")
    print(f"{len(files)} changed path(s) select {len(chosen)} shell guard(s)")
    if args.list:
        return 0
    names = [guard for guard, _ in chosen]
    jobs = worker_jobs(args.jobs)
    hint = retry_hint(files, names)
    if hint is not None:
        try:
            previous = hint.read_text().splitlines()
        except (OSError, UnicodeError):
            previous = []
        # A hint can only prioritize selected guards. It can never supply a pass.
        retry = [name for name in names if name in previous]
        if retry:
            print(f"Base retry: checking {len(retry)} previous failures first", flush=True)
            if run_guards(retry, closures, jobs=jobs, no_prism_cache=True):
                print(f"Base still red. Omitted {len(names) - len(retry)} second checks.", flush=True)
                return 1
            # Preserve the original ordering, even for guards that just recovered.
            print("Previous failures cleared. Verifying the complete selection.", flush=True)

    failed = run_guards(names, closures, jobs=jobs, no_prism_cache=args.no_prism_cache)
    if failed and hint is not None:
        try:
            with hint.open("x") as output:
                output.writelines(name + "\n" for name in failed)
        except OSError:
            pass  # Without a hint the workflow repeats the complete selection.
    return int(bool(failed))


def retry_hint(files: list[str], names: list[str]) -> Path | None:
    """Only the base Linux workflow's second ci/run in the same runner job can use this hint."""
    env = os.environ
    if (env.get("NEW_RED_ONLY_BASE_TIER") != "1" or env.get("GITHUB_EVENT_NAME") != "push"
            or env.get("GITHUB_WORKFLOW") != "cmux-next base linux" or not env.get("RUNNER_TEMP")):
        return None
    identity = [env.get(k) for k in ("GITHUB_REPOSITORY", "GITHUB_RUN_ID", "GITHUB_RUN_ATTEMPT",
                                    "GITHUB_JOB", "GITHUB_SHA")]
    if not all(identity):
        return None
    key = hashlib.sha256(json.dumps([identity, files, names]).encode()).hexdigest()
    return Path(env["RUNNER_TEMP"]) / f"shell-guard-failures-{key}"


def _run_one_captured(guard: str, log_path: Path) -> tuple[int, bool, str]:
    """Run one shell guard with output captured to a file (never a pipe) to avoid grandchild deadlocks."""
    timed_out = False
    fallback_out = ""
    with log_path.open("wb") as log:
        try:
            res = run_bounded(
                ["bash", guard],
                cwd=ROOT,
                timeout=GUARD_TIMEOUT,
                stdin=subprocess.DEVNULL,
                stdout=log,
                stderr=subprocess.STDOUT,
            )
            code = res.returncode
            if isinstance(res.stdout, bytes):
                fallback_out = res.stdout.decode("utf-8", errors="replace")
            elif isinstance(res.stdout, str):
                fallback_out = res.stdout
        except subprocess.TimeoutExpired:
            timed_out = True
            code = 124
    try:
        output = log_path.read_text(encoding="utf-8", errors="replace")
    except OSError:
        output = ""
    return code, timed_out, (output or fallback_out)


def _emit_guard_block(
    guard: str,
    subs: list[str],
    sub_results: dict[str, tuple[int, str]],
    code: int,
    timed_out: bool,
    output: str,
) -> None:
    print(f"::group::{guard}", flush=True)
    for sub in subs:
        print(f"{guard} reads the {sub} submodule: bash scripts/ci/init-submodule.sh {sub}", flush=True)
        _, sub_out = sub_results[sub]
        if sub_out:
            sys.stdout.write(sub_out)
            if not sub_out.endswith("\n"):
                sys.stdout.write("\n")
    if output:
        sys.stdout.write(output)
        if not output.endswith("\n"):
            sys.stdout.write("\n")
    if timed_out:
        print(f"{guard} ran past {GUARD_TIMEOUT}s", flush=True)
    print("::endgroup::", flush=True)
    if code:
        print(f"FAILED {guard} (exit {code})", flush=True)


_PRISM_SUBPROCESS_RUN = subprocess.run
_PRISM_SHELL_AC_SCOPE = "ci-shell-guards"
_PRISM_SHELL_AC_SCHEMA = "cmux-shell-guards-reading-changes/v1"
_PRISM_SHELL_AC_TTL_S = 604800
_PRISM_CONNECT_TIMEOUT_S = 0.5
_PRISM_IO_TIMEOUT_S = 2.0
_PRISM_MAX_OUTPUT_BYTES = 56000
_PRISM_MAX_BODY_BYTES = 60000
_PRISM_HAS_BATCH_SIZE = 256
_PRISM_OVERLAY_ROOTS = ("scripts/ci", "tests")
_PRISM_DIFF_OR_HISTORY_RE = re.compile(
    r"\bgit\s+(-C\s+\S+\s+)?(diff|log|rev-list|show|blame|merge-base|submodule)\b"
    r"|merge-base|HEAD\^|HEAD~|BASE_SHA|BASE_REF|GITHUB_BASE|GITHUB_EVENT_PATH"
    r"|guard_delta|CI_PATHS_FILE|CMUX_GUARDS_BASE_SHA|CMUX_GUARDS_HEAD_SHA|CMUX_NEW_RED_ONLY"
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
    if e.get("CMUX_SHELL_GUARDS_NO_PRISM_CACHE", "").strip().lower() in ("1", "true", "yes"):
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
    scope_prefix = f"{_PRISM_SHELL_AC_SCOPE}/"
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
) -> dict | None:
    own_session = _PrismUnixSession(sock_path, timeout=_PRISM_IO_TIMEOUT_S) if session is None else None
    active = session if session is not None else own_session
    try:
        res = active.request(
            "GET",
            f"/v1/ac/{_PRISM_SHELL_AC_SCOPE}/{digest_hex}",
            max_read=_PRISM_MAX_BODY_BYTES + 16384,
        )
        if res is None or res[0] != 200:
            return None
        data = json.loads(res[1].decode("utf-8"))
        if not isinstance(data, dict):
            return None
        if data.get("schema") != _PRISM_SHELL_AC_SCHEMA or data.get("ok") is not True:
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
            f"/v1/ac/{_PRISM_SHELL_AC_SCOPE}/{digest_hex}",
            body=body,
            headers={
                "Content-Type": "application/json",
                "Content-Length": str(len(body)),
                "X-Prism-TTL-Seconds": str(_PRISM_SHELL_AC_TTL_S),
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
    ignoring untracked `__pycache__` / `.pyc` / `.pyo` files.
    """
    try:
        proc = _PRISM_SUBPROCESS_RUN(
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
    rels=None,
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
    """Return `(overlay_map, overlay_digest)` when dirty/untracked paths exist ONLY under ci-stable overlay roots."""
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
        proc = _PRISM_SUBPROCESS_RUN(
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


def _prism_build_guard_keys(
    repo: Path,
    names: list[str],
    closures: dict[str, set[str]],
    *,
    overlay_map: dict[str, tuple[str, str]] | None = None,
    overlay_digest: str = "",
    overlay_scan: dict[str, bool] | None = None,
    overlay_usage: dict[str, object] | None = None,
) -> dict[str, str]:
    """Compute per-guard content-addressed prismd AC keys for clean-tree shell guards.

    - Fail-closed (omits key) for any guard that reads a submodule, is missing/unreadable, or
      whose source (or reached helper) reads git history/diffs/BASE_SHA/CI_PATHS_FILE.
    - Tier A (cross-commit scoped): uses guard_step_inputs.py's closed input graph unioned with
      shell_guards_reading_changes' own read closure against a single `git ls-files --stage -z`
      snapshot merged with any ci-stable overlay files under `scripts/ci/` and `tests/`, so
      unrelated edits/commits never invalidate unchanged guards.
    - Tier B (whole-tree non-diff-sensitive): keys on `HEAD^{tree}` + `HEAD^1^{tree}` + `overlay_digest`
      when a pure guard walks the repo root or has dynamic non-diff reads.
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
    all_tracked_sorted = sorted(stage_map.keys())
    subs = set(submodules(repo))
    text_cache: dict[str, str] = {}

    def _read_text(rel: str) -> str:
        if rel not in text_cache:
            try:
                text_cache[rel] = (repo / rel).read_text(encoding="utf-8", errors="replace")
            except OSError:
                text_cache[rel] = ""
        return text_cache[rel]

    keys: dict[str, str] = {}
    for guard in names:
        closure = closures.get(guard) or {guard}
        if submodules_read(guard, repo, closure):
            continue
        guard_text = _read_text(guard)
        if not guard_text or _PRISM_DIFF_OR_HISTORY_RE.search(guard_text):
            continue
        diff_sensitive = False
        for rel in sorted(closure | {guard}):
            if rel == guard or not rel.endswith((".sh", ".bash", ".py")):
                continue
            if _PRISM_DIFF_OR_HISTORY_RE.search(_read_text(rel)):
                diff_sensitive = True
                break
        if diff_sensitive:
            continue

        base_doc = {
            "schema": _PRISM_SHELL_AC_SCHEMA,
            "guard": guard,
            "runner_sha256": runner_sha,
            "platform": sys.platform,
            "arch": platform.machine(),
            "py": f"{sys.version_info.major}.{sys.version_info.minor}",
            "today": today_key,
        }

        scoped_inputs: list[list[str]] | None = None
        if gsi_mod is not None and gsi_tree is not None:
            try:
                inp = gsi_mod.step_inputs(gsi_tree, f"bash {guard}", None, frozenset())
            except Exception:  # noqa: BLE001
                inp = None
            if inp is not None:
                reads_sub = False
                for reached_file in inp.files:
                    txt = _read_text(reached_file)
                    if reached_file != guard and _PRISM_DIFF_OR_HISTORY_RE.search(txt):
                        diff_sensitive = True
                        break
                    if subs and any(sub in subs for sub in READS_SUBMODULE.findall(txt)):
                        reads_sub = True
                        break
                if diff_sensitive or reads_sub:
                    continue
                if not inp.whole and not inp.opaque:
                    matched: list[list[str]] = []
                    resolve_ok = True
                    for rel in all_tracked_sorted:
                        if rel == guard or rel in closure or inp.reaches(rel):
                            resolved = _resolve_stage_entry(rel)
                            if resolved is None:
                                resolve_ok = False
                                break
                            matched.append([rel, resolved[0], resolved[1]])
                    if not resolve_ok:
                        continue
                    for rel in sorted((inp.files | inp.data | closure) - stage_map.keys()):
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
        keys[guard] = hashlib.sha256(
            json.dumps(key_doc, sort_keys=True, separators=(",", ":")).encode("utf-8")
        ).hexdigest()
    if overlay_usage is not None:
        overlay_usage["rels"] = used_overlay_rels
        overlay_usage["full"] = used_full_overlay
        overlay_usage["full_digest"] = full_overlay_digest[0]
        overlay_usage["bound_map"] = {r: ov_cache[r] for r in used_overlay_rels if r in ov_cache}
    return keys


def run_guards(
    names: list[str],
    closures: dict[str, set[str]],
    *,
    jobs: int | None = None,
    no_prism_cache: bool = False,
) -> list[str]:
    if not names:
        return []
    prism_sock = "" if no_prism_cache else _prism_resolve_socket()
    prism_head = ""
    prism_overlay_usage: dict[str, object] = {}
    prism_keys: dict[str, str] = {}
    prism_hits: dict[str, str] = {}
    overlay_scan = _prism_overlay_scan(ROOT) if prism_sock else None
    if prism_sock and overlay_scan is not None:
        prism_head = _prism_git(ROOT, "rev-parse", "--verify", "HEAD") or ""
        if prism_head:
            prism_keys = _prism_build_guard_keys(
                ROOT, names, closures, overlay_scan=overlay_scan, overlay_usage=prism_overlay_usage
            )
            if prism_keys:
                with _PrismUnixSession(prism_sock, timeout=_PRISM_IO_TIMEOUT_S) as prism_session:
                    present = _prism_ac_has(prism_sock, list(prism_keys.values()), session=prism_session)
                    for guard, digest in prism_keys.items():
                        if digest in present:
                            cached = _prism_ac_get(prism_sock, digest, session=prism_session)
                            if cached is not None:
                                prism_hits[guard] = cached["output"]

    pending_writes: list[tuple[str, str]] = []
    cached_count = 0

    def _flush_prism_writes() -> None:
        post_scan = _prism_overlay_scan(ROOT) if (pending_writes and prism_sock and prism_head) else None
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
            pending_writes
            and prism_sock
            and prism_head
            and post_ok
            and _prism_git(ROOT, "rev-parse", "--verify", "HEAD") == prism_head
        ):
            with _PrismUnixSession(prism_sock, timeout=_PRISM_IO_TIMEOUT_S) as prism_session:
                for guard, output in pending_writes:
                    digest = prism_keys.get(guard)
                    if not digest:
                        continue
                    if len(output.encode("utf-8", errors="replace")) > _PRISM_MAX_OUTPUT_BYTES:
                        continue
                    _prism_ac_put(
                        prism_sock,
                        digest,
                        {
                            "schema": _PRISM_SHELL_AC_SCHEMA,
                            "ok": True,
                            "guard": guard,
                            "output": output,
                        },
                        session=prism_session,
                    )
        if cached_count > 0:
            print(
                f"shell_guards_reading_changes: {cached_count}/{len(names)} guard(s) cached (prismd)",
                flush=True,
            )

    workers = min(worker_jobs(jobs), len(names))
    if workers <= 1:
        failed = []
        with tempfile.TemporaryDirectory(prefix="shell-guards-") as tmpdir:
            tmp = Path(tmpdir)
            for idx, guard in enumerate(names):
                if guard in prism_hits:
                    cached_count += 1
                    _emit_guard_block(guard, [], {}, 0, False, prism_hits[guard])
                    continue
                subs = needed_submodules(guard, ROOT, closures.get(guard))
                if guard in prism_keys and not subs:
                    code, timed_out, output = _run_one_captured(guard, tmp / f"{idx}.log")
                    _emit_guard_block(guard, [], {}, code, timed_out, output)
                    if code == 0 and not timed_out:
                        pending_writes.append((guard, output))
                    if code:
                        failed.append(guard)
                    continue
                print(f"::group::{guard}", flush=True)
                code = 0
                for sub in subs:
                    print(f"{guard} reads the {sub} submodule: bash scripts/ci/init-submodule.sh {sub}", flush=True)
                    code = code or subprocess.run(["bash", "scripts/ci/init-submodule.sh", sub], cwd=ROOT).returncode
                try:
                    if not code:
                        code = run_bounded(["bash", guard], cwd=ROOT, timeout=GUARD_TIMEOUT).returncode
                except subprocess.TimeoutExpired:
                    print(f"{guard} ran past {GUARD_TIMEOUT}s", flush=True)
                    code = 124
                print("::endgroup::", flush=True)
                if code:
                    print(f"FAILED {guard} (exit {code})", flush=True)
                    failed.append(guard)
        _flush_prism_writes()
        return failed

    # Initialize every needed submodule once serially before starting parallel
    # guard workers so two guards never race on `git submodule update`.
    guard_subs: dict[str, list[str]] = {}
    unique_subs: list[str] = []
    seen_subs: set[str] = set()
    for guard in names:
        if guard in prism_hits:
            guard_subs[guard] = []
            continue
        subs = needed_submodules(guard, ROOT, closures.get(guard))
        guard_subs[guard] = subs
        for sub in subs:
            if sub not in seen_subs:
                seen_subs.add(sub)
                unique_subs.append(sub)

    sub_results: dict[str, tuple[int, str]] = {}
    for sub in unique_subs:
        proc = subprocess.run(
            ["bash", "scripts/ci/init-submodule.sh", sub],
            cwd=ROOT,
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            text=True,
            errors="replace",
        )
        sub_results[sub] = (proc.returncode, proc.stdout or "")

    failed: list[str] = []
    done: dict[int, tuple[int, bool, str]] = {}
    next_idx = 0

    def flush_ready() -> None:
        nonlocal next_idx
        while next_idx in done:
            code, timed_out, output = done.pop(next_idx)
            guard = names[next_idx]
            _emit_guard_block(guard, guard_subs[guard], sub_results, code, timed_out, output)
            if code:
                failed.append(guard)
            next_idx += 1

    uncached_work: list[tuple[int, str]] = []
    for idx, guard in enumerate(names):
        if guard in prism_hits:
            cached_count += 1
            done[idx] = (0, False, prism_hits[guard])
            continue
        sub_code = 0
        for sub in guard_subs[guard]:
            sub_code = sub_code or sub_results[sub][0]
        if sub_code:
            done[idx] = (sub_code, False, "")
        else:
            uncached_work.append((idx, guard))

    if not uncached_work:
        flush_ready()
        _flush_prism_writes()
        return failed

    with tempfile.TemporaryDirectory(prefix="shell-guards-") as tmpdir:
        tmp = Path(tmpdir)
        with ThreadPoolExecutor(max_workers=min(workers, len(uncached_work))) as pool:
            futures = {
                pool.submit(_run_one_captured, guard, tmp / f"{idx}.log"): (idx, guard)
                for idx, guard in uncached_work
            }
            flush_ready()
            for future in as_completed(futures):
                idx, guard = futures[future]
                code, timed_out, output = future.result()
                if code == 0 and not timed_out and guard in prism_keys:
                    pending_writes.append((guard, output))
                done[idx] = (code, timed_out, output)
                flush_ready()
    _flush_prism_writes()
    return failed


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
