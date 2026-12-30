#!/usr/bin/env python3
"""Run the CI guard suite from .github/workflows/ci-guards.yml, fast.

ci-guards.yml stays the one list of guard steps. This reads it and runs every
`run:` step of its guard jobs outside GitHub Actions, one worker per job/matrix
group, steps in file order within a group. The same runner backs:

  scripts/ci/guards-local.sh           a dev Mac, seconds, no build
  ci.yml and ci-fast-guards.yml        the "CI fast guards" checks

A `uses:` step is not run. Checkout is the working tree itself, and the two
Python dependency steps are replaced by one shared virtualenv (PYTHON_PACKAGES
below). setup-bun and setup-python expect `bun` and `python3` on PATH.

A full run on a clean tree writes a pass stamp for HEAD, which the agent merge
guard (cmuxterm-hq tools/agent-guards) accepts in place of the CI check:
  ${XDG_CACHE_HOME:-~/.cache}/cmux-guards/pass/<sha>

`--step NAME` runs only the named steps (a stateful group also runs the steps
before them), in seconds. `--root DIR` runs another checkout's ci-guards.yml
and tests with this runner, and `--results FILE` writes each step's outcome as
JSON; guard_attribution.py uses the three to find the commit that first fails
a step. A step that runs several independent checks (tests/test_ci_self_hosted_guard.sh)
reports each one through $CMUX_GUARD_CHECK_RESULTS ("<passed 0|1><TAB><check>"
lines), and --results lists each as "<step> :: <check>" beside the step, so
guards_new_reds.py compares checks, not just steps: one check red on the base
cannot mask a different check red on the change. `--json PATH` writes the full plan and every step's result, which
scripts/ci/merge_main.py uses to tell a failure the branch inherited from main
from one it introduced.
"""

from __future__ import annotations

import argparse
import concurrent.futures
import contextlib
import dataclasses
from datetime import datetime, timezone
import fcntl
import hashlib
import http.client
import json
import os
import pwd
import re
import signal
import socket
import stat
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path
from typing import Callable, Collection
sys.path.insert(0, str(Path(__file__).resolve().parent))
import gh_expressions  # noqa: E402  (finds each ${{ }}: a regex cuts at a }} in a string)
try:
    from ci_process_tree import usable_cpus  # noqa: E402  (the slot's CPUs, not the host's)
except ImportError:  # a sparse checkout without it
    def usable_cpus() -> int:
        return os.cpu_count() or 4
sys.path.append(os.path.join(os.path.dirname(os.path.abspath(__file__)), '..', 'cmux-next'))
try:
    from safe_log import safe_print  # noqa: E402  (a line in a cleanup path never skips the kill)
except ImportError:  # a copy of this script outside scripts/: the same helper (scripts/cmux-next/safe_log.py)
    def safe_print(*args, **kwargs):
        try:
            print(*args, **kwargs)
        except (BrokenPipeError, OSError, ValueError):
            pass

ROOT = Path(__file__).resolve().parents[2]
RUNNER_ROOT = ROOT  # this runner's own checkout; ROOT moves to --root's
WORKFLOW = ROOT / ".github/workflows/ci-guards.yml"
GUARD_JOBS = (
    "workflow-guard-submodule-forward-only",
    "workflow-guard-tests",
    "workflow-guard-history",
    "workflow-guard-cli-scripts",
    "workflow-guard-source-lints",
)
# Steps that install the guard Python dependencies into a per-job venv. The
# runner provides one shared venv with PYTHON_PACKAGES instead. If a step is
# renamed, `--list` fails, so this cannot silently stop matching.
DEPENDENCY_STEPS = {
    "Prepare workflow guard Python dependencies",
    "Install workflow guard Python dependencies",
}
PYTHON_PACKAGES = ("PyYAML==6.0.3", "bashlex==0.18")
# Steps that prepare an Actions runner's reused workspace, never a guard: the submodule reset deinits every
# submodule, so run inside the parallel groups it would race release-notary's ghostty-next checkout.
WORKSPACE_STEPS = {
    "Drop stale submodule checkouts (self-hosted reused workspace)",
}
# Steps whose `if:` tests the event, which does not apply off Actions. Any
# other condition beyond `matrix.group == '...'` fails the plan rather than
# silently dropping a step.
EVENT_CONDITION_STEPS = {
    # The history job binds the synthetic merge base; run_steps binds it
    # directly (PACKAGE_RESOLVED_POLICY_BASE_REF).
    "Bind package policy to synthetic merge base",
    # A manual dispatch's shallow checkout fetches main's history; a local
    # checkout already has it, so a local run is never a dispatch.
    "Fetch main history for a manual dispatch",
}
# The groups the "CI fast guards" check and a default local run cover: the
# workflow, scripts/ci and repository-variable contracts. `--all` runs every
# guard group, as ci.yml's routed `guards` job does for a CI change.
FAST_GROUPS = ("ci",)
# Steps that assert Linux-only behavior (GNU tools, /proc, a Linux workload
# profile). They run in CI; a macOS run skips them and says so.
LINUX_ONLY_STEPS = {
    "Validate CMUX workload profile contract",
    # Their pinned zizmor and gitleaks release binaries are Linux builds (scripts/static-analysis/).
    "Fail on a workflow security hole this change adds (zizmor)",
    "Fail on a secret this change commits (gitleaks)",
}
# Linux-only wrappers whose payload is portable: off Linux, run the payload.
# The workload profile runner refuses macOS, but ci-guard.sh's commands (the
# self-hosted runner policy among them) run anywhere.
PORTABLE_SUBSTITUTES = {
    "Run canonical CMUX CI guard profile": "scripts/ci/run_ci_guard_payload.sh",
}
# A guard step may run for several matrix groups. Keep the optional fast-guard
# gate attached to each group term, while rejecting any other expression
# instead of silently dropping a step from the local plan.
GROUP_CONDITION = re.compile(r"matrix\.group\s*==\s*'([a-z0-9-]+)'")
GROUP_TERM = re.compile(
    r"matrix\.group\s*==\s*'[a-z0-9-]+'\s*"
    r"(?:&&\s*steps\.fast-guard\.outputs\.skip\s*!=\s*'true'\s*)?"
)
GROUP_EXPRESSION = re.compile(
    rf"(?:{GROUP_TERM.pattern})(?:\s*\|\|\s*(?:{GROUP_TERM.pattern}))*"
)
# The prefix every workflow-guard-tests step carries so a red guard does not
# skip the rest of its group.
KEEP_GOING = re.compile(r"!cancelled\(\)\s*&&\s*(.+)")
EXPRESSION = gh_expressions.STRIPPED  # a tokenizer: a `}}` in a string literal does not end it
SHELL = ["bash", "--noprofile", "--norc", "-eo", "pipefail"]
# Steps run in their own sessions, so Ctrl-C reaches only this process; it
# stops queued steps and kills the running ones' process groups.
STOPPING = threading.Event()
RUNNING: set[int] = set()
RUNNING_LOCK = threading.Lock()
# Steps that install packages with apt-get hold the dpkg and apt list locks, so
# two at once fail ("Could not get lock /var/lib/dpkg/lock-frontend"). They take
# turns, host-wide, so concurrent guard runs on one runner host wait too. Not
# "cmux-": tests rewrite the workflows' fixed /tmp/cmux-* paths.
APT_GET = re.compile(r"\bapt-get\b")
APT_LOCK = Path("/tmp/ci-guards-apt.lock")
APT_TURN = threading.Lock()


def stop_running() -> None:
    STOPPING.set()
    with RUNNING_LOCK:
        pids = list(RUNNING)
    for pid in pids:
        try:
            os.killpg(pid, signal.SIGKILL)
        except (ProcessLookupError, PermissionError):
            pass



def interrupt_on_term(signum, frame) -> None:
    """SIGTERM (a caller's `timeout`) stops the run as Ctrl-C does: the running steps'
    process groups are killed, not left behind as orphans."""
    raise KeyboardInterrupt


TIMED_OUT = threading.Event()


def time_out() -> None:
    """--deadline passed: stop the run the way SIGTERM does (a mini has no GNU `timeout` to do it from outside)."""
    TIMED_OUT.set()
    os.kill(os.getpid(), signal.SIGTERM)


def cache_root() -> Path:
    base = os.environ.get("XDG_CACHE_HOME") or str(Path.home() / ".cache")
    return Path(base) / "cmux-guards"


