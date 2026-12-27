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
a step. `--json PATH` writes the full plan and every step's result, which
scripts/ci/merge_main.py uses to tell a failure the branch inherited from main
from one it introduced.
"""

from __future__ import annotations

import argparse
import concurrent.futures
import dataclasses
import hashlib
import http.client
import json
import os
import platform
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

ROOT = Path(__file__).resolve().parents[2]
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
    "Validate the scheduled main full-suite run",
}
# Linux-only wrappers whose payload is portable: off Linux, run the payload.
# The workload profile runner refuses macOS, but ci-guard.sh's commands (the
# self-hosted runner policy among them) run anywhere.
PORTABLE_SUBSTITUTES = {
    "Run canonical CMUX CI guard profile": "scripts/ci/run_ci_guard_payload.sh",
}
# Steps that refuse a checkout with untracked files run alone, after every
# parallel step has finished, so no sibling's scratch file is in the tree.
ALONE_STEPS = {
    "Run canonical CMUX CI guard profile",
}
GROUP_CONDITION = re.compile(r"matrix\.group\s*==\s*'([a-z0-9-]+)'")
EXPRESSION = re.compile(r"\$\{\{\s*(.*?)\s*\}\}")
SHELL = ["bash", "--noprofile", "--norc", "-eo", "pipefail"]
# Steps run in their own sessions, so Ctrl-C reaches only this process; it
# stops queued steps and kills the running ones' process groups. RUNNING maps
# each running step's process group to its name and start time, so a run
# stopped by a signal (a job timeout) says which steps were still going.
STOPPING = threading.Event()
RUNNING: dict[int, tuple[str, float]] = {}
RUNNING_LOCK = threading.Lock()
# How many of the slowest steps a finished run lists.
SLOWEST_SHOWN = 10


def running_report(now: float | None = None) -> list[str]:
    """One line per running step, the longest-running first."""
    now = time.monotonic() if now is None else now
    with RUNNING_LOCK:
        running = sorted(RUNNING.values(), key=lambda item: item[1])
    return [f"  still running {now - started:6.1f}s  {name}" for name, started in running]


def stop_running() -> None:
    STOPPING.set()
    with RUNNING_LOCK:
        pids = list(RUNNING)
    for pid in pids:
        try:
            os.killpg(pid, signal.SIGKILL)
        except (ProcessLookupError, PermissionError):
            pass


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
    cached: bool = False


_PRISM_GUARD_DISABLED = frozenset({"0", "off", "false", "no"})
_PRISM_GUARD_AC_SCOPE = "cmux-ci-guards"
_PRISM_GUARD_AC_TTL_S = 604800
_PRISM_GUARD_TIMEOUT_S = 0.5


class _PrismGuardUnixHTTP(http.client.HTTPConnection):
    def __init__(self, sock_path: str, timeout: float = _PRISM_GUARD_TIMEOUT_S) -> None:
        super().__init__("localhost", timeout=timeout)
        self._sock_path = sock_path

    def connect(self) -> None:
        s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        s.settimeout(self.timeout)
        s.connect(self._sock_path)
        self.sock = s


def _prism_guard_probe(path: str, timeout_s: float = 0.5) -> bool:
    if not path:
        return False
    try:
        st = os.stat(path)
    except OSError:
        return False
    if not stat.S_ISSOCK(st.st_mode):
        return False
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    s.settimeout(timeout_s)
    try:
        s.connect(path)
        return True
    except OSError:
        return False
    finally:
        s.close()


def _prism_guard_socket(env: dict[str, str] | None = None, *, candidates: tuple[str, ...] | None = None) -> str:
    """Resolve a live local prismd AF_UNIX socket honoring Rule #0 Yield-If-Set."""
    cur = os.environ if env is None else env
    if cur.get("CMUX_PRISMD_DISABLE", "").strip() == "1":
        return ""
    if cur.get("CMUX_PRISM_DAEMON", "").strip().lower() in _PRISM_GUARD_DISABLED:
        return ""
    if cur.get("CMUX_GUARDS_NO_PRISM_CACHE", "0").strip() == "1":
        return ""
    if "PRISM_DAEMON_SOCKET" in cur:
        sock = cur["PRISM_DAEMON_SOCKET"].strip()
        return sock if _prism_guard_probe(sock) else ""
    search: list[str] = []
    explicit = cur.get("CMUX_PRISMD_SOCKET", "").strip()
    if explicit:
        search.append(explicit)
    if candidates is not None:
        search.extend(candidates)
    else:
        try:
            import pwd
            real_home = pwd.getpwuid(os.getuid()).pw_dir
        except (ImportError, KeyError):
            real_home = str(Path.home())
        if real_home:
            search.append(os.path.join(real_home, "Library/Caches/cmux-prismd/prismd.sock"))
        home = cur.get("HOME", "")
        if home and home != real_home:
            search.append(os.path.join(home, "Library/Caches/cmux-prismd/prismd.sock"))
        search.append("/run/cmux-prismd/prismd.sock")
    for cand in search:
        if _prism_guard_probe(cand):
            return cand
    return ""


