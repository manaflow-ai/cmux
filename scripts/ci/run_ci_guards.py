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

`--shard I/K` runs shard I of K: the steps whose name hashes there (shard_of), so cmux-next-guards.yml's guard
group runs as K jobs on K slots. `--merge-shards K OUT RESULTS...` joins their --results into one (merge_shard_results)
for the job that judges them.
"""

from __future__ import annotations

import argparse
import concurrent.futures
import contextlib
import dataclasses
import fcntl
import hashlib
import json
import os
import re
import signal
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path
from typing import Callable
sys.path.insert(0, str(Path(__file__).resolve().parent))
import gh_expressions  # noqa: E402  (finds each ${{ }}: a regex cuts at a }} in a string)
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
    with path.open() as handle:
        return yaml.safe_load(handle)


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
                    )
                )
            if steps:
                units.append(Unit(job=job_name, group=group, steps=steps))
    return units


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
            check_file = temp_path / "step-checks.tsv"
            check_file.unlink(missing_ok=True)
            step_env[CHECK_RESULTS_ENV] = str(check_file)
            returncode, output = run_step(step, cwd, step_env, temp_path / "step.log")
            result = StepResult(unit, step, returncode == 0, time.monotonic() - started, output,
                                read_check_results(check_file))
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
        try:
            returncode = proc.wait()
        finally:
            with RUNNING_LOCK:
                RUNNING.discard(proc.pid)
            try:
                os.killpg(proc.pid, signal.SIGKILL)
            except (ProcessLookupError, PermissionError):
                pass
        out.seek(0)
        return returncode, out.read()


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


def shard_of(name: str, count: int) -> int:
    """The shard (1..COUNT) a guard step runs in: a hash of its name, never of its place in the plan, so a step stays in
    its shard when steps are added or removed around it, and every runner, checkout and Python agrees."""
    return int(hashlib.sha256(name.encode("utf-8")).hexdigest()[:12], 16) % count + 1


def shard_units(units: list[Unit], index: int, count: int) -> list[Unit]:
    """Shard INDEX of COUNT: the steps whose name hashes there (shard_of), with each earlier step that hands them state,
    as the base re-run selects them (select_steps). The guard group ran as one job with every step, and a 4-CPU slot
    finished 637 of its 737 steps in the 32 minutes it had (run 47021138989). A step that hands state (release-notary's
    ghostty-next checkout) runs in every shard that holds a step after it; its result is red when any of them is red
    (merge_shard_results)."""
    names = {step.name for unit in units for step in unit.steps if shard_of(step.name, count) == index}
    return select_steps(units, names)


def parse_shard(value: str) -> tuple[int, int]:
    """--shard I/K: 1 <= I <= K."""
    index, sep, count = value.partition("/")
    if not (sep and index.isdigit() and count.isdigit() and 1 <= int(index) <= int(count)):
        raise argparse.ArgumentTypeError(f"--shard takes I/K with 1 <= I <= K, not {value!r}")
    return int(index), int(count)


def merge_shard_results(count: int, out: Path, shards: list[Path]) -> tuple[bool, int, int, dict[str, list[int]]]:
    """SHARDS' --results (and each one's failures) into OUT, as one run's: (complete, steps passed, steps failed,
    {red step: the shards it was red in}).

    A step's verdict is red when any shard ran it red (a step that hands state runs in each shard that needs it), and
    its failure lines are each shard's in turn. OUT is complete only when all COUNT shards left a complete result: a
    shard cut short, or one whose job failed before it uploaded any, leaves OUT incomplete, so guards_new_reds.py
    reads its unrun steps as no verdict, never as a pass. The counts are of steps, not of their checks."""
    outcome: dict[str, bool] = {}
    failures: dict[str, list[str]] = {}
    red_in: dict[str, list[int]] = {}
    complete = len(shards) == count
    for number, path in enumerate(shards, start=1):
        try:
            found = json.loads(path.read_text(encoding="utf-8"))
        except (OSError, ValueError):
            found = None
        if not isinstance(found, dict):
            safe_print(f"shard {number}/{count} {path.name}: no results: the shard's job failed or uploaded none")
            complete = False
            continue
        whole = bool(found.get("_cmux_complete", True))
        complete = complete and whole
        results = {str(k): bool(v) for k, v in found.items() if not str(k).startswith("_cmux_")}
        safe_print(f"shard {number}/{count} {path.name}: {len(results)} results, "
                   + ("complete" if whole else "cut short"))
        for key, ok in results.items():
            outcome[key] = outcome.get(key, True) and ok
            if not ok and CHECK_SEPARATOR not in key:
                red_in.setdefault(key, []).append(number)
        try:
            shard_failures = json.loads(failures_path(path).read_text(encoding="utf-8"))
        except (OSError, ValueError):
            shard_failures = {}
        for step, lines in (shard_failures.items() if isinstance(shard_failures, dict) else ()):
            if isinstance(lines, list):
                failures.setdefault(str(step), []).extend(str(line) for line in lines)
    out.parent.mkdir(parents=True, exist_ok=True)
    out.write_text(json.dumps({"_cmux_complete": complete, **outcome}, indent=2, sort_keys=True) + "\n")
    failures_path(out).write_text(json.dumps(failures, indent=1, sort_keys=True) + "\n")
    steps = {key: ok for key, ok in outcome.items() if CHECK_SEPARATOR not in key}
    passed = sum(1 for ok in steps.values() if ok)
    return complete, passed, len(steps) - passed, red_in


def merge_shards_main(argv: list[str]) -> int:
    """--merge-shards [--closing-line] K OUT RESULTS...: exit 0 when the merge is complete, 1 when it is not, 2 on a
    usage error. --closing-line marks the head's merge: it names the shard whose job log has each red step's output,
    and prints run_ci_guards.py's closing line for a complete merge, the line after which base_red_excuse.py reads the
    guard group's verdict lines (GUARD_RUN_DONE); an incomplete one prints none, so a cut-short group is never read
    as a verdict."""
    closing = argv[:1] == ["--closing-line"]
    argv = argv[1:] if closing else argv
    if len(argv) < 3 or not argv[0].isdigit() or int(argv[0]) < 1:
        safe_print("usage: run_ci_guards.py --merge-shards [--closing-line] K OUT RESULTS...", file=sys.stderr)
        return 2
    count = int(argv[0])
    complete, passed, failed, red_in = merge_shard_results(count, Path(argv[1]), [Path(p) for p in argv[2:]])
    if closing:
        for step, numbers in sorted(red_in.items()):
            where = ", ".join(f"cmux-next CI guard shard {n}/{count}" for n in numbers)
            safe_print(f"  red, its output in {where}: {step}")
    if complete and closing:
        safe_print(f"cmux guards: {passed} steps passed, {failed} failed, in {count} shards")
    elif not complete:
        safe_print(f"cmux guards shards: the merge of {count} shards is incomplete; their unfinished steps have no verdict")
    return 0 if complete else 1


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
    global ROOT, WORKFLOW
    if argv[:1] == ["--merge-shards"]:
        return merge_shards_main(argv[1:])
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--group", action="append", default=[], help="run these matrix groups or jobs instead of the fast set")
    parser.add_argument("--all", action="store_true", help="run every guard group, not only the fast set")
    parser.add_argument("--jobs", type=int, default=os.cpu_count() or 4)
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
        "--shard", type=parse_shard, metavar="I/K",
        help="run only shard I of K: the steps whose name hashes there, with the earlier steps that hand them state "
             "(shard_units); no stamp",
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

    if args.shard:
        index, count = args.shard
        total = sum(len(u.steps) for u in units)
        units = shard_units(units, index, count)
        safe_print(f"cmux guards: shard {index}/{count} holds {sum(len(u.steps) for u in units)} of {total} steps",
                   flush=True)
        if not units:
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

    clean_at_start = tree_is_clean()
    env = dict(os.environ)
    env.setdefault("CI", "true")
    env["PYTHONDONTWRITEBYTECODE"] = "1"
    if sys.platform != "linux":
        # test_ci_change_areas.py forks one worker per test on Linux and runs
        # serially elsewhere (about two minutes on a Mac) unless asked.
        env.setdefault("CMUX_TEST_WORKERS", str(max(2, (os.cpu_count() or 4) // 2)))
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
    if deadline is not None:
        deadline.cancel()
    pool.shutdown()
    seconds = time.monotonic() - started
    failed = [r for r in results if r.ok is False]
    skipped = sorted({r.step.name for r in results if r.ok is None})
    passed = sum(1 for r in results if r.ok)
    if args.results:
        write_step_results(Path(args.results), results, ROOT)
    safe_print(f"cmux guards: {passed} steps passed, {len(failed)} failed, {len(skipped)} skipped (Linux only) in {seconds:.1f}s")
    if args.json_path:
        write_results(args.json_path, head_sha, base_sha, units, results, seconds)
    if failed:
        safe_print("failed: " + "; ".join(f"{r.unit.label}: {r.step.name}" for r in failed), file=sys.stderr)
        return 1
    if (args.no_stamp or args.group or args.step or args.root or args.feat_routes or args.affected is not None
            or args.shard):
        return 0
    if not (clean_at_start and tree_is_clean()) or git("rev-parse", "HEAD") != head_sha:
        safe_print("tree has uncommitted or untracked files (or HEAD moved); no pass stamp written. Commit, then rerun to stamp.")
        return 0
    groups = sorted({u.group or u.job for u in units})
    safe_print(f"pass stamp: {write_stamp(head_sha, groups, skipped, seconds)}")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