@dataclasses.dataclass
class Step:
    name: str
    run: str
    env: dict[str, str]
    working_directory: str | None
    # The step's own `timeout-minutes`, which Actions applies to it in CI.
    # None: unbounded here, as in CI (the job's timeout still applies there).
    timeout_minutes: float | None = None


@dataclasses.dataclass
class Unit:
    job: str
    group: str | None
    steps: list[Step]

    @property
    def label(self) -> str:
        return f"{self.job} / {self.group}" if self.group else self.job


@dataclasses.dataclass
class StepResult:
    unit: Unit
    step: Step
    ok: bool | None  # None: skipped on this platform
    seconds: float
    output: str
    # The step's own checks, when it reports them (CHECK_RESULTS_ENV).
    checks: dict[str, bool] = dataclasses.field(default_factory=dict)
    cached: bool = False


CHECK_RESULTS_ENV = "CMUX_GUARD_CHECK_RESULTS"
CHECK_SEPARATOR = " :: "


def read_check_results(path: Path) -> dict[str, bool]:
    """A step's per-check outcomes: "<passed 0|1><TAB><check>" lines."""
    checks: dict[str, bool] = {}
    if not path.exists():
        return checks
    for line in path.read_text(errors="replace").splitlines():
        passed, sep, name = line.partition("\t")
        if sep and name.strip() and passed in ("0", "1"):
            name = name.strip()
            checks[name] = checks.get(name, True) and passed == "1"
    return checks


def load_yaml(path: Path):
    try:
        import yaml  # type: ignore
    except ImportError:
        sys.exit("run_ci_guards.py needs PyYAML; run it through scripts/ci/guards-local.sh")
    with path.open(encoding="utf-8") as handle:
        return yaml.load(handle, Loader=getattr(yaml, "CSafeLoader", yaml.SafeLoader))


def step_groups(condition: str) -> tuple[set[str], bool]:
    """Groups named by a step `if:`, and whether anything else is in it."""
    wrapped = condition.strip()
    if not wrapped:
        return set(), False
    if wrapped.startswith("${{") and wrapped.endswith("}}"):
        expression = wrapped[3:-2].strip()
        # `!cancelled() && <groups>` keeps a group running past a red step in
        # CI; a local run already runs every step, so only the groups count.
        keep_going = KEEP_GOING.fullmatch(expression)
        if keep_going:
            expression = keep_going.group(1).strip()
            if expression.startswith("(") and expression.endswith(")"):
                expression = expression[1:-1].strip()
        if GROUP_EXPRESSION.fullmatch(expression):
            return set(GROUP_CONDITION.findall(expression)), False
    return set(GROUP_CONDITION.findall(condition)), True


class PlanError(Exception):
    pass


def resolve(value: str, context: dict[str, str]) -> str:
    def replace(match: re.Match[str]) -> str:
        expression = match.group(1)
        if expression in context:
            return context[expression]
        # `a || b` fallbacks over event fields: the first known non-empty one.
        # A term this runner does not know is an error, not an empty string:
        # an empty value could quietly turn a check off here but not in CI.
        parts = [p.strip() for p in expression.split("||")]
        unknown = [p for p in parts if p not in context and not re.fullmatch(r"'[^']*'", p)]
        if unknown:
            raise PlanError(f"ci-guards.yml uses ${{{{ {expression} }}}}, which run_ci_guards.py cannot resolve")
        for part in parts:
            value = context[part] if part in context else part.strip("'")
            if value:
                return value
        return ""

    return EXPRESSION.sub(replace, str(value))


def plan(workflow: dict, base_sha: str, head_sha: str) -> list[Unit]:
    jobs = workflow["jobs"]
    units: list[Unit] = []
    for job_name in GUARD_JOBS:
        job = jobs.get(job_name)
        if job is None:  # an older checkout (--root) that predates this guard job
            continue
        matrix = (job.get("strategy") or {}).get("matrix") or {}
        groups = matrix.get("group")
        if isinstance(groups, str):
            # workflow-guard-tests reads its groups from a routed input. Run
            # every group any step names.
            groups = sorted(
                {g for s in job["steps"] for g in step_groups(str(s.get("if", "")))[0]}
            )
        for group in groups or [None]:
            context = {
                "matrix.group": group or "",
                "github.sha": head_sha,
                "github.token": "",
                "github.event.pull_request.head.sha": head_sha,
                "github.event.pull_request.base.sha": base_sha,
                # Outside Actions there is no PR base branch name. Fetch the
                # explicit local comparison revision instead.
                "github.event.pull_request.base.ref": base_sha,
                "github.event.merge_group.base_ref": base_sha,
                "github.event.merge_group.base_sha": base_sha,
                "github.event.before": base_sha,
            }
            steps: list[Step] = []
            for raw in job["steps"]:
                name = str(raw.get("name") or raw.get("uses") or raw.get("run", "")[:40])
                condition = str(raw.get("if", ""))
                named, other = step_groups(condition)
                if name in EVENT_CONDITION_STEPS:
                    continue
                if other:
                    raise PlanError(f"step {name!r} has a condition run_ci_guards.py cannot evaluate: {condition}")
                if named and group not in named:
                    continue
                if "uses" in raw or name in DEPENDENCY_STEPS or name in WORKSPACE_STEPS:
                    continue
                env = {k: resolve(v, context) for k, v in (raw.get("env") or {}).items()}
                steps.append(
                    Step(
                        name=name,
                        run=resolve(raw["run"], context),
                        env=env,
                        working_directory=raw.get("working-directory"),
                        timeout_minutes=step_timeout_minutes(raw.get("timeout-minutes"), context),
                    )
                )
            if steps:
                units.append(Unit(job=job_name, group=group, steps=steps))
    return units


def step_timeout_minutes(value, context: dict[str, str]) -> float | None:
    """A step's `timeout-minutes` as a number of minutes, or None when it has
    none or it is an expression this runner cannot resolve to a number."""
    if value is None or isinstance(value, bool):
        return None
    if isinstance(value, (int, float)):
        return float(value) if value > 0 else None
    try:
        minutes = float(resolve(str(value), context))
    except (ValueError, PlanError):
        return None
    return minutes if minutes > 0 else None


def read_env_file(path: Path) -> dict[str, str]:
    values: dict[str, str] = {}
    if not path.exists():
        return values
    lines = path.read_text().splitlines()
    index = 0
    while index < len(lines):
        line = lines[index]
        index += 1
        if "<<" in line and "=" not in line.split("<<", 1)[0]:
            key, delimiter = line.split("<<", 1)
            body = []
            while index < len(lines) and lines[index] != delimiter:
                body.append(lines[index])
                index += 1
            index += 1
            values[key] = "\n".join(body)
        elif "=" in line:
            key, value = line.split("=", 1)
            values[key] = value
    return values


def hands_state(step: Step) -> bool:
    """A step whose effect a later step reads: a submodule, GITHUB_ENV/GITHUB_PATH, or a folder's install."""
    return bool(
        step.working_directory
        or "git submodule" in step.run
        or "init-submodule.sh" in step.run
        or "GITHUB_ENV" in step.run
        or "GITHUB_PATH" in step.run
    )


def is_stateful(unit: Unit) -> bool:
    """Steps that hand state to later steps must run in order."""
    return any(hands_state(step) for step in unit.steps)


def ordered_split(unit: Unit) -> int:
    """How many of a stateful group's steps run in order; the rest run in parallel after them.

    A step reads what the steps before it handed on, so the steps up to the last one that hands state
    keep their order. After it, a step hands nothing on, so the rest are independent, as a stateless
    group's are, and wait only for that ordered head. release-notary initializes ghostty-next in its
    first step and nothing after it hands state, yet ran its 124 steps one by one, the guard group's
    longest chain. State passed through GITHUB_ENV or GITHUB_PATH lives in the ordered head's own
    sandbox, so such a group keeps every step in order."""
    if any("GITHUB_ENV" in step.run or "GITHUB_PATH" in step.run for step in unit.steps):
        return len(unit.steps)
    last = max(index for index, step in enumerate(unit.steps) if hands_state(step))
    return last + 1


def needs_clean_tree(steps: list[Step]) -> bool:
    """The workload profile runner refuses a checkout with source changes, and
    other steps (a submodule init) change the shared checkout while they run,
    so a task holding it runs in a clean copy of HEAD of its own (run_in_clean_copy)."""
    return any("cmux_workload_profile.py run" in step.run for step in steps)