def _prism_guard_step_key(unit: Unit, step: Step, head_tree: str, base_tree: str) -> str:
    doc = {
        "schema": "cmux-ci-guard-step/v1",
        "head_tree": head_tree,
        "base_tree": base_tree,
        "job": unit.job,
        "group": unit.group,
        "step": step.name,
        "run": step.run,
        "working_directory": step.working_directory,
        "env": sorted(step.env.items()),
        "platform": platform.system(),
        "arch": platform.machine(),
        "python": f"{sys.version_info[0]}.{sys.version_info[1]}",
    }
    return hashlib.sha256(json.dumps(doc, sort_keys=True, separators=(",", ":")).encode("utf-8")).hexdigest()


def _prism_guard_ac_get(sock_path: str, digest_hex: str) -> dict | None:
    if not sock_path or not digest_hex:
        return None
    conn = _PrismGuardUnixHTTP(sock_path, timeout=_PRISM_GUARD_TIMEOUT_S)
    try:
        conn.request("GET", f"/v1/ac/{_PRISM_GUARD_AC_SCOPE}/{digest_hex}")
        resp = conn.getresponse()
        raw = resp.read(32768)
        if resp.status != 200:
            return None
        data = json.loads(raw.decode("utf-8"))
        return data if isinstance(data, dict) else None
    except (OSError, http.client.HTTPException, ValueError):
        return None
    finally:
        conn.close()


def _prism_guard_ac_put(sock_path: str, digest_hex: str, payload: dict) -> bool:
    if not sock_path or not digest_hex:
        return False
    body = json.dumps(payload, sort_keys=True, separators=(",", ":")).encode("utf-8")
    if len(body) > 32768:
        return False
    conn = _PrismGuardUnixHTTP(sock_path, timeout=_PRISM_GUARD_TIMEOUT_S)
    try:
        conn.request(
            "PUT",
            f"/v1/ac/{_PRISM_GUARD_AC_SCOPE}/{digest_hex}",
            body=body,
            headers={
                "Content-Type": "application/json",
                "Content-Length": str(len(body)),
                "X-Prism-TTL-Seconds": str(_PRISM_GUARD_AC_TTL_S),
            },
        )
        resp = conn.getresponse()
        resp.read(4096)
        return 200 <= resp.status < 300
    except (OSError, http.client.HTTPException, ValueError):
        return False
    finally:
        conn.close()


def load_yaml(path: Path):
    try:
        import yaml  # type: ignore
    except ImportError:
        sys.exit("run_ci_guards.py needs PyYAML; run it through scripts/ci/guards-local.sh")
    with path.open() as handle:
        return yaml.safe_load(handle)


def step_groups(condition: str) -> tuple[set[str], bool]:
    """Groups named by a step `if:`, and whether anything else is in it."""
    groups = set(GROUP_CONDITION.findall(condition))
    rest = GROUP_CONDITION.sub("", condition)
    rest = re.sub(r"[\s${}()|]", "", rest)
    return groups, bool(rest)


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
                if "uses" in raw or name in DEPENDENCY_STEPS:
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


# The exit status of a step killed at its timeout-minutes (GNU timeout's).
STEP_TIMED_OUT = 124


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