def run_in_clean_copy(
    unit: Unit,
    steps: list[Step],
    base_env: dict[str, str],
    base_sha: str,
    keep_going: bool,
    on_result: Callable[[StepResult], None] | None = None,
) -> list[StepResult]:
    """Run a clean-tree task in a detached worktree of HEAD, beside the parallel steps.

    It ran alone before every other step, so 15 of 16 workers sat idle through its 146-168 s (the canonical
    guard profile, cmux-next guard group logs, 2026-11-21). A worktree of its own is clean whatever the other
    steps write. Its output names the shared checkout, so the head's and the base's failures still compare.
    No worktree (git refuses): it runs in the shared checkout, and may see what the other steps write."""
    scratch = Path(tempfile.mkdtemp(prefix="guard-clean-"))
    copy = scratch / "tree"
    made = subprocess.run(
        ["git", "worktree", "add", "--quiet", "--detach", str(copy), "HEAD"],
        cwd=ROOT, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True,
    )
    if made.returncode != 0:
        safe_print(f"cmux guards: no clean worktree for {unit.label} ({made.stdout.strip()[-200:]}); "
                   "it runs in the shared checkout", flush=True)
        subprocess.run(["rm", "-rf", str(scratch)], check=False)
        return run_steps(unit, steps, base_env, base_sha, keep_going, on_result)

    def named_here(result: StepResult) -> StepResult:
        return dataclasses.replace(result, output=result.output.replace(str(copy), str(ROOT)))

    try:
        return [named_here(r) for r in run_steps(
            unit, steps, base_env, base_sha, keep_going,
            (lambda r: on_result(named_here(r))) if on_result is not None else None, root=copy)]
    finally:
        subprocess.run(["git", "worktree", "remove", "--force", str(copy)], cwd=ROOT, stdin=subprocess.DEVNULL,
                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=False)
        subprocess.run(["rm", "-rf", str(scratch)], check=False)
        subprocess.run(["git", "worktree", "prune"], cwd=ROOT, stdin=subprocess.DEVNULL,
                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=False)


def skipped_here(step: Step) -> bool:
    return sys.platform != "linux" and step.name in LINUX_ONLY_STEPS


_PRISM_GUARDS_AC_SCOPE = "ci-guards"
_ACTIVE_PRISM_CTX: dict | None = None
_PRISM_GUARDS_AC_SCHEMA = "cmux-run-ci-guards/v1"
_PRISM_GUARDS_AC_TTL_S = 604800
_PRISM_GUARDS_CONNECT_TIMEOUT_S = 0.5
_PRISM_GUARDS_IO_TIMEOUT_S = 2.0
_PRISM_GUARDS_MAX_OUTPUT_BYTES = 56000
_PRISM_GUARDS_MAX_BODY_BYTES = 60000
_PRISM_GUARDS_HAS_BATCH_SIZE = 256
_PRISM_OVERLAY_ROOTS = ("scripts/ci", "tests")
_PRISM_UNCACHEABLE_JOBS = frozenset({
    "workflow-guard-history",
    "workflow-guard-submodule-forward-only",
})
_PRISM_DIFF_OR_HISTORY_RE = re.compile(
    r"\bgit\s+(-C\s+\S+\s+)?(diff|log|rev-list|show|blame|merge-base|submodule)\b"
    r"|merge-base|HEAD\^|HEAD~|BASE_SHA|BASE_REF|GITHUB_BASE|GITHUB_EVENT_PATH|PACKAGE_RESOLVED_POLICY_BASE_REF"
)


class _PrismUnixConn(http.client.HTTPConnection):
    def __init__(self, sock_path: str, timeout: float = _PRISM_GUARDS_IO_TIMEOUT_S) -> None:
        super().__init__("localhost", timeout=timeout)
        self._sock_path = sock_path

    def connect(self) -> None:
        s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        s.settimeout(self.timeout)
        s.connect(self._sock_path)
        self.sock = s


class _PrismUnixSession:
    """Reusable HTTP/1.1 keep-alive connection over AF_UNIX to prismd (auto-reconnects once on EOF)."""

    def __init__(self, sock_path: str, timeout: float = _PRISM_GUARDS_IO_TIMEOUT_S) -> None:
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

    def __init__(self, sock_path: str, timeout: float = _PRISM_GUARDS_IO_TIMEOUT_S) -> None:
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



def _prism_is_disabled(env: dict[str, str] | None = None) -> bool:
    e = os.environ if env is None else env
    if e.get("CMUX_PRISMD_DISABLE", "").strip() == "1":
        return True
    if e.get("CMUX_PRISM_DAEMON", "").strip().lower() in ("0", "off", "false", "no"):
        return True
    if e.get("CMUX_GUARDS_NO_PRISM_CACHE", "").strip().lower() in ("1", "true", "yes"):
        return True
    return False


def _prism_probe_socket(path: str, timeout_s: float = _PRISM_GUARDS_CONNECT_TIMEOUT_S) -> bool:
    if not path:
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
    prefix = f"{_PRISM_GUARDS_AC_SCOPE}/"
    present: set[str] = set()
    own_session = _PrismUnixSession(sock_path, timeout=_PRISM_GUARDS_IO_TIMEOUT_S) if session is None else None
    active = session if session is not None else own_session
    try:
        for i in range(0, len(digests), _PRISM_GUARDS_HAS_BATCH_SIZE):
            chunk = digests[i : i + _PRISM_GUARDS_HAS_BATCH_SIZE]
            body = json.dumps({"keys": [prefix + d for d in chunk]}, separators=(",", ":")).encode("utf-8")
            res = active.request(
                "POST",
                "/v1/ac/has",
                body=body,
                headers={"Content-Type": "application/json", "Content-Length": str(len(body))},
                max_read=262144,
            )
            if res is None or res[0] != 200:
                return None
            try:
                data = json.loads(res[1].decode("utf-8"))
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
    own_session = _PrismUnixSession(sock_path, timeout=_PRISM_GUARDS_IO_TIMEOUT_S) if session is None else None
    active = session if session is not None else own_session
    try:
        res = active.request(
            "GET",
            f"/v1/ac/{_PRISM_GUARDS_AC_SCOPE}/{digest_hex}",
            max_read=_PRISM_GUARDS_MAX_BODY_BYTES + 16384,
        )
        if res is None or res[0] != 200:
            return None
        data = json.loads(res[1].decode("utf-8"))
        if not isinstance(data, dict):
            return None
        if data.get("schema") != _PRISM_GUARDS_AC_SCHEMA or data.get("ok") is not True:
            return None
        if not isinstance(data.get("output"), str) or not isinstance(data.get("checks"), dict):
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
    if len(body) > _PRISM_GUARDS_MAX_BODY_BYTES:
        return False
    own_session = _PrismUnixSession(sock_path, timeout=_PRISM_GUARDS_IO_TIMEOUT_S) if session is None else None
    active = session if session is not None else own_session
    try:
        res = active.request(
            "PUT",
            f"/v1/ac/{_PRISM_GUARDS_AC_SCOPE}/{digest_hex}",
            body=body,
            headers={
                "Content-Type": "application/json",
                "Content-Length": str(len(body)),
                "X-Prism-TTL-Seconds": str(_PRISM_GUARDS_AC_TTL_S),
            },
            max_read=4096,
        )
        return res is not None and 200 <= res[0] < 300
    except Exception:  # noqa: BLE001 - fail-open local cache
        return False
    finally:
        if own_session is not None:
            own_session.close()


def _git_optional(*args: str) -> str:
    try:
        proc = subprocess.run(
            ["git", *args],
            cwd=ROOT,
            capture_output=True,
            text=True,
            timeout=10,
            check=False,
        )
    except (OSError, subprocess.SubprocessError):
        return ""
    return proc.stdout.strip() if proc.returncode == 0 else ""


def _prism_is_overlay_rel(rel: str) -> bool:
    norm = rel.rstrip("/")
    for root in _PRISM_OVERLAY_ROOTS:
        if norm == root or norm.startswith(root + "/"):
            return True
    return False


def _prism_is_pycache_rel(rel: str) -> bool:
    parts = rel.rstrip("/").split("/")
    return "__pycache__" in parts or parts[-1].endswith((".pyc", ".pyo"))


def _prism_overlay_scan(repo: Path) -> dict[str, tuple[str, Path | None, str]] | None:
    """Validate repo cleanliness (only `_PRISM_OVERLAY_ROOTS` dirty, zero symlinks/special files).

    Returns `{rel: (code, full_path_or_None_if_deleted, mode_str)}` without hashing all file bytes.
    """
    try:
        proc = subprocess.run(
            ["git", "-C", str(repo), "status", "--porcelain", "-z", "--untracked-files=all"],
            capture_output=True,
            timeout=10,
            start_new_session=True,
            check=False,
        )
    except (OSError, subprocess.SubprocessError):
        return None
    if proc.returncode != 0:
        return None
    if not proc.stdout:
        return {}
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
        if not _prism_is_overlay_rel(rel):
            return None
        if code == "??" and _prism_is_pycache_rel(rel):
            continue
        records[rel] = code
        if code[0] in ("R", "C") or code[1] in ("R", "C"):
            if idx >= len(tokens) or not tokens[idx]:
                return None
            orig = os.fsdecode(tokens[idx])
            idx += 1
            if not _prism_is_overlay_rel(orig):
                return None
            records.setdefault(orig, code)
    if not records:
        return {}
    try:
        repo_real = os.path.realpath(str(repo))
    except OSError:
        return None
    verified_parents: set[str] = set()
    scanned: dict[str, tuple[str, Path | None, str]] = {}
    for rel in sorted(records):
        code = records[rel]
        parent_rel = os.path.dirname(rel)
        if parent_rel not in verified_parents:
            parent_path = os.path.join(str(repo), parent_rel) if parent_rel else str(repo)
            expected_parent = os.path.join(repo_real, parent_rel) if parent_rel else repo_real
            try:
                if os.path.realpath(parent_path) != expected_parent:
                    return None
            except OSError:
                return None
            verified_parents.add(parent_rel)
        full = repo / rel
        try:
            st = os.lstat(full)
        except FileNotFoundError:
            scanned[rel] = (code, None, "")
            continue
        except OSError:
            return None
        if not stat.S_ISREG(st.st_mode):
            return None
        scanned[rel] = (code, full, f"{stat.S_IMODE(st.st_mode):04o}")
    return scanned


def _prism_overlay_digest_from_scan(
    scanned: dict[str, tuple[str, Path | None, str]],
    *,
    relevant_paths: Collection[str] | None = None,
    file_digest_cache: dict[str, str] | None = None,
) -> str | None:
    if not scanned:
        return ""
    relevant_set = None if relevant_paths is None else frozenset(relevant_paths)
    hashed_any = False
    h = hashlib.sha256()
    for rel in sorted(scanned):
        if relevant_set is not None and rel not in relevant_set:
            continue
        code, full, mode_str = scanned[rel]
        if full is None:
            hashed_any = True
            h.update(rel.encode("utf-8") + b"\0" + code.encode("ascii") + b"\0deleted\n")
            continue
        if file_digest_cache is not None and rel in file_digest_cache:
            file_dig = file_digest_cache[rel]
        else:
            try:
                file_dig = hashlib.sha256(full.read_bytes()).hexdigest()
            except OSError:
                return None
            if file_digest_cache is not None:
                file_digest_cache[rel] = file_dig
        hashed_any = True
        h.update(
            rel.encode("utf-8")
            + b"\0"
            + code.encode("ascii")
            + b"\0"
            + mode_str.encode("ascii")
            + b"\0"
            + file_dig.encode("ascii")
            + b"\n"
        )
    return h.hexdigest() if hashed_any else ""


def _prism_repo_overlay_digest(
    repo: Path,
    *,
    relevant_paths: Collection[str] | None = None,
) -> str | None:
    """Return '' when clean, a sha256 digest when only ci-stable overlay roots (`scripts/ci`, `tests`)
    are modified/untracked/deleted (regular files only, no symlinks), or None on any other dirty path/error."""
    scanned = _prism_overlay_scan(repo)
    if scanned is None:
        return None
    return _prism_overlay_digest_from_scan(scanned, relevant_paths=relevant_paths)


def _prism_step_reads_diff_or_history(unit: Unit, step: Step, effective_run: str, base_sha: str, head_sha: str) -> bool:
    if unit.job in _PRISM_UNCACHEABLE_JOBS:
        return True
    if _PRISM_DIFF_OR_HISTORY_RE.search(effective_run):
        return True
    if base_sha and base_sha in effective_run:
        return True
    if head_sha and head_sha in effective_run:
        return True
    for k, v in step.env.items():
        sv = str(v)
        if _PRISM_DIFF_OR_HISTORY_RE.search(k) or _PRISM_DIFF_OR_HISTORY_RE.search(sv):
            return True
        if base_sha and base_sha in sv:
            return True
        if head_sha and head_sha in sv:
            return True
    return False


def _prism_guard_step_cache_key(
    unit: Unit,
    step: Step,
    *,
    head_sha: str,
    head_tree: str,
    base_sha: str,
    base_tree: str,
    parent_tree: str,
    today_key: dict[str, str],
    overlay_digest: str = "",
) -> str | None:
    if not head_tree or skipped_here(step) or hands_state(step):
        return None
    effective_run = step.run
    if sys.platform != "linux" and step.name in PORTABLE_SUBSTITUTES:
        if not (ROOT / PORTABLE_SUBSTITUTES[step.name]).exists():
            return None
        effective_run = PORTABLE_SUBSTITUTES[step.name]
    if _prism_step_reads_diff_or_history(unit, step, effective_run, base_sha, head_sha):
        return None
    key_doc: dict = {
        "schema": _PRISM_GUARDS_AC_SCHEMA,
        "unit": unit.label,
        "step": step.name,
        "run": effective_run,
        "working_directory": step.working_directory or "",
        "step_env": sorted((k, str(v)) for k, v in step.env.items()),
        "platform": sys.platform,
        "py": f"{sys.version_info.major}.{sys.version_info.minor}",
        "today": today_key,
        "head_tree": head_tree,
        "base_sha": base_sha,
        "base_tree": base_tree,
        "parent_tree": parent_tree,
    }
    if overlay_digest:
        key_doc["overlay_digest"] = overlay_digest
    encoded = json.dumps(key_doc, sort_keys=True, separators=(",", ":")).encode("utf-8")
    return hashlib.sha256(encoded).hexdigest()

def run_steps(
    unit: Unit,
    steps: list[Step],
    base_env: dict[str, str],
    base_sha: str,
    keep_going: bool,
    on_result: Callable[[StepResult], None] | None = None,
    root: Path | None = None,
) -> list[StepResult]:
    """Run steps in order in one job-like sandbox (RUNNER_TEMP, GITHUB_ENV...), in ROOT or ROOT's clean copy."""
    root = root or ROOT
    results: list[StepResult] = []
    # Not "cmux-": tests rewrite the workflows' fixed /tmp/cmux-* paths, and on
    # Linux this directory is under /tmp, so a nested temp path would match.
    with tempfile.TemporaryDirectory(prefix="guard-steps-") as temp:
        temp_path = Path(temp)
        env_file = temp_path / "github_env"
        path_file = temp_path / "github_path"
        runner_temp = temp_path / "runner_temp"
        runner_temp.mkdir()
        env = dict(base_env)
        env.update(
            {
                "RUNNER_TEMP": str(runner_temp),
                "GITHUB_ENV": str(env_file),
                "GITHUB_PATH": str(path_file),
                "GITHUB_OUTPUT": str(temp_path / "github_output"),
                "GITHUB_STEP_SUMMARY": str(temp_path / "github_step_summary"),
                "GITHUB_WORKSPACE": str(root),
            }
        )
        if unit.job == "workflow-guard-history":
            env["PACKAGE_RESOLVED_POLICY_BASE_REF"] = base_sha
        for step in steps:
            if skipped_here(step):
                result = StepResult(unit, step, None, 0.0, "")
                results.append(result)
                if on_result is not None:
                    on_result(result)
                continue
            started = time.monotonic()
            step_env = dict(env)
            step_env.update(read_env_file(env_file))
            extra_path = [p for p in path_file.read_text().splitlines() if p] if path_file.exists() else []
            if extra_path:
                step_env["PATH"] = os.pathsep.join(list(reversed(extra_path)) + [step_env["PATH"]])
            step_env.update(step.env)
            cwd = root / step.working_directory if step.working_directory else root
            if sys.platform != "linux" and step.name in PORTABLE_SUBSTITUTES:
                if not (root / PORTABLE_SUBSTITUTES[step.name]).exists():
                    # An older checkout (--root) that predates the substitute.
                    result = StepResult(unit, step, None, 0.0, "")
                    results.append(result)
                    if on_result is not None:
                        on_result(result)
                    continue
                step = dataclasses.replace(step, run=PORTABLE_SUBSTITUTES[step.name])
            prism_ctx = _ACTIVE_PRISM_CTX
            cache_key = None
            if prism_ctx is not None and len(steps) == 1 and root == ROOT:
                cache_key = prism_ctx["keys"].get((unit.label, step.name))
            if cache_key and prism_ctx is not None:
                present = prism_ctx["present"]
                if present is None or cache_key in present:
                    sess_pool = prism_ctx.get("session_pool")
                    cached_doc = _prism_ac_get(
                        prism_ctx["sock"],
                        cache_key,
                        session=sess_pool.get() if sess_pool is not None else None,
                    )
                    if cached_doc is not None:
                        cached_checks = {str(k): bool(v) for k, v in cached_doc["checks"].items()}
                        result = StepResult(
                            unit,
                            step,
                            True,
                            time.monotonic() - started,
                            cached_doc["output"],
                            cached_checks,
                            cached=True,
                        )
                        results.append(result)
                        if on_result is not None:
                            on_result(result)
                        continue
            check_file = temp_path / "step-checks.tsv"
            check_file.unlink(missing_ok=True)
            step_env[CHECK_RESULTS_ENV] = str(check_file)
            returncode, output = run_step(step, cwd, step_env, temp_path / "step.log")
            checks = read_check_results(check_file)
            result = StepResult(unit, step, returncode == 0, time.monotonic() - started, output, checks)
            if (
                cache_key
                and prism_ctx is not None
                and returncode == 0
                and not STOPPING.is_set()
                and len(output.encode("utf-8", errors="replace")) <= _PRISM_GUARDS_MAX_OUTPUT_BYTES
            ):
                with prism_ctx["lock"]:
                    prism_ctx["pending_writes"].append((cache_key, output, checks))
            results.append(result)
            if on_result is not None:
                on_result(result)
            if returncode != 0 and not keep_going:
                break
    return results