def without_auto_maintenance(env: dict[str, str]) -> dict[str, str]:
    """Append maintenance.auto=false to env's GIT_CONFIG_* pairs, once (git reads the last pair for a key).

    `git commit`, `fetch` and `clone` start a detached `git maintenance run --auto` that outlives the command; a guard
    test that copies or removes its temp repo right after races it (cmux#78692: `cp -a` failed on a vanishing
    .git/objects/maintenance.lock). Every guard step inherits this; a test that rebuilds its git env from scratch
    still loads tests/git_fixture_env.py itself."""
    out = dict(env)
    count = int(out.get("GIT_CONFIG_COUNT") or 0)
    last = None
    for index in range(count):
        if out.get(f"GIT_CONFIG_KEY_{index}") == "maintenance.auto":
            last = out.get(f"GIT_CONFIG_VALUE_{index}", "")
    if last is not None and last.strip().lower() in {"false", "no", "off", "0"}:
        return out
    out[f"GIT_CONFIG_KEY_{count}"] = "maintenance.auto"
    out[f"GIT_CONFIG_VALUE_{count}"] = "false"
    out["GIT_CONFIG_COUNT"] = str(count + 1)
    return out


def is_stateful(unit: Unit) -> bool:
    """Steps that hand state to later steps must run in order."""
    return any(
        step.working_directory
        or "git submodule" in step.run
        or "GITHUB_ENV" in step.run
        or "GITHUB_PATH" in step.run
        for step in unit.steps
    )


def skipped_here(step: Step) -> bool:
    return sys.platform != "linux" and step.name in LINUX_ONLY_STEPS


def run_steps(
    unit: Unit,
    steps: list[Step],
    base_env: dict[str, str],
    base_sha: str,
    keep_going: bool,
    *,
    prism_cache: tuple[str, str, str] | None = None,
) -> list[StepResult]:
    """Run steps in order in one job-like sandbox (RUNNER_TEMP, GITHUB_ENV...)."""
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
                "GITHUB_WORKSPACE": str(ROOT),
            }
        )
        if unit.job == "workflow-guard-history":
            env["PACKAGE_RESOLVED_POLICY_BASE_REF"] = base_sha
        for step in steps:
            if skipped_here(step):
                results.append(StepResult(unit, step, None, 0.0, ""))
                continue
            started = time.monotonic()
            step_env = dict(env)
            step_env.update(read_env_file(env_file))
            extra_path = [p for p in path_file.read_text().splitlines() if p] if path_file.exists() else []
            if extra_path:
                step_env["PATH"] = os.pathsep.join(list(reversed(extra_path)) + [step_env["PATH"]])
            step_env.update(step.env)
            cwd = ROOT / step.working_directory if step.working_directory else ROOT
            if sys.platform != "linux" and step.name in PORTABLE_SUBSTITUTES:
                if not (ROOT / PORTABLE_SUBSTITUTES[step.name]).exists():
                    # An older checkout (--root) that predates the substitute.
                    results.append(StepResult(unit, step, None, 0.0, ""))
                    continue
                step = dataclasses.replace(step, run=PORTABLE_SUBSTITUTES[step.name])
            step_cache_key: str | None = None
            if prism_cache is not None and not is_stateful(unit):
                p_sock, p_head_tree, p_base_tree = prism_cache
                step_cache_key = _prism_guard_step_key(unit, step, p_head_tree, p_base_tree)
                hit = _prism_guard_ac_get(p_sock, step_cache_key)
                if hit is not None and hit.get("status") == "passed" and hit.get("step") == step.name:
                    results.append(StepResult(unit, step, True, time.monotonic() - started, "[prism-cache hit]", cached=True))
                    continue
            returncode, output = run_step(step, cwd, step_env, temp_path / "step.log",
                                          label=f"{unit.label}: {step.name}")
            if returncode == 0 and step_cache_key is not None and prism_cache is not None:
                try:
                    clean_after = tree_is_clean()
                except (OSError, subprocess.SubprocessError):
                    clean_after = False
                if clean_after:
                    _prism_guard_ac_put(
                        prism_cache[0],
                        step_cache_key,
                        {
                            "schema": "cmux-ci-guard-step/v1",
                            "status": "passed",
                            "unit": unit.label,
                            "step": step.name,
                        },
                    )
            results.append(StepResult(unit, step, returncode == 0, time.monotonic() - started, output))
            if returncode != 0 and not keep_going:
                break
    return results