def wait_for(take) -> bool:
    """Retry `take()` until it succeeds (True) or the run is interrupted
    (False), so an interrupted run never stays blocked on another's turn."""
    while not take():
        if STOPPING.is_set():
            return False
        time.sleep(0.2)
    return True


def try_flock(handle) -> bool:
    try:
        fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        return False
    return True


@contextlib.contextmanager
def apt_turn(step: Step):
    """Hold the host-wide apt turn while a step that runs apt-get runs. An
    interrupted wait yields without the turn; run_step then skips the step."""
    if not APT_GET.search(step.run) or not wait_for(lambda: APT_TURN.acquire(timeout=0.2)):
        yield
        return
    try:
        try:
            handle = APT_LOCK.open("a")
        except OSError:
            # Another user's lock file: the in-process turn and apt-get's own
            # DPkg::Lock::Timeout still apply.
            yield
            return
        with handle:
            wait_for(lambda: try_flock(handle))
            yield
    finally:
        APT_TURN.release()


# The exit status of a step killed at its timeout-minutes (GNU timeout's).
STEP_TIMED_OUT = 124


ANNOTATION = ("::warning ", "::warning::", "::notice ", "::notice::")


def passed_step_annotations(output: str) -> list[str]:
    """The `::warning`/`::notice` lines a passing step printed (a warn-only lint), for GitHub to show."""
    return [line for line in output.splitlines() if line.startswith(ANNOTATION)]


def run_step(step: Step, cwd: Path, env: dict[str, str], log_path: Path) -> tuple[int, str]:
    """Run one step in its own session and reap whatever it leaves behind.

    Output goes to a file, not a pipe: a test that leaks a background child
    (several fake a hung process with `signal.pause()`) would otherwise hold
    the pipe open and the runner would wait on it forever. Actions ends a job
    by killing its process tree; this does the same per step.
    """
    with log_path.open("w+", errors="replace") as out, apt_turn(step):
        if STOPPING.is_set():
            return 130, "not started: interrupted"
        proc = subprocess.Popen(
            SHELL + ["-c", step.run],
            cwd=cwd,
            env=env,
            stdin=subprocess.DEVNULL,
            stdout=out,
            stderr=subprocess.STDOUT,
            start_new_session=True,
        )
        with RUNNING_LOCK:
            RUNNING.add(proc.pid)
        # The step's own timeout-minutes, as Actions applies it: a hung step
        # fails by name instead of holding the whole job to its timeout (run
        # 48247644543: the OCR step hung, and CI fast guards ran 10 minutes
        # with 242 of 244 steps done at 86 s, naming nothing).
        limit = step.timeout_minutes * 60 if step.timeout_minutes else None
        timed_out = False
        try:
            try:
                returncode = proc.wait(timeout=limit)
            except subprocess.TimeoutExpired:
                timed_out = True
                try:
                    os.killpg(proc.pid, signal.SIGKILL)
                except (ProcessLookupError, PermissionError):
                    pass
                proc.wait()
                returncode = STEP_TIMED_OUT
        finally:
            with RUNNING_LOCK:
                RUNNING.discard(proc.pid)
            try:
                os.killpg(proc.pid, signal.SIGKILL)
            except (ProcessLookupError, PermissionError):
                pass
        out.seek(0)
        output = out.read()
        if timed_out:
            output += (f"\ncmux guards: step timed out after {step.timeout_minutes:g} minutes "
                       "(its timeout-minutes) and was killed\n")
        return returncode, output


def select_steps(units: list[Unit], names: set[str]) -> list[Unit]:
    """Only the named steps, plus each earlier step that hands state (a bun install in its folder, a submodule,
    GITHUB_ENV) to them. Keeping every earlier step of a stateful group re-ran about 95 of release-notary's
    steps one by one to re-check its one red "Validate nightly push throttle" on the base: the base pass outran
    the job's 25 minutes and the guard group ended cancelled, with no verdict (run 43380647537)."""
    selected: list[Unit] = []
    for unit in units:
        indexes = [i for i, step in enumerate(unit.steps) if step.name in names]
        if not indexes:
            continue
        steps = [
            step for i, step in enumerate(unit.steps[: indexes[-1] + 1])
            if i in indexes or hands_state(step)
        ]
        selected.append(dataclasses.replace(unit, steps=steps))
    return selected


def affected_units(units: list[Unit], base: str) -> list[Unit]:
    """Only the steps the change from `base` can reach (guard_step_inputs.py), with the steps that hand them
    state. No base, a change to the selection itself, or a selection that fails keeps every step."""
    try:
        return _affected_units(units, base)
    except Exception as error:  # noqa: BLE001 - a broken selection fails open: every step runs
        safe_print(f"affected guard steps: the selection failed ({type(error).__name__}: {error}); every step runs",
                   flush=True)
        return units


def _affected_units(units: list[Unit], base: str) -> list[Unit]:
    import guard_step_inputs  # noqa: PLC0415 - the selection, beside this script

    if not base:
        safe_print("affected guard steps: no base to compare with; every step runs", flush=True)
        return units
    try:
        changed = guard_step_inputs.changed_paths(base, root=ROOT, worktree=True)
    except subprocess.CalledProcessError:
        safe_print(f"affected guard steps: cannot diff {base[:12]}; every step runs", flush=True)
        return units
    reason = guard_step_inputs.everything_reason(changed)
    if reason:
        safe_print(f"affected guard steps: every step runs: {reason}", flush=True)
        return units
    # The base resolved into a step's env (its sha) reads as the base to the selection.
    steps = {(s.name, s.run, s.working_directory,
              tuple(sorted((k, v.replace(base, "BASE_SHA") if base else v) for k, v in s.env.items())))
             for u in units for s in u.steps}
    picked = guard_step_inputs.select(guard_step_inputs.Tree(ROOT), sorted(steps, key=lambda s: s[0]), changed)
    kept = select_steps(units, set(picked))
    total = sum(len(u.steps) for u in units)
    always = sum(1 for why in picked.values() if why.startswith("always"))
    safe_print(
        f"affected guard steps: {len(changed)} changed paths reach {len(picked) - always} steps; {always} always run "
        f"(inputs not readable); {total - sum(len(u.steps) for u in kept)} of {total} skipped as unchanged",
        flush=True,
    )
    return kept


def feat_routed_groups(changed_files: str) -> tuple[str, ...]:
    """The groups a feat-cmux-next change routes to; an unreadable list routes every one."""
    import detect_linux_guard_changes  # noqa: PLC0415 - the router, beside this script

    try:
        paths = [line.strip() for line in Path(changed_files).read_text(encoding="utf-8").splitlines() if line.strip()]
    except (OSError, UnicodeError):
        paths = []
    return detect_linux_guard_changes.classify_feat(paths)