def run_step(step: Step, cwd: Path, env: dict[str, str], log_path: Path, label: str = "") -> tuple[int, str]:
    """Run one step in its own session and reap whatever it leaves behind.

    Output goes to a file, not a pipe: a test that leaks a background child
    (several fake a hung process with `signal.pause()`) would otherwise hold
    the pipe open and the runner would wait on it forever. Actions ends a job
    by killing its process tree; this does the same per step.
    """
    with log_path.open("w+", errors="replace") as out:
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
            RUNNING[proc.pid] = (label or step.name, time.monotonic())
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
                RUNNING.pop(proc.pid, None)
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
    """Only the named steps. A stateful group keeps its earlier steps too: they
    hand state (a bun install, GITHUB_ENV) to the ones asked for."""
    selected: list[Unit] = []
    for unit in units:
        indexes = [i for i, step in enumerate(unit.steps) if step.name in names]
        if not indexes:
            continue
        steps = unit.steps[: indexes[-1] + 1] if is_stateful(unit) else [unit.steps[i] for i in indexes]
        selected.append(dataclasses.replace(unit, steps=steps))
    return selected


def git(*args: str) -> str:
    return subprocess.run(
        ["git", *args], cwd=ROOT, check=True, stdout=subprocess.PIPE, text=True
    ).stdout.strip()


def default_base(head_sha: str) -> str:
    explicit = os.environ.get("CMUX_GUARDS_BASE_SHA")
    if explicit:
        return explicit
    for ref in ("upstream/main", "mf/main", "origin/main"):
        try:
            return git("merge-base", head_sha, ref)
        except subprocess.CalledProcessError:
            continue
    return ""


def tree_is_clean() -> bool:
    # Untracked files count: a new test or module that was never `git add`ed
    # passes here but is not in the commit the stamp vouches for.
    return git("status", "--porcelain", "--untracked-files=normal") == ""


def write_stamp(head_sha: str, groups: list[str], skipped: list[str], seconds: float) -> Path:
    directory = cache_root() / "pass"
    directory.mkdir(parents=True, exist_ok=True)
    stamp = directory / head_sha
    # The tree stamp covers a squash of this exact content pushed as another
    # commit (`git push <cmux remote> <squash>:main`).
    tree = git("rev-parse", f"{head_sha}^{{tree}}")
    body = (
        json.dumps(
            {
                "sha": head_sha,
                "tree": tree,
                "finished_at": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
                "seconds": round(seconds, 1),
                "platform": sys.platform,
                "groups": groups,
                "skipped_steps": skipped,
            },
            indent=2,
        )
        + "\n"
    )
    stamp.write_text(body)
    (directory / f"tree-{tree}").write_text(body)
    return stamp


# Each step's last time on this machine. The pool sorts its tasks longest first by it, so a
# long step starts with the first workers instead of whenever its place in ci-guards.yml comes
# up and runs past every other one. A step with no time yet counts as UNTIMED_SECONDS.
TIMES = Path(os.environ.get("CMUX_GUARDS_TIMES")
             or Path(os.environ.get("XDG_CACHE_HOME") or Path.home() / ".cache") / "cmux-guards/step-seconds.json")
UNTIMED_SECONDS = 10.0
# Times of the long steps, checked in, for a machine with no times of its own: every pool runner
# is a fresh VM, so without these CI would run the steps in ci-guards.yml order. A step not
# listed counts as UNTIMED_SECONDS. Refresh it from a run's own file (CMUX_GUARDS_TIMES).
SEED_TIMES = ROOT / "scripts/ci/guard-step-seconds.json"


def _read_seconds(path: Path) -> dict[str, float]:
    try:
        body = json.loads(path.read_text())
    except (OSError, ValueError):
        return {}
    return {k: float(v) for k, v in body.items() if isinstance(v, (int, float))} if isinstance(body, dict) else {}