def git(*args: str) -> str:
    return subprocess.run(
        ["git", *args], cwd=ROOT, check=True, stdout=subprocess.PIPE, text=True
    ).stdout.strip()


def default_base(head_sha: str) -> str:
    explicit = os.environ.get("CMUX_GUARDS_BASE_SHA")
    if explicit:
        return explicit
    # A push checkout of feat-cmux-next has none of these refs; each miss is expected, so git's
    # "fatal: Not a valid object name" stays out of the log (it read as the group's red on job 139513893359).
    # The nearest merge-base wins: a feat-cmux-next head is ~61k commits from main's merge-base, so
    # main alone made every "new since base" guard (iOS loading placeholders: 112 spinners) count
    # the whole branch. Ties keep this order, so a main branch still compares to main.
    best, best_distance = "", None
    for ref in ("upstream/main", "mf/main", "origin/main",
                "upstream/feat-cmux-next", "mf/feat-cmux-next", "origin/feat-cmux-next"):
        found = subprocess.run(["git", "merge-base", head_sha, ref], cwd=ROOT, stdout=subprocess.PIPE,
                               stderr=subprocess.DEVNULL, text=True)
        if found.returncode != 0:
            continue
        base = found.stdout.strip()
        counted = subprocess.run(["git", "rev-list", "--count", f"{base}..{head_sha}"], cwd=ROOT,
                                 stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True)
        if counted.returncode != 0:
            continue
        distance = int(counted.stdout.strip() or 0)
        if best_distance is None or distance < best_distance:
            best, best_distance = base, distance
    return best


def tree_is_clean() -> bool:
    # Untracked files count: a new test or module that was never `git add`ed
    # passes here but is not in the commit the stamp vouches for.
    return git("status", "--porcelain", "--untracked-files=normal") == ""


def write_stamp(
    head_sha: str,
    groups: list[str],
    skipped: list[str],
    seconds: float,
    overlay_digest: str = "",
) -> Path:
    directory = cache_root() / "pass"
    directory.mkdir(parents=True, exist_ok=True)
    suffix = f"-overlay-{overlay_digest[:16]}" if overlay_digest else ""
    stamp = directory / f"{head_sha}{suffix}"
    # The tree stamp covers a squash of this exact content pushed as another
    # commit (`git push <cmux remote> <squash>:main`). When a ci-stable overlay
    # is active under scripts/ci or tests, bind its cryptographic digest into
    # both the stamp filenames and payload so an overlaid pass can never be
    # mistaken for an un-overlaid tree stamp.
    tree = git("rev-parse", f"{head_sha}^{{tree}}")
    payload: dict[str, object] = {
        "sha": head_sha,
        "tree": tree,
        "finished_at": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
        "seconds": round(seconds, 1),
        "platform": sys.platform,
        "groups": groups,
        "skipped_steps": skipped,
    }
    if overlay_digest:
        payload["overlay_digest"] = overlay_digest
    body = json.dumps(payload, indent=2) + "\n"
    stamp.write_text(body)
    (directory / f"tree-{tree}{suffix}").write_text(body)
    return stamp


def write_results(path: str, head_sha: str, base_sha: str, units: list[Unit],
                  results: list[StepResult], seconds: float) -> None:
    body = {
        "root": str(ROOT),
        "head": head_sha,
        "base": base_sha,
        "seconds": round(seconds, 1),
        "units": [{"label": unit.label, "job": unit.job, "group": unit.group, "stateful": is_stateful(unit)}
                  for unit in units],
        # Every step the plan held, run or not: a step missing from "steps"
        # but planned was not reached (an earlier step of its stateful group
        # failed); one missing from both does not exist in this checkout.
        "planned": [{"unit": unit.label, "name": step.name} for unit in units for step in unit.steps],
        "steps": [
            {
                "unit": r.unit.label,
                "job": r.unit.job,
                "group": r.unit.group,
                "name": r.step.name,
                "status": "skipped" if r.ok is None else ("pass" if r.ok else "fail"),
                "seconds": round(r.seconds, 2),
                "output_tail": "\n".join(r.output.rstrip().splitlines()[-40:]) if r.ok is False else "",
                "checks": dict(sorted(r.checks.items())),
                **({"cache": "prismd"} if r.cached else {}),
            }
            for r in results
        ],
    }
    Path(path).write_text(json.dumps(body, indent=2) + "\n")


FAILURE_LINES = 2000  # the tail of a red step's output kept for guards_new_reds.py


def failures_path(results: Path) -> Path:
    """Where --results' red steps' output goes: beside it, `<results>.failures.json`."""
    return results.with_name(results.name + ".failures.json")


class IncrementalResults:
    """Persist each completed step so an outer timeout keeps the evidence it already has."""

    def __init__(self, path: Path, root: Path) -> None:
        self.path = path
        self.root = root
        self._lock = threading.Lock()
        self._outcome: dict[str, bool] = {}
        self._failures: dict[str, list[str]] = {}

    def add(self, result: StepResult) -> None:
        if STOPPING.is_set() and result.ok is False:
            return  # stopped by an interrupt or the deadline: no verdict, never a red
        with self._lock:
            if result.ok is not None:
                self._outcome[result.step.name] = self._outcome.get(result.step.name, True) and bool(result.ok)
                for check, ok in result.checks.items():
                    key = f"{result.step.name}{CHECK_SEPARATOR}{check}"
                    self._outcome[key] = self._outcome.get(key, True) and ok
            if result.ok is False:
                # The checkout first (--root's may sit inside the runner's, as .guard-base does), then the runner's own.
                text = result.output.replace(str(self.root), "<root>").replace(str(RUNNER_ROOT), "<root>")
                self._failures.setdefault(result.step.name, []).extend(text.splitlines()[-FAILURE_LINES:])
            self._write(False)

    def complete(self) -> None:
        with self._lock:
            self._write(True)

    def _write(self, complete: bool) -> None:
        self.path.parent.mkdir(parents=True, exist_ok=True)
        temp = self.path.with_name(f".{self.path.name}.tmp")
        body = {"_cmux_complete": complete, **self._outcome}
        temp.write_text(json.dumps(body, indent=2, sort_keys=True) + "\n")
        os.replace(temp, self.path)
        failures = failures_path(self.path)
        failure_temp = failures.with_name(f".{failures.name}.tmp")
        failure_temp.write_text(json.dumps(self._failures, indent=1, sort_keys=True) + "\n")
        os.replace(failure_temp, failures)


def write_step_results(path: Path, results: list[StepResult], root: Path) -> None:
    """Write --results and its failure sidecar from a completed result list."""
    writer = IncrementalResults(path, root)
    for result in results:
        writer.add(result)
    writer.complete()


def main(argv: list[str]) -> int:
    global ROOT, WORKFLOW, _ACTIVE_PRISM_CTX
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--group", action="append", default=[], help="run these matrix groups or jobs instead of the fast set")
    parser.add_argument("--all", action="store_true", help="run every guard group, not only the fast set")
    parser.add_argument("--jobs", type=int, default=usable_cpus())
    parser.add_argument("--list", action="store_true", help="print the plan and exit")
    parser.add_argument("--no-stamp", action="store_true")
    parser.add_argument("--keep-going", action="store_true", help="keep running a sequential group after a failed step")
    parser.add_argument("--verbose", action="store_true", help="print every step's output")
    parser.add_argument("--step", action="append", default=[], help="run only this step (exact name); repeatable, no stamp")
    parser.add_argument("--root", help="run this checkout's guard steps instead of the runner's own (no stamp)")
    parser.add_argument("--results", help="write {step name: passed} as JSON to this file")
    parser.add_argument(
        "--deadline", type=float, metavar="SECONDS",
        help="stop every step after SECONDS and exit 124; --results then has the finished steps and is "
             "marked incomplete (guards_new_reds.py --tip reports a timeout)")
    parser.add_argument("--json", dest="json_path", help="write the plan and every step's result to this file")
    parser.add_argument(
        "--feat-routes", metavar="FILE",
        help="run the fast set plus the groups the changed files in FILE (one per line) route to for a "
             "feat-cmux-next change (detect_linux_guard_changes.classify_feat); no stamp",
    )
    parser.add_argument(
        "--affected", nargs="?", const="", metavar="BASE",
        help="run only the steps whose inputs the change from BASE (default: the base this runner compares with) "
             "reaches, and every step whose inputs cannot be read (guard_step_inputs.py); no stamp",
    )
    parser.add_argument(
        "--skip-group", action="append", default=[], metavar="GROUP",
        help="leave out this group or job even when --feat-routes picks it",
    )
    parser.add_argument(
        "--no-prism-cache", action="store_true",
        help="disable fail-open local prismd Action Cache lookup/write for stateless guard steps",
    )
    args = parser.parse_args(argv)
    if args.root:
        ROOT = Path(args.root).resolve()
        WORKFLOW = ROOT / ".github/workflows/ci-guards.yml"

    workflow = load_yaml(WORKFLOW)
    step_names = {
        str(s.get("name")) for job in GUARD_JOBS for s in (workflow["jobs"].get(job) or {}).get("steps", [])
    }
    stale = (DEPENDENCY_STEPS | WORKSPACE_STEPS | LINUX_ONLY_STEPS | EVENT_CONDITION_STEPS | set(PORTABLE_SUBSTITUTES)) - step_names
    # An older checkout (--root, a bisect) may predate a special-cased step; the names only have to be current here.
    if stale and not args.root:
        safe_print(f"run_ci_guards.py: ci-guards.yml has no step named {sorted(stale)}; update this script", file=sys.stderr)
        return 2

    head_sha = git("rev-parse", "HEAD")
    base_sha = default_base(head_sha)
    try:
        units = plan(workflow, base_sha, head_sha)
    except PlanError as error:
        safe_print(f"run_ci_guards.py: {error}", file=sys.stderr)
        return 2
    wanted = set(args.group) if args.group else (None if args.all else set(FAST_GROUPS))
    if args.feat_routes:
        routed = feat_routed_groups(args.feat_routes)
        safe_print(f"feat-cmux-next routed guard groups: {', '.join(routed) or 'none'}", flush=True)
        wanted = (wanted or set(FAST_GROUPS)) | set(routed)
    if wanted is not None:
        units = [u for u in units if u.group in wanted or u.job in wanted]
    if args.skip_group:
        units = [u for u in units if u.group not in args.skip_group and u.job not in args.skip_group]
    if wanted is not None or args.skip_group:
        if not units:
            safe_print(f"no guard group matches {sorted(wanted or ())} without {sorted(args.skip_group)}", file=sys.stderr)
            if args.json_path:
                # An empty plan is an answer for a caller comparing checkouts:
                # this one has none of those groups.
                write_results(args.json_path, head_sha, base_sha, [], [], 0.0)
            return 2
    if args.step:
        units = select_steps(units, set(args.step))
        if not units:
            # Exit 3: the checkout has no such step (it predates the test).
            safe_print(f"no guard step named {sorted(args.step)}", file=sys.stderr)
            if args.json_path:
                # An empty plan tells a caller comparing checkouts that this
                # one has none of those steps.
                write_results(args.json_path, head_sha, base_sha, [], [], 0.0)
            return 3

    if args.affected is not None and not args.root:
        units = affected_units(units, args.affected or base_sha)
        if not units:
            safe_print("cmux guards: the change reaches no guard step's inputs; nothing to run")
            if args.results:
                write_step_results(Path(args.results), [], ROOT)
            if args.json_path:
                write_results(args.json_path, head_sha, base_sha, [], [], 0.0)
            return 0

    if args.list:
        for unit in units:
            mode = "in order" if is_stateful(unit) else "in parallel"
            safe_print(f"{unit.label}: {len(unit.steps)} steps, {mode}")
            for step in unit.steps:
                note = "  (Linux only; skipped here)" if skipped_here(step) else ""
                safe_print(f"  - {step.name}{note}")
        return 0

    # Single clean/overlay scan at start: validates zero dirty non-overlay paths
    # and zero symlinks without eagerly hashing every overlaid file's bytes.
    overlay_scan_start = _prism_overlay_scan(ROOT)
    ov_file_cache: dict[str, str] = {}
    full_overlay_start_box: list[str | None] = [None]

    def _get_full_overlay_start() -> str | None:
        if overlay_scan_start is None:
            return None
        if full_overlay_start_box[0] is None:
            full_overlay_start_box[0] = _prism_overlay_digest_from_scan(
                overlay_scan_start, file_digest_cache=ov_file_cache
            )
        return full_overlay_start_box[0]
    env = dict(os.environ)
    env.setdefault("CI", "true")
    env["PYTHONDONTWRITEBYTECODE"] = "1"
    if sys.platform != "linux":
        # test_ci_change_areas.py forks one worker per test on Linux and runs
        # serially elsewhere (about two minutes on a Mac) unless asked.
        env.setdefault("CMUX_TEST_WORKERS", str(max(2, usable_cpus() // 2)))
    started = time.monotonic()
    safe_print(
        f"cmux guards: {len(units)} groups, {sum(len(u.steps) for u in units)} steps, "
        f"head {head_sha[:12]}, base {base_sha[:12] or 'none'}, {args.jobs} workers",
        flush=True,
    )
    # A stateless group's steps are independent tasks; a group whose steps
    # pass state along (GITHUB_ENV, GITHUB_PATH, a bun install) is one task.
    # A stateful group's steps after its last state-handing step are that ordered head's
    # follow-ups: each is its own task, queued once the head has run (ordered_split).
    tasks: list[tuple[Unit, list[Step]]] = []
    follow_ups: dict[int, list[tuple[Unit, list[Step]]]] = {}
    for unit in units:
        if is_stateful(unit):
            split = ordered_split(unit)
            head = (unit, unit.steps[:split])
            tasks.append(head)
            if split < len(unit.steps):
                follow_ups[id(head)] = [(unit, [step]) for step in unit.steps[split:]]
        else:
            tasks.extend((unit, [step]) for step in unit.steps)
    # A task that needs a clean checkout starts first, in a clean copy of its own (run_in_clean_copy); the longest
    # ordered groups next.
    tasks.sort(key=lambda task: (not needs_clean_tree(task[1]), -len(task[1])))
    batches = [tasks]
    results: list[StepResult] = []
    writer = IncrementalResults(Path(args.results), ROOT) if args.results else None
    signal.signal(signal.SIGTERM, interrupt_on_term)
    deadline = threading.Timer(args.deadline, time_out) if args.deadline else None
    if deadline is not None:
        deadline.daemon = True
        deadline.start()
    prism_ctx: dict | None = None
    prism_used_overlay_rels: set[str] = set()
    prism_used_full_overlay = False
    if overlay_scan_start is not None and not args.no_prism_cache:
        prism_sock = _prism_resolve_socket(env)
        if prism_sock:
            with concurrent.futures.ThreadPoolExecutor(max_workers=3) as git_pool:
                head_tree_fut = git_pool.submit(_git_optional, "rev-parse", "HEAD^{tree}")
                base_tree_fut = (
                    git_pool.submit(_git_optional, "rev-parse", f"{base_sha}^{{tree}}")
                    if base_sha
                    else None
                )
                parent_tree_fut = git_pool.submit(_git_optional, "rev-parse", "HEAD^1^{tree}")
                head_tree = head_tree_fut.result()
                base_tree = base_tree_fut.result() if base_tree_fut is not None else ""
                parent_tree = parent_tree_fut.result()
            cmux_now = env.get("CMUX_NOW_EPOCH", "")
            today_key = {"cmux_now_epoch": cmux_now} if cmux_now else {
                "utc_date": datetime.now(timezone.utc).strftime("%Y-%m-%d")
            }
            gsi_mod = None
            gsi_tree = None
            if overlay_scan_start:
                try:
                    import guard_step_inputs as _gsi  # noqa: PLC0415

                    gsi_mod = _gsi
                    gsi_tree = _gsi.Tree(ROOT)
                except Exception:  # noqa: BLE001 - fail safe to full overlay digest
                    gsi_mod = None
                    gsi_tree = None
            prism_keys: dict[tuple[str, str], str] = {}
            for unit, task_steps in tasks:
                if is_stateful(unit) or len(task_steps) != 1 or needs_clean_tree(task_steps):
                    continue
                step = task_steps[0]
                step_ov: str | None = ""
                if overlay_scan_start:
                    scoped_rels: set[str] | None = None
                    if gsi_mod is not None and gsi_tree is not None:
                        eff_run = step.run
                        if sys.platform != "linux" and step.name in PORTABLE_SUBSTITUTES:
                            eff_run = PORTABLE_SUBSTITUTES[step.name]
                        try:
                            inp = gsi_mod.step_inputs(gsi_tree, eff_run, step.working_directory, frozenset())
                        except Exception:  # noqa: BLE001
                            inp = None
                        if inp is not None and not inp.whole and not inp.opaque:
                            scoped_rels = {
                                rel
                                for rel in overlay_scan_start
                                if rel == "scripts/ci/run_ci_guards.py" or inp.reaches(rel)
                            }
                    if scoped_rels is not None:
                        step_ov = _prism_overlay_digest_from_scan(
                            overlay_scan_start, relevant_paths=scoped_rels, file_digest_cache=ov_file_cache
                        )
                        prism_used_overlay_rels.update(scoped_rels)
                    else:
                        prism_used_full_overlay = True
                        step_ov = _get_full_overlay_start()
                if step_ov is None:
                    continue
                ck = _prism_guard_step_cache_key(
                    unit,
                    step,
                    head_sha=head_sha,
                    head_tree=head_tree,
                    base_sha=base_sha,
                    base_tree=base_tree,
                    parent_tree=parent_tree,
                    today_key=today_key,
                    overlay_digest=step_ov,
                )
                if ck:
                    prism_keys[(unit.label, step.name)] = ck
            if prism_keys:
                ordered_digests = list(dict.fromkeys(prism_keys.values()))
                sess_pool = _PrismUnixSessionPool(prism_sock, timeout=_PRISM_GUARDS_IO_TIMEOUT_S)
                present = _prism_ac_has_batch(prism_sock, ordered_digests, session=sess_pool.get())
                prism_ctx = {
                    "sock": prism_sock,
                    "keys": prism_keys,
                    "present": present,
                    "pending_writes": [],
                    "lock": threading.Lock(),
                    "session_pool": sess_pool,
                }

    _ACTIVE_PRISM_CTX = prism_ctx
    pool = concurrent.futures.ThreadPoolExecutor(max_workers=max(1, args.jobs))
    pending: dict[concurrent.futures.Future, tuple[Unit, list[Step]]] = {}
    try:
        def submit(task: tuple[Unit, list[Step]]) -> concurrent.futures.Future:
            runner = run_in_clean_copy if needs_clean_tree(task[1]) else run_steps
            future = pool.submit(runner, task[0], task[1], env, base_sha, args.keep_going,
                                 writer.add if writer is not None else None)
            pending[future] = task
            return future

        def finished():
            """Each task as it ends; an ordered head that ends queues its follow-ups (a failed
            head without --keep-going stops its group there, as an in-order run does)."""
            while pending:
                done, _ = concurrent.futures.wait(pending, return_when=concurrent.futures.FIRST_COMPLETED)
                for future in done:
                    task = pending.pop(future)
                    step_results = future.result()
                    head_ok = len(step_results) == len(task[1]) and all(r.ok is not False for r in step_results)
                    if head_ok or args.keep_going:
                        for follow_up in follow_ups.get(id(task), ()):
                            submit(follow_up)
                    yield step_results

        for batch in batches:
            for task in batch:
                submit(task)
            for step_results in finished():
                for result in step_results:
                    results.append(result)
                    if result.ok is False:
                        safe_print(f"  FAIL {result.seconds:6.1f}s  {result.unit.label}: {result.step.name}", flush=True)
                        safe_print(f"::group::{result.step.name}\n{result.output.rstrip()}\n::endgroup::", flush=True)
                    elif result.ok:
                        if args.verbose:
                            safe_print(f"  ok   {result.seconds:6.1f}s  {result.unit.label}: {result.step.name}", flush=True)
                        # A warn-only step passes and its output is dropped; its annotations still reach the run.
                        for line in passed_step_annotations(result.output):
                            safe_print(line, flush=True)
    except KeyboardInterrupt:
        # Before the stop: the steps on a worker now, not the queued ones.
        running = sorted({step.name for future, task in pending.items() if future.running() for step in task[1]})
        pool.shutdown(wait=False, cancel_futures=True)
        stop_running()
        if TIMED_OUT.is_set():
            safe_print(f"cmux guards: timed out after {args.deadline:.0f}s: {len(results)} steps finished, "
                       "the running ones were stopped and have no result", flush=True)
            if running:
                # Name them: a slow guard is otherwise invisible behind the deadline.
                safe_print(f"cmux guards: still running at the deadline ({len(running)}): " + "; ".join(running),
                           flush=True)
            return 124
        safe_print("cmux guards: interrupted", file=sys.stderr)
        return 130
    finally:
        _ACTIVE_PRISM_CTX = None
        if prism_ctx is not None and prism_ctx.get("session_pool") is not None:
            prism_ctx["session_pool"].close_all()
    if deadline is not None:
        deadline.cancel()
    pool.shutdown()
    seconds = time.monotonic() - started
    failed = [r for r in results if r.ok is False]
    skipped = sorted({r.step.name for r in results if r.ok is None})
    passed = sum(1 for r in results if r.ok)
    cached_count = sum(1 for r in results if r.cached)
    want_prism_write = bool(
        prism_ctx is not None
        and prism_ctx["pending_writes"]
        and not STOPPING.is_set()
        and overlay_scan_start is not None
    )
    want_stamp = not (
        failed
        or args.no_stamp
        or args.group
        or args.step
        or args.root
        or args.feat_routes
        or args.affected is not None
    )
    overlay_start: str | None = _get_full_overlay_start() if (want_stamp or prism_used_full_overlay) else ""
    overlay_end: str | None = None
    prism_overlay_unchanged = False
    end_head = ""
    if (want_prism_write or want_stamp) and overlay_scan_start is not None:
        with concurrent.futures.ThreadPoolExecutor(max_workers=2) as end_pool:
            scan_fut = end_pool.submit(_prism_overlay_scan, ROOT)
            hd_fut = end_pool.submit(_git_optional, "rev-parse", "HEAD")
            overlay_scan_end = scan_fut.result()
            end_head = hd_fut.result()
        if overlay_scan_end is not None:
            if want_stamp or prism_used_full_overlay:
                overlay_end = _prism_overlay_digest_from_scan(overlay_scan_end)
                prism_overlay_unchanged = overlay_end is not None and overlay_end == overlay_start
            else:
                end_sub = _prism_overlay_digest_from_scan(overlay_scan_end, relevant_paths=prism_used_overlay_rels)
                start_sub = _prism_overlay_digest_from_scan(
                    overlay_scan_start, relevant_paths=prism_used_overlay_rels, file_digest_cache=ov_file_cache
                )
                prism_overlay_unchanged = end_sub is not None and end_sub == start_sub
    if want_prism_write and prism_overlay_unchanged and end_head == head_sha:
        pending_writes = prism_ctx["pending_writes"]
        sock_path = prism_ctx["sock"]

        with _PrismUnixSessionPool(sock_path, timeout=_PRISM_GUARDS_IO_TIMEOUT_S) as put_sessions:
            def _put_one(item: tuple[str, str, dict[str, bool]]) -> None:
                cache_key, out_text, step_checks = item
                _prism_ac_put(
                    sock_path,
                    cache_key,
                    {
                        "schema": _PRISM_GUARDS_AC_SCHEMA,
                        "ok": True,
                        "output": out_text,
                        "checks": step_checks,
                    },
                    session=put_sessions.get(),
                )

            if len(pending_writes) > 1:
                with concurrent.futures.ThreadPoolExecutor(max_workers=min(8, len(pending_writes))) as put_pool:
                    list(put_pool.map(_put_one, pending_writes))
            else:
                _put_one(pending_writes[0])
    if args.results:
        write_step_results(Path(args.results), results, ROOT)
    cached_note = f", {cached_count} cached (prismd)" if cached_count else ""
    safe_print(f"cmux guards: {passed} steps passed, {len(failed)} failed, {len(skipped)} skipped (Linux only){cached_note} in {seconds:.1f}s")
    if args.json_path:
        write_results(args.json_path, head_sha, base_sha, units, results, seconds)
    if failed:
        safe_print("failed: " + "; ".join(f"{r.unit.label}: {r.step.name}" for r in failed), file=sys.stderr)
        return 1
    if not want_stamp:
        return 0
    if overlay_start is None or overlay_end != overlay_start or end_head != head_sha:
        safe_print("tree has uncommitted or untracked files (or HEAD moved); no pass stamp written. Commit, then rerun to stamp.")
        return 0
    groups = sorted({u.group or u.job for u in units})
    safe_print(f"pass stamp: {write_stamp(head_sha, groups, skipped, seconds, overlay_digest=overlay_start)}")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