def read_times() -> dict[str, float]:
    return {**_read_seconds(SEED_TIMES), **_read_seconds(TIMES)}


def write_times(results: list[StepResult]) -> None:
    times = _read_seconds(TIMES)
    times.update({f"{r.unit.label}: {r.step.name}": round(r.seconds, 1) for r in results if r.ok is not None and not r.cached})
    try:
        TIMES.parent.mkdir(parents=True, exist_ok=True)
        scratch = TIMES.with_name(f"{TIMES.name}.{os.getpid()}")
        scratch.write_text(json.dumps(times, indent=0, sort_keys=True) + "\n")
        os.replace(scratch, TIMES)
    except OSError as error:  # a read-only home only loses the ordering
        print(f"run_ci_guards.py: could not write step times to {TIMES}: {error}", file=sys.stderr)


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
            }
            for r in results
        ],
    }
    Path(path).write_text(json.dumps(body, indent=2) + "\n")


def main(argv: list[str]) -> int:
    global ROOT, WORKFLOW
    # A runner started in the background with nohup (Freestyle's `cmux-linux`
    # VMs) hands its jobs SIGINT and SIGHUP already ignored, and an ignored
    # signal survives exec: the Ctrl-C Actions sends on cancel, and every step
    # that tests its own Ctrl-C or hangup handling, then waits out its timeout.
    # A caught handler resets on exec, so Python's own SIGINT handler gives every
    # step a default SIGINT; the others go back to their defaults.
    signal.signal(signal.SIGINT, signal.default_int_handler)
    for signum in (signal.SIGHUP, signal.SIGQUIT):
        if signal.getsignal(signum) == signal.SIG_IGN:
            signal.signal(signum, signal.SIG_DFL)
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--group", action="append", default=[], help="run these matrix groups or jobs instead of the fast set")
    parser.add_argument("--all", action="store_true", help="run every guard group, not only the fast set")
    parser.add_argument("--jobs", type=int, default=os.cpu_count() or 4)
    parser.add_argument("--list", action="store_true", help="print the plan and exit")
    parser.add_argument("--no-stamp", action="store_true")
    parser.add_argument("--keep-going", action="store_true", help="keep running a sequential group after a failed step")
    parser.add_argument("--verbose", action="store_true", help="also print every passing step's output")
    parser.add_argument("--step", action="append", default=[], help="run only this step (exact name); repeatable, no stamp")
    parser.add_argument("--root", help="run this checkout's guard steps instead of the runner's own (no stamp)")
    parser.add_argument("--results", help="write {step name: passed} as JSON to this file")
    parser.add_argument("--json", dest="json_path", help="write the plan and every step's result to this file")
    parser.add_argument("--no-prism-cache", action="store_true", help="disable local prismd Action Cache lookup/write for clean-tree guard steps")
    args = parser.parse_args(argv)
    if args.root:
        ROOT = Path(args.root).resolve()
        WORKFLOW = ROOT / ".github/workflows/ci-guards.yml"

    workflow = load_yaml(WORKFLOW)
    step_names = {
        str(s.get("name")) for job in GUARD_JOBS for s in (workflow["jobs"].get(job) or {}).get("steps", [])
    }
    stale = (DEPENDENCY_STEPS | LINUX_ONLY_STEPS | EVENT_CONDITION_STEPS | ALONE_STEPS | set(PORTABLE_SUBSTITUTES)) - step_names
    # An older checkout (--root, a bisect) may predate a special-cased step; the names only have to be current here.
    if stale and not args.root:
        print(f"run_ci_guards.py: ci-guards.yml has no step named {sorted(stale)}; update this script", file=sys.stderr)
        return 2

    head_sha = git("rev-parse", "HEAD")
    base_sha = default_base(head_sha)
    try:
        units = plan(workflow, base_sha, head_sha)
    except PlanError as error:
        print(f"run_ci_guards.py: {error}", file=sys.stderr)
        return 2
    wanted = set(args.group) if args.group else (None if args.all else set(FAST_GROUPS))
    if wanted is not None:
        units = [u for u in units if u.group in wanted or u.job in wanted]
        if not units:
            print(f"no guard group matches {sorted(wanted)}", file=sys.stderr)
            if args.json_path:
                # An empty plan is an answer for a caller comparing checkouts:
                # this one has none of those groups.
                write_results(args.json_path, head_sha, base_sha, [], [], 0.0)
            return 2
    if args.step:
        units = select_steps(units, set(args.step))
        if not units:
            # Exit 3: the checkout has no such step (it predates the test).
            print(f"no guard step named {sorted(args.step)}", file=sys.stderr)
            if args.json_path:
                # An empty plan tells a caller comparing checkouts that this
                # one has none of those steps.
                write_results(args.json_path, head_sha, base_sha, [], [], 0.0)
            return 3

    if args.list:
        for unit in units:
            mode = "in order" if is_stateful(unit) else "in parallel"
            print(f"{unit.label}: {len(unit.steps)} steps, {mode}")
            for step in unit.steps:
                note = "  (Linux only; skipped here)" if skipped_here(step) else ""
                print(f"  - {step.name}{note}")
        return 0

    clean_at_start = tree_is_clean()
    env = without_auto_maintenance(dict(os.environ))
    env.setdefault("CI", "true")
    env["PYTHONDONTWRITEBYTECODE"] = "1"
    prism_cache: tuple[str, str, str] | None = None
    if clean_at_start and not args.no_prism_cache:
        p_sock = _prism_guard_socket(env)
        if p_sock:
            head_t = subprocess.run(
                ["git", "rev-parse", "--verify", f"{head_sha}^{{tree}}"],
                cwd=ROOT, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True, check=False,
            )
            if head_t.returncode == 0:
                base_tree = ""
                if base_sha and base_sha != "none":
                    base_t = subprocess.run(
                        ["git", "rev-parse", "--verify", f"{base_sha}^{{tree}}"],
                        cwd=ROOT, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True, check=False,
                    )
                    if base_t.returncode == 0:
                        base_tree = base_t.stdout.strip()
                prism_cache = (p_sock, head_t.stdout.strip(), base_tree)
    if sys.platform != "linux":
        # test_ci_change_areas.py forks one worker per test on Linux and runs
        # serially elsewhere (about two minutes on a Mac) unless asked.
        env.setdefault("CMUX_TEST_WORKERS", str(max(2, (os.cpu_count() or 4) // 2)))
    started = time.monotonic()
    print(
        f"cmux guards: {len(units)} groups, {sum(len(u.steps) for u in units)} steps, "
        f"head {head_sha[:12]}, base {base_sha[:12] or 'none'}, {args.jobs} workers, {os.cpu_count()} CPUs",
        flush=True,
    )
    # A stateless group's steps are independent tasks; a group whose steps
    # pass state along (GITHUB_ENV, GITHUB_PATH, a bun install) is one task.
    tasks: list[tuple[Unit, list[Step]]] = []
    for unit in units:
        if is_stateful(unit):
            tasks.append((unit, unit.steps))
        else:
            tasks.extend((unit, [step]) for step in unit.steps)
    times = read_times()

    def expected(task: tuple[Unit, list[Step]]) -> float:
        unit, steps = task
        return sum(times.get(f"{unit.label}: {step.name}", UNTIMED_SECONDS) for step in steps)

    tasks.sort(key=lambda task: (-expected(task), -len(task[1])))
    # A step that requires a clean checkout runs after the pool drains: a
    # sibling step's scratch file in the checkout would fail it (run
    # 45122790288: "checkout has non-ignored source changes" at 23 s).
    alone = [task for task in tasks if any(step.name in ALONE_STEPS for step in task[1])]
    tasks = [task for task in tasks if task not in alone]
    results: list[StepResult] = []

    def report(result: StepResult) -> None:
        results.append(result)
        elapsed = time.monotonic() - started
        # Every step prints as it finishes, so a run cut short by a
        # timeout still shows what finished and when.
        if result.ok is False:
            print(f"  FAIL {result.seconds:6.1f}s  at {elapsed:5.0f}s  {result.unit.label}: {result.step.name}", flush=True)
            print(f"::group::{result.step.name}\n{result.output.rstrip()}\n::endgroup::", flush=True)
        elif result.ok:
            tag = " [prism-cache hit]" if result.cached else ""
            print(f"  ok   {result.seconds:6.1f}s  at {elapsed:5.0f}s  {result.unit.label}: {result.step.name}{tag}", flush=True)
            if args.verbose:
                print(f"::group::{result.step.name}\n{result.output.rstrip()}\n::endgroup::", flush=True)

    # A job timeout ends this run with SIGTERM (Actions sends SIGINT first).
    # Both stop it the same way, after it names the steps still running.
    def interrupted(signum: int, _frame) -> None:
        raise KeyboardInterrupt
    previous_term = signal.signal(signal.SIGTERM, interrupted)
    pool = concurrent.futures.ThreadPoolExecutor(max_workers=max(1, args.jobs))
    futures = [pool.submit(run_steps, unit, steps, env, base_sha, args.keep_going, prism_cache=prism_cache) for unit, steps in tasks]
    try:
        for future in concurrent.futures.as_completed(futures):
            for result in future.result():
                report(result)
        pool.shutdown()
        for unit, steps in alone:
            if STOPPING.is_set():
                break
            for result in run_steps(unit, steps, env, base_sha, args.keep_going, prism_cache=prism_cache):
                report(result)
    except KeyboardInterrupt:
        signal.signal(signal.SIGTERM, signal.SIG_IGN)
        still_running = running_report()
        print(f"cmux guards: interrupted after {time.monotonic() - started:.1f}s, "
              f"{len(results)} steps done, {len(still_running)} still running:", flush=True)
        for line in still_running:
            print(line, flush=True)
        pool.shutdown(wait=False, cancel_futures=True)
        stop_running()
        print("cmux guards: interrupted", file=sys.stderr)
        return 130
    finally:
        signal.signal(signal.SIGTERM, previous_term)
    seconds = time.monotonic() - started
    write_times(results)
    slowest = sorted((r for r in results if r.ok is not None), key=lambda r: -r.seconds)[:SLOWEST_SHOWN]
    if slowest:
        print(f"slowest {len(slowest)} steps:")
        for result in slowest:
            print(f"  {result.seconds:6.1f}s  {result.unit.label}: {result.step.name}")
    # CPU the steps used against what the machine had: near 1.0 the job needs fewer steps or more
    # cores; well below it, the steps wait (sleeps, subprocess round trips) and more workers help.
    cpu = sum(os.times()[:4])
    cores = len(os.sched_getaffinity(0)) if hasattr(os, "sched_getaffinity") else (os.cpu_count() or 1)
    print(f"cmux guards: cpu {cpu:.0f}s over {seconds:.0f}s wall on {cores} cores "
          f"({cpu / max(seconds * cores, 1e-9):.0%} busy), {args.jobs} workers", flush=True)
    failed = [r for r in results if r.ok is False]
    skipped = sorted({r.step.name for r in results if r.ok is None})
    passed = sum(1 for r in results if r.ok)
    if args.results:
        outcome: dict[str, bool] = {}
        for result in results:
            if result.ok is not None:
                outcome[result.step.name] = outcome.get(result.step.name, True) and bool(result.ok)
        Path(args.results).write_text(json.dumps(outcome, indent=2, sort_keys=True) + "\n")
    print(f"cmux guards: {passed} steps passed, {len(failed)} failed, {len(skipped)} skipped (Linux only) in {seconds:.1f}s")
    if args.json_path:
        write_results(args.json_path, head_sha, base_sha, units, results, seconds)
    if failed:
        print("failed: " + "; ".join(f"{r.unit.label}: {r.step.name}" for r in failed), file=sys.stderr)
        return 1
    if args.no_stamp or args.group or args.step or args.root:
        return 0
    if not (clean_at_start and tree_is_clean()) or git("rev-parse", "HEAD") != head_sha:
        print("tree has uncommitted or untracked files (or HEAD moved); no pass stamp written. Commit, then rerun to stamp.")
        return 0
    groups = sorted({u.group or u.job for u in units})
    print(f"pass stamp: {write_stamp(head_sha, groups, skipped, seconds)}")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
