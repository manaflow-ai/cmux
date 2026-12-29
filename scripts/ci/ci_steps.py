#!/usr/bin/env python3
"""Route a diff to the step table's steps and run one job's steps (ci/steps.toml).

  ci/run route --paths-file F            the routed steps by job, as JSON
  ci/run run --job JOB [--paths-file F] [--label NAME] [--only NAMES] [--pr-scope] [--tier pr|push|full]
  ci/run step NAME                       run that one step here, whatever routes it, and exit with its verdict

`ci/run` is the entry (it calls this file). `run` starts the job's routed steps, as many at
once as the machine has CPUs, each as `bash -euo pipefail -c RUN` in the current directory
with the caller's environment, and prints each one's output in a log group when it ends.
When the table has a `[setup]` command for the job it runs first, once, and only when a step
is routed: it fills `$CI_TOOLS` (a directory of this run; `$CI_TOOLS/bin` leads the steps'
PATH) with what the job's steps share, where a warm machine would already hold it. A step that
lists `needs = ["bun"]` also gets that `[tools]` command run first (bun, node: a tool only the
routed steps that need it pay for), all of them at once after the setup, each in `$CI_TOOLS`. A
setup or tool that fails fails the job. It exits 1 only when a step with `blocks = true` failed. A step with
`blocks = false` that fails or runs past its timeout is a warning annotation: an advisory
step never turns its job red. A step with `remote = true` waits on another machine (the build fleet) and starts with
the job's first steps on a thread of its own. A step with `alone = true` runs by itself, after the others, in table order,
and is skipped (a notice, not a failure) once a step with `blocks = true` has failed: the job is red
already, and the re-run that fixes it runs the step anyway. `--alone-on-red` (or CI_RUN_ALONE_ON_RED=1) runs it all the same: the
post-merge batch has no re-run, so a base that stays red would otherwise never run its alone steps.
With --alone-on-red those alone steps get a time budget, red job or green: `--alone-deadline EPOCH` (or CI_ALONE_DEADLINE) is when the last
of them must have ended. One starts only with ALONE_MIN_LEFT seconds left, its timeout cut to what is left, and one
cut short is skipped with a warning, not called red: no verdict, and a later run takes its turn. `--alone-turn N` (or CI_ALONE_TURN, the
run number) rotates which one starts first, so a base that stays red runs each of them in turn, not the first few
every time (28 alone steps of 15 to 65 minutes fill no 85-minute job: base linux ran into its timeout on every run
after cmux#64297, 10:07Z and 11:32Z on 11-28, so neither showed a verdict).
Every remote step waits at once, outside the CPU steps' slots. Was `alone`, so the swift canary's and the test compile's fleet waits (each up to 25 min) ran one
after the other once every other step had ended, the linux job idle for all of it: pr pipeline / linux 13.5 runner-min
per merged PR, rolling 24 h to 11-29 01:00Z, its longest jobs 10.5-13 of their 12.8-16.3 min in swift-test-compile
(jobs 141146873013, 141190367779). A blocking step's red (not in the post-merge batch) stops a remote wait still
running (a skip with a notice, as an alone step's): the job is red already. Leo: "de facto, im asking for 99% fewer minutes of ci
time, period."
A blocking step that runs past its timeout while other steps share the machine runs once more, alone, after the
others (up to CONTENDED_RETRY_MAX of them a job, none once a step failed on its own): a timeout under contention
measures the neighbours, not the step. webviews-typecheck ran past its 360 s beside six steps and went green on a
rerun, 6 of 215 false reds in NOW's rolling 24 h to 11-29 14Z (jobs 141297814681, 141217465638, 141123081239).
One that passes is a warning; one that runs past its timeout alone too is red.
`--label NAME` says the event is a label change of NAME;
then only the steps that list NAME in `labels` run. `--only NAMES` (comma or space separated)
runs only those of the routed steps; empty means every routed step. A name the table does
not have is a notice and is skipped, never an error: the pull request that adds a step runs
against a base whose table lacks it. Two workflows run steps of the `advisory` job, each its
own (pr-body-checks.yml the description lints, pr-checks.yml the rest), so each names them.

`step NAME` runs one step by name, as its job runs it (the job's setup, the tools it needs, its timeout), with no
diff (routing never skips it), the full tier, the step's first label as the event when it lists labels, and no step
results (it always runs). Unlike `run` it exits 1 when the step fails whether or not it blocks, and 2 when the table
has no such step or the step's job runs on another OS (STEP_JOB_OS). This is the build fleet's entry for any step
(`cmux-ci run --step NAME --ref SHA`, through scripts/ci/run-step.sh; Leo, 2026-11-19: "can't you... just be able to
run whatever ci steps?"). Its child environment includes CI_STEP_NAMED=NAME. The router omits named-only steps
from jobs, with or without a diff; a routed child never inherits the named-step marker.

The table's rules (checked on load): every step names one of the table's jobs, there are
at most 8 jobs, and a step that does not block runs in the `advisory` job in class `idle`.

A step's `inputs` are path globs (`**` crosses `/`, `*` and `?` do not). A change routes the
step when it touches one of them; a step with no inputs, an unknown change, and a change to
the pipeline itself (PIPELINE_PATHS: the table, this runner, the entry, the workflow) route it
always.

`--pr-scope` (a pull request's linux job, pr-pipeline.yml) routes a step only by the inputs that name its files:
a literal path or a one-directory glob (`*`, `?`, no `**`). A step a change reaches only through a whole-directory
glob (`dir/**`, `**`) or a change to the pipeline itself is left to the post-merge batch, which runs every linux
step at the merged tip (cmux-next-pr-pipeline-linux-batch.yml) and bisects a new red there. A step with
`pr_scope = false` keeps its whole route on a pull request. An unknown diff still routes every step.

`nightly` names the nightly steps (`nightly.yml:<job>:<step>`, or a reusable nightly-*.yml it calls) a step runs the same check as: a red there stops
the nightly's publish or reds its run, found hours after the merge (Leo, 2026-11-27: "shouldn't a build check fail
beforehand fast like fast-fail is useful ci all stuff"). Such a step keeps its whole route under `--pr-scope`, and
pr_router.py starts it on a landing head of the affected tier (nightly_gate_steps), so the landing fails, not the
nightly. .github/nightly-step-coverage.json maps the nightly step back to it ({"table": NAME};
tests/test_nightly_step_coverage.py checks both directions).

`land_gate = true` starts a step the same way on a landing head of the affected tier, with no nightly counterpart: a
cheap check whose red, left to the post-merge batch, reds the base for every lane until a fix-forward lands. 11-27:
cmux#61511 landed web/tests/vm-image-pin-cmux-tui.test.ts with type errors on a head where pr-pipeline.yml never
ran (`cheap tier: starts when ready-to-land`), and web-typecheck stayed red on feat-cmux-next until #62788. It
must block, and costs its own seconds plus a linux job only on a landing head its inputs route.

Step results by input hash (the CI v2 design, "Caches: three, content-addressed", item 3). Before a
routed step runs, `run` keys it: sha256 over the step's own table entry, the job's setup and the
tools it needs, this runner, its entry and the workflow, the machine kind (RUNNER_OS, RUNNER_ARCH,
ImageOS, DEVELOPER_DIR), every tracked file of the checkout its `inputs` match (path, mode, blob
id; a step with no inputs keys on the whole tree) and the changed paths its inputs match. It asks the
fleet controller (GET /v1/ci/step-results) for a pass under that key; a pass is reported as the step's
result ("reused", with the run that passed it) and the step does not run. When every routed step is
reused the job's setup and tools do not run either. A step that passes posts its result under its key
(POST); a fork's pull request never writes. AUDIT_PERCENT of hits run anyway and post their outcome:
a fail evicts the key on the controller, and the step's real result is the job's. The key is never
weaker than routing: the runner already skips a step whose inputs a change does not touch, which
trusts the same `inputs` with the same tree. Steps that read the event (the advisory job, a step with
`labels`, a run that names one of EVENT_VARS) or set `reuse = false` always run. Any controller error
is a miss. Off: CI_STEP_RESULTS=off; controller: CI_STEP_RESULTS_URL (default the fleet's). Outside Actions it
is off unless CI_STEP_RESULTS=on (a build fleet job: CI_STEP_RESULTS_REPO, _SHA, _RUN_URL, _RUNNER name the
run, CI_STEP_RESULTS_WRITE=0 makes it read only).

CI_STEP_KEY_JOB_BLOCK=1 keys pr-pipeline.yml by the step's own job block as it runs (no comment, blank line or the
job's `timeout-minutes`, job_block_hash), not the whole file's blob id. pr-pipeline.yml changed 34 times in the 34 h
to 11-28 20:48Z, most of them a `linux` timeout raised for a new step or another job's edit, so every post-merge
batch window moved every step's key: five batches in a row reused 0 of 80-91 linux steps (runs 46113542594 ..
46164328032), each linux job 1.9-2.8 h. Unset or 0: the whole file's blob id, as before.

Shadow keys (nothing is skipped by them). Leo, 2026-12-05: "I want a small edit to trigger only the computations and
validation genuinely affected by that edit", and "Implement improvements through PRs, using conservative validation
and shadow comparisons before enabling new skip decisions." Over feat-cmux-next's last 500 landings the steps that routed only through a `**` input cost
14,880 of 22,644 routed minutes, and their keys hit about 4%: the key is the whole tree plus the changed-path list,
so every landing moves it. Beside the real key a job computes up to two more and looks each up, under the step's
name with a `@shadow-KIND` suffix (the store's own per-step numbers stay the real key's):

  nodiff  the real key less the changed-path list, for a step whose result is a function of the tree its inputs
          match alone (`reads_diff = false`, set only after reading what its run reads: crash-ratchet-base's run names
          no diff, and its script reads HEAD^1). The changed list is in every key today, so the same tree reached
          from another parent (a pull request's merge commit, then the batch at the tip) misses.
  diff    for a step marked `key = "diff"`: the changed paths its inputs match with their mode and blob id at the
          diff's base and at the head, plus every tracked file `key_inputs` matches (default: its inputs with no
          `**`). Only for a check that reads the change and its own code and nothing else; the base is
          CI_DIFF_BASE or HEAD^1, and a changed path whose blob is the same at both (the base is not the diff's)
          gives no key.

After the steps run each shadowed step prints `step-key-shadow={json}` (and appends it to CI_STEP_SHADOW_OUT when
set): both keys, whether each would have reused, the real outcome and `wrong_pass` (a shadow hit on a run that
failed; that key is evicted). A pass is stored under each shadow key. No skip follows a shadow key until its
wrong_pass stays 0 over a window. Off: CI_STEP_SHADOW=off.
"""

from __future__ import annotations

import argparse
import ast
import shlex
import bisect
import hashlib
import json
import os
import platform
try:
    import pwd
except ImportError:  # Windows
    pwd = None
import re
import shutil
import signal
import socket
import stat
import subprocess
import sys
import tempfile
import threading
import time
import tomllib
import urllib.error
import urllib.parse
import urllib.request
from collections.abc import Callable, Iterable, Mapping
from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass, field, replace
from functools import lru_cache
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
TABLE = ROOT / "ci" / "steps.toml"
# One file per step beside the table (RFD 0212, conflict-free by construction): `ci/steps.d/NAME.toml` holds the one
# table `[step.NAME]`, and `load` merges them into the table's steps. Two pull requests that each add a step add two
# files and never conflict; tests/test_ci_step_table.py refuses a new step in ci/steps.toml itself.
ENTRIES = "steps.d"
ENTRY_NAME = re.compile(r"[A-Za-z0-9_-]+")
MAX_JOBS = 8
SETUP_TIMEOUT = 600
# Each `[tools]` command, all started together after the setup: a download and a checksum, not a build.
TOOL_TIMEOUT = 180
# An alone step on a red job starts only with this much of the job's budget left (`--alone-deadline`).
ALONE_MIN_LEFT = 600
# After a step's group is killed, how long its output may still take to end. A process the step started in a session
# of its own (setsid, a daemon) is outside the group, outlives the kill and can hold the output pipe open forever:
# batch 46231028589's linux job sat 3 h+ in an unbounded read after its step's timeout, under a 2880 min ceiling.
DRAIN_TIMEOUT = 30
# Blocking steps a job runs again alone after they ran past their timeout beside others (see the module's doc).
CONTENDED_RETRY_MAX = 2
# The pipeline's own definition: a change to any of them routes every step, so the change runs what it moved.
sys.path.insert(0, str(Path(__file__).resolve().parent))
import fleet_config  # noqa: E402
from ci_process_tree import run_bounded, usable_cpus  # noqa: E402
CONTROLLER = fleet_config.controller()  # scripts/ci/fleet_config.py: read from private config at run time, never written here
PUBLIC_CONTROLLER = "https://gh-events.cmux.com"  # the controller's public listener (hq build-fleet/cmd/controller)
OIDC_AUDIENCE = "cmux-ci-step-results"
OIDC_TOKEN_TTL = 120.0
POST_WORKERS = 4
# A store call that timed out, could not connect or met a gateway's 5xx (Cloudflare's 530: origin unreachable) is
# asked once more, with RETRY_TIMEOUT, before that phase (lookups, writes) leaves the store alone.
RETRY_CALLS = 2
RETRY_TIMEOUT = 12.0
RETRY_STATUS = frozenset({500, 502, 503, 504, 520, 521, 522, 523, 524, 530})
USER_AGENT = "cmux-ci-steps/1"
STEP_KEY_VERSION = 1
AUDIT_PERCENT = 5
# A run that reads one of these depends on the event, not only on the tree: it is never reused.
EVENT_VARS = (
    "PR", "HEAD_SHA", "BODY", "MERGE_SHA", "BASE_SHA", "PATHS_LISTED", "HEAD_REF", "BASE_REF", "LABELS", "URL",
    "TREE_LISTED", "CAPTURE_LISTED", "TITLE", "GITHUB_EVENT_PATH", "DELETIONS", "ADDITIONS", "REPOSITORY",
    "GITHUB_ENV", "GITHUB_PATH", "GITHUB_OUTPUT", "SERVER", "FEED_URL", "GITHUB_SHA", "GITHUB_RUN_ID",
)
MACHINE_VARS = ("RUNNER_OS", "RUNNER_ARCH", "ImageOS", "DEVELOPER_DIR")
STEPS_TOML_PATH = "ci/steps.toml"
PIPELINE_PATHS = (STEPS_TOML_PATH, "ci/run", "scripts/ci/ci_steps.py", ".github/workflows/pr-pipeline.yml")
NON_TABLE_PIPELINE_PATHS = tuple(p for p in PIPELINE_PATHS if p != STEPS_TOML_PATH)
ADVISORY_JOB = "advisory"
# The OS (platform.system()) a job's steps run on, for `step`; a job not listed runs on Linux. `verdict` has no
# machine, so `step` refuses its steps.
STEP_JOB_OS = {"mac": "Darwin", "ios": "Darwin"}
NO_MACHINE_JOBS = ("verdict",)
LOG_LOCK = threading.Lock()
CLASSES = ("feed", "named", "pr", "batch", "idle")


class TableError(ValueError):
    pass


@dataclass(frozen=True)
class Step:
    name: str
    job: str
    run: str
    blocks: bool = True
    klass: str = "pr"
    inputs: tuple[str, ...] = ()
    # Globs a path of `inputs` may still match and route nothing (notes beside the code a step builds); a later
    # `!glob` takes a path back, as in a workflow's `paths` (the last glob that matches decides).
    ignore: tuple[str, ...] = ()
    labels: tuple[str, ...] = ()
    timeout: int = 600
    title: str = ""
    about: str = ""
    needs: tuple[str, ...] = ()
    alone: bool = False
    # The step waits on work another machine does (the build fleet's compile it submits): it holds no core here, so it
    # starts with the job's first steps on a thread of its own, not in a worker slot and not after the others.
    remote: bool = False
    reuse: bool = True
    # False: a pull request's --pr-scope route keeps every input of this step (security-holes: a secret or a
    # workflow hole must not land to be found post-merge).
    pr_scope: bool = True
    # "push": the pull request's own run leaves the step to the push tier (`--tier pr` skips it, `push` and `full` run it).
    # "full": only `--tier full` runs it (a pull request with full-ci). For a step whose check another job already makes
    # on each base commit: the base legs and the post-merge batch run `--tier push`, which leaves it out.
    tier: str = "pr"
    # The nightly.yml steps this step runs the same check as (`nightly.yml:<job>:<step>`; the module's docs).
    nightly: tuple[str, ...] = ()
    # Runs on a landing head of the affected tier when routed, as a `nightly` step does (the module's docs).
    land_gate: bool = False
    # Globs added to `inputs`, derived not kept by hand: a name in BUILT_INPUTS is built from the tree as the table
    # loads (never committed); any other is a repo file of globs, one a line (`#` comments).
    inputs_from: str = ""
    # The workflow that runs this step in a job of its own, until the step moves into `ci/run` (RFD 0217: the table
    # declares every step's inputs, so one result key covers it). `ci/run` never routes, shards or runs such a step;
    # its workflow computes its key (scripts/ci/result_key.py) from the inputs declared here.
    workflow: str = ""
    # The machine size the step asks the scheduler for (RFD 0217 part 4; sizes come from the autocloud step-sizing
    # path, 2026-11-29). Empty: the job's default machine. Not in the result key (result_key.UNKEYED_FIELDS): a bigger
    # machine gives the same result, so filling this column in reuses every stored green.
    size: str = ""
    # Shadow keys only (the module's "Shadow keys"); neither changes the real key or any skip.
    key: str = "tree"  # "diff": also key the step on the change plus `key_inputs`
    key_inputs: tuple[str, ...] = ()
    reads_diff: bool = True  # False: the step's result depends on its inputs' tree, not on which paths changed
    # False: a step that ran past its timeout is not run again alone (contended_retries). For a step whose own run is
    # already a head pass plus a base pass: its second attempt spends the same time again and ends at the same bound.
    contended_retry: bool = True


TIERS = ("pr", "push", "full", "manual")
RUN_TIERS = ("pr", "push", "full")  # what `--tier` asks for
KEY_KINDS = ("tree", "diff")
# Fields that never enter the real key: adding the shadow ones moved no existing key.
# result_key.UNKEYED_FIELDS lists the same fields but pr_scope and remote (tests/test_ci_result_key.py).
UNKEYED_FIELDS = ("title", "about", "pr_scope", "remote", "inputs_from", "workflow", "size", "key", "key_inputs",
                  "reads_diff", "contended_retry")


@dataclass
class Table:
    jobs: dict[str, str]
    steps: dict[str, Step]
    setup: dict[str, str]
    tools: dict[str, str] = field(default_factory=dict)
    source: Path | None = field(default=None, repr=False, compare=False)
    raw_inputs: dict[str, tuple[str, ...]] = field(default_factory=dict, repr=False, compare=False)


@dataclass(frozen=True)
class StepsTomlDiff:
    """Sections of ci/steps.toml that changed between base and head.

    Fails open (`all_steps=True`) on parse/git errors, non-merge commits, synthetic tables,
    or `[jobs]` / unknown top-level table changes.
    """
    all_steps: bool = False
    jobs: frozenset[str] = frozenset()
    tools: frozenset[str] = frozenset()
    steps: frozenset[str] = frozenset()

    def matches(self, step: Step, narrow: bool = False) -> bool:
        if self.all_steps:
            return not narrow
        if step.name in self.steps:
            return True
        if any(tool in self.tools for tool in step.needs):
            return True
        if not narrow and step.job in self.jobs:
            return True
        return False


@lru_cache(maxsize=4096)
def glob_pattern(glob: str) -> re.Pattern[str]:
    """A path glob: ** crosses '/', * and ? do not. Cache only the pure pattern compilation."""
    out: list[str] = []
    i = 0
    while i < len(glob):
        if glob.startswith("**/", i):
            out.append("(?:.*/)?")
            i += 3
        elif glob.startswith("**", i):
            out.append(".*")
            i += 2
        elif glob[i] == "*":
            out.append("[^/]*")
            i += 1
        elif glob[i] == "?":
            out.append("[^/]")
            i += 1
        else:
            out.append(re.escape(glob[i]))
            i += 1
    return re.compile("".join(out) + r"\Z")


@lru_cache(maxsize=1024)
def _compile_input_matcher(globs: tuple[str, ...]) -> Callable[[str], bool]:
    literals: set[str] = set()
    wildcards: list[str] = []
    for glob in globs:
        if "*" in glob or "?" in glob:
            wildcards.append(glob_pattern(glob).pattern)
        else:
            literals.add(glob)
    if not wildcards:
        return literals.__contains__
    match_fn = re.compile("|".join(f"(?:{p})" for p in wildcards)).match
    if not literals:
        return lambda path: match_fn(path) is not None
    return lambda path: path in literals or match_fn(path) is not None


def input_matcher(globs: Iterable[str]) -> Callable[[str], bool]:
    """Match exact paths by membership; compile only patterns containing * or ?.

    The derived Python and shell input maps contain many literal paths.
    These have the same semantics as glob_pattern(g).match(path), including
    regex punctuation and the exact end-of-string boundary.
    """
    return _compile_input_matcher(globs if isinstance(globs, tuple) else tuple(globs))


# An `inputs_from` built where it is used, not committed (Leo, 2026-10-21: "don't commit generatable files";
# cmuxterm-hq RFD 0048): name -> the scripts/ci module whose derived_inputs(root) lists its globs from the tree. Their
# committed copies (ci/test-reads.txt, ci/shell-guard-reads.txt) drifted whenever feat-cmux-next was merged into a
# pull request, the land queue's own base merge included, and each drift refused the pull request until someone ran
# `--write` by hand. A sparse checkout that loads the table holds BUILT_INPUTS_SPARSE, what the builders read
# (tests/test_ci_step_table.py checks every one). scripts/ci/generated-files.json registers both as "build".
BUILT_INPUTS = {
    "ci/test-reads.txt": "python_tests_reading_changes",
    "ci/shell-guard-reads.txt": "shell_guards_reading_changes",
}
BUILT_INPUTS_SPARSE = (
    "scripts/ci/python_tests_reading_changes.py",
    "scripts/ci/shell_guards_reading_changes.py",
    "scripts/ci/focused_tests.py",
    "tests/**/*.py",
    "tests/**/*.sh",
    "tests/**/*.bash",
    "tests/test-execution.d/",
    "scripts/tests/test_*.py",
    "scripts/**/*.sh",
    "scripts/**/*.bash",
    ".github/workflows/ci-guards.yml",
)
_BUILT_INPUTS_CONTENT_GLOBS: dict[str, tuple[str, ...]] = {
    "ci/test-reads.txt": (
        "scripts/ci/python_tests_reading_changes.py",
        "scripts/ci/focused_tests.py",
        "scripts/ci/run_python_test_lane.py",
        "scripts/ci/test_execution_registry.py",
        "tests/**/*.py",
        "tests/test-execution.toml",
        "tests/test-execution.d/**",
        "scripts/tests/test_*.py",
    ),
    "ci/shell-guard-reads.txt": (
        "scripts/ci/shell_guards_reading_changes.py",
        "scripts/ci/ci_process_tree.py",
        "tests/**/*.sh",
        "tests/**/*.bash",
        "scripts/**/*.sh",
        "scripts/**/*.bash",
        ".github/workflows/ci-guards.yml",
    ),
}
_built_inputs: dict[tuple[str, str], tuple[str, ...]] = {}
# The Python map parses every test (about 4 s); a tree seen before reads it back. The key hashes every tracked path
# (path existence/counts affect derived globs) plus blob SHAs and working-tree bytes only for files the builder reads,
# so unrelated source edits hit the cache while any relevant edit or tracked path change misses.
BUILT_INPUTS_CACHE = Path(os.environ.get("XDG_CACHE_HOME") or Path.home() / ".cache") / "cmux-ci-built-inputs"
BUILT_INPUTS_PRISM_SCOPE = "built-inputs"
BUILT_INPUTS_PRISM_TTL_S = 86400
BUILT_INPUTS_PRISM_MAX_BYTES = 4 << 20
DEFAULT_PRISMD_SOCKET = "/run/cmux-prismd/prismd.sock"
_PRISMD_CONNECT_TIMEOUT_S = 0.5


def _prismd_is_disabled(env: Mapping[str, str] | None = None) -> bool:
    e = os.environ if env is None else env
    if (e.get("CMUX_PRISMD_DISABLE") or "").strip() == "1":
        return True
    if (e.get("CMUX_PRISM_DAEMON") or "").strip().lower() in ("0", "off", "false", "no"):
        return True
    return False


def _prismd_socket_live(path: str, timeout_s: float = _PRISMD_CONNECT_TIMEOUT_S) -> bool:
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


def _resolve_prismd_socket(env: Mapping[str, str] | None = None, *, auto_discover: bool = True) -> str | None:
    """Resolve a live local prismd AF_UNIX socket, honoring Rule #0 (Yield-If-Set) and opt-outs."""
    if not hasattr(socket, "AF_UNIX"):
        return None
    e = os.environ if env is None else env
    if _prismd_is_disabled(e):
        return None
    # Rule #0 (Yield-If-Set): preserve explicit PRISM_DAEMON_SOCKET, including "" as explicit disable.
    if "PRISM_DAEMON_SOCKET" in e:
        explicit = (e.get("PRISM_DAEMON_SOCKET") or "").strip()
        return explicit if (explicit and _prismd_socket_live(explicit)) else None
    candidates: list[str] = []
    cmux_sock = (e.get("CMUX_PRISMD_SOCKET") or "").strip()
    if cmux_sock:
        candidates.append(cmux_sock)
    if auto_discover:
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
        candidates.append(DEFAULT_PRISMD_SOCKET)
        xdg_runtime = (e.get("XDG_RUNTIME_DIR") or "").strip()
        if xdg_runtime:
            candidates.append(os.path.join(xdg_runtime, "cmux-prismd", "prismd.sock"))
    seen: set[str] = set()
    for cand in candidates:
        if not cand or cand in seen:
            continue
        seen.add(cand)
        if _prismd_socket_live(cand):
            return cand
    return None


def _built_inputs_shared_enabled() -> bool:
    return os.environ.get("CMUX_BUILT_INPUTS_SHARED_CACHE", "1").strip().lower() not in ("0", "false", "off", "no")


def _built_inputs_prismd_socket(env: Mapping[str, str] | None = None) -> str | None:
    if not _built_inputs_shared_enabled():
        return None
    return _resolve_prismd_socket(env, auto_discover=True)


def _built_inputs_shared_file(tree: str) -> Path | None:
    if not _built_inputs_shared_enabled():
        return None
    if "CMUX_CI_SHARED_CACHE_DIR" in os.environ:
        shared = os.environ.get("CMUX_CI_SHARED_CACHE_DIR", "").strip()
    else:
        shared = os.environ.get("CI_SHARED_CACHE_DIR", "").strip()
    if not shared:
        return None
    return Path(shared) / "built-inputs" / f"{tree}.txt"


def _atomic_write_text(dest: Path, text: str) -> None:
    try:
        dest.parent.mkdir(parents=True, exist_ok=True)
        partial = dest.with_suffix(f".{os.getpid()}.tmp")
        partial.write_text(text, encoding="utf-8")
        partial.replace(dest)
    except OSError:
        pass


def _built_inputs_content_globs(name: str) -> tuple[str, ...]:
    globs = _BUILT_INPUTS_CONTENT_GLOBS.get(name)
    if globs is None:
        globs = tuple(f"{g}**" if g.endswith("/") else g for g in BUILT_INPUTS_SPARSE)
        module = BUILT_INPUTS.get(name)
        if module:
            globs += (f"scripts/ci/{module}.py",)
    return globs


def _built_inputs_content_matcher(name: str) -> Callable[[str], bool]:
    return input_matcher(_built_inputs_content_globs(name))


def _built_inputs_fast_prefixes(name: str) -> tuple[str, ...] | None:
    """Literal path prefixes covering every glob in `_built_inputs_content_globs(name)`, or None if unbounded."""
    prefixes: set[str] = set()
    for glob in _built_inputs_content_globs(name):
        wild = min((i for i in (glob.find("*"), glob.find("?"), glob.find("[")) if i != -1), default=-1)
        head = glob if wild == -1 else glob[:wild]
        if not head:
            return None
        prefixes.add(head)
    return tuple(sorted(prefixes)) if prefixes else None


def _built_inputs_dirty_pathspecs() -> tuple[str, ...]:
    """Minimal directory/literal pathspecs covering all globs any built-inputs builder can inspect."""
    specs: set[str] = set()
    all_globs: list[str] = list(BUILT_INPUTS_SPARSE)
    for globs in _BUILT_INPUTS_CONTENT_GLOBS.values():
        all_globs.extend(globs)
    for module in BUILT_INPUTS.values():
        all_globs.append(f"scripts/ci/{module}.py")
    for glob in all_globs:
        wild = min((i for i in (glob.find("*"), glob.find("?"), glob.find("[")) if i != -1), default=-1)
        head = (glob if wild == -1 else glob[:wild]).rstrip("/")
        if not head:
            return ()
        top = head.split("/", 1)[0] if "/" in head and wild != -1 else head
        specs.add(top)
    # Collapse child pathspecs already covered by a parent directory pathspec (e.g. scripts/ci/* under scripts).
    ordered = sorted(specs)
    collapsed: list[str] = []
    for sp in ordered:
        if any(sp.startswith(p + "/") for p in collapsed):
            continue
        collapsed.append(sp)
    return tuple(collapsed)


_DIRTY_PREFETCH_MAX_BYTES = 1 << 20
_DIRTY_PREFETCH_STREAM = object()


def _git_tree_snapshot(root: Path) -> tuple[list[tuple[bytes, bytes, str]], list[tuple[bytes, str]]] | None:
    """Read git index entries and dirty/untracked builder paths once per checkout snapshot."""
    def git(*args: str) -> bytes:
        return run_bounded(["git", "-C", str(root), *args], capture_output=True, check=True, timeout=60).stdout

    pathspecs = _built_inputs_dirty_pathspecs()
    status_args: tuple[str, ...] = (
        ("status", "--porcelain", "-z", "--untracked-files=no", "--", *pathspecs)
        if pathspecs
        else ("status", "--porcelain", "-z", "--untracked-files=no")
    )
    untracked_args: tuple[str, ...] = (
        ("ls-files", "-o", "--exclude-standard", "-z", "--", *pathspecs)
        if pathspecs
        else ("ls-files", "-o", "--exclude-standard", "-z")
    )
    try:
        with ThreadPoolExecutor(max_workers=3) as pool:
            f_index = pool.submit(git, "ls-files", "-s", "-z")
            f_status = pool.submit(git, *status_args)
            f_untracked = pool.submit(git, *untracked_args)
            raw_index = f_index.result()
            raw_status = f_status.result()
            raw_untracked = f_untracked.result()
        index_entries: list[tuple[bytes, bytes, str]] = []
        for entry in raw_index.split(b"\0"):
            if not entry:
                continue
            meta, sep, path_bytes = entry.partition(b"\t")
            if not sep:
                continue
            index_entries.append((meta, path_bytes, path_bytes.decode("utf-8", "replace")))
        status_entries = raw_status.split(b"\0")
        changed: list[bytes] = []
        i = 0
        while i < len(status_entries):
            entry = status_entries[i]
            i += 1
            if len(entry) <= 3:
                continue
            xy = entry[:2]
            changed.append(entry[3:])
            if b"R" in xy or b"C" in xy:
                if i < len(status_entries) and status_entries[i]:
                    changed.append(status_entries[i])
                i += 1
        changed.extend(raw_untracked.split(b"\0"))
    except (OSError, subprocess.SubprocessError):
        return None
    dirty_paths = [(pb, pb.decode("utf-8", "replace")) for pb in sorted({c for c in changed if c})]
    return index_entries, dirty_paths


def _read_dirty_file_cached(root: Path, path: str) -> bytes | object:
    """Read dirty file bytes (<=1 MiB) for parallel _tree_key hashing, b'-' on OSError, or sentinel to stream."""
    target = root / path
    try:
        st = target.stat()
        if not stat.S_ISREG(st.st_mode):
            return _DIRTY_PREFETCH_STREAM
        if st.st_size > _DIRTY_PREFETCH_MAX_BYTES:
            return _DIRTY_PREFETCH_STREAM
        return target.read_bytes()
    except OSError:
        return b"-"


def _tree_key(root: Path, name: str,
              _snapshot: tuple[list[tuple[bytes, bytes, str]], list[tuple[bytes, str]]] | None = None,
              _dirty_cache: dict[str, bytes | object] | None = None) -> str | None:
    """A digest of the tree's contents as the builders read them, or None without git."""
    snap = _git_tree_snapshot(root) if _snapshot is None else _snapshot
    if snap is None:
        return None
    index_entries, dirty_paths = snap
    content_matches = _built_inputs_content_matcher(name)
    fast_prefixes = _built_inputs_fast_prefixes(name)
    digest = hashlib.sha256(f"v2\0{name}\0".encode())
    upd = digest.update
    if fast_prefixes is not None:
        for meta, path_bytes, path in index_entries:
            if path.startswith(fast_prefixes) and content_matches(path):
                upd(b"M\0")
                upd(meta)
                upd(b"\t")
                upd(path_bytes)
                upd(b"\0")
            else:
                upd(b"P\0")
                upd(path_bytes)
                upd(b"\0")
    else:
        for meta, path_bytes, path in index_entries:
            if content_matches(path):
                upd(b"M\0")
                upd(meta)
                upd(b"\t")
                upd(path_bytes)
                upd(b"\0")
            else:
                upd(b"P\0")
                upd(path_bytes)
                upd(b"\0")
    matched_dirty = [
        (pb, p) for pb, p in dirty_paths
        if (fast_prefixes is None or p.startswith(fast_prefixes)) and content_matches(p)
    ]
    if matched_dirty:
        dcache = _dirty_cache if _dirty_cache is not None else {}
        missing_paths = [p for _, p in matched_dirty if p not in dcache]
        if len(missing_paths) >= 16:
            workers = min(8, os.cpu_count() or 4)
            with ThreadPoolExecutor(max_workers=workers) as pool:
                for p, data in zip(missing_paths, pool.map(lambda rel: _read_dirty_file_cached(root, rel), missing_paths)):
                    dcache[p] = data
        buf: bytearray | None = None
        mv: memoryview | None = None
        for path_bytes, path in matched_dirty:
            upd(b"\0D\0")
            upd(path_bytes)
            upd(b"\0")
            cached_data = dcache.get(path)
            if isinstance(cached_data, bytes):
                upd(cached_data)
                continue
            if cached_data is None:
                data = _read_dirty_file_cached(root, path)
                dcache[path] = data
                if isinstance(data, bytes):
                    upd(data)
                    continue
            if buf is None:
                buf = bytearray(65536)
                mv = memoryview(buf)
            try:
                with (root / path).open("rb") as fh:
                    while True:
                        n = fh.readinto(mv)  # type: ignore[arg-type]
                        if not n:
                            break
                        upd(mv[:n])  # type: ignore[index]
            except OSError:
                upd(b"-")
    return digest.hexdigest()


def built_inputs(name: str, root: Path = ROOT,
                 _snapshot_box: list | None = None) -> tuple[str, ...]:
    """The globs BUILT_INPUTS[name] derives from the tree at ROOT, once a process and once a tree (BUILT_INPUTS_CACHE).
    The tree's own builder runs (a base table is built by the base's script)."""
    key = (str(root), name)
    if key not in _built_inputs:
        if _snapshot_box is not None:
            if not _snapshot_box:
                _snapshot_box.append(_git_tree_snapshot(root))
                _snapshot_box.append({})
            dirty_cache = _snapshot_box[1] if len(_snapshot_box) > 1 and isinstance(_snapshot_box[1], dict) else None
            tree = _tree_key(root, name, _snapshot=_snapshot_box[0], _dirty_cache=dirty_cache)
        else:
            tree = _tree_key(root, name)
        cached = BUILT_INPUTS_CACHE / f"{tree}.txt" if tree else None
        shared_cached = _built_inputs_shared_file(tree) if tree else None
        prism_sock = _built_inputs_prismd_socket() if tree else None
        try:
            if cached and cached.is_file():
                _built_inputs[key] = tuple(cached.read_text(encoding="utf-8").splitlines())
                return _built_inputs[key]
        except OSError:
            pass
        try:
            if shared_cached and shared_cached.is_file():
                raw_text = shared_cached.read_text(encoding="utf-8")
                _built_inputs[key] = tuple(raw_text.splitlines())
                if cached:
                    _atomic_write_text(cached, raw_text)
                return _built_inputs[key]
        except OSError:
            pass
        if tree and prism_sock and PRISM_AC_HEX64_RE.match(tree):
            resp = _prismd_uds_request(
                prism_sock,
                "GET",
                f"/v1/ac/{BUILT_INPUTS_PRISM_SCOPE}/{tree}",
                timeout=0.25,
                max_bytes=BUILT_INPUTS_PRISM_MAX_BYTES,
            )
            if resp is not None and resp[0] == 200:
                try:
                    raw_text = resp[1].decode("utf-8")
                except UnicodeDecodeError:
                    raw_text = None
                if raw_text is not None:
                    _built_inputs[key] = tuple(raw_text.splitlines())
                    if cached:
                        _atomic_write_text(cached, raw_text)
                    if shared_cached:
                        _atomic_write_text(shared_cached, raw_text)
                    return _built_inputs[key]
        import importlib.util

        module = BUILT_INPUTS[name]
        source = root / "scripts" / "ci" / f"{module}.py"
        if not source.is_file():
            raise TableError(f"`inputs_from` {name} is built by {source.relative_to(root)}, which this tree lacks")
        sys.path.insert(0, str(source.parent))
        try:
            spec = importlib.util.spec_from_file_location(f"_built_inputs_{module}", source)
            builder = importlib.util.module_from_spec(spec)
            spec.loader.exec_module(builder)
            _built_inputs[key] = tuple(builder.derived_inputs(root))
        except (OSError, subprocess.SubprocessError, ImportError, AttributeError) as e:
            raise TableError(f"`inputs_from` {name}: {source.relative_to(root)} could not build it: {e}") from e
        finally:
            sys.path.remove(str(source.parent))
        serialized = "".join(f"{g}\n" for g in _built_inputs[key])
        if cached:
            _atomic_write_text(cached, serialized)
        if shared_cached:
            _atomic_write_text(shared_cached, serialized)
        if tree and prism_sock and PRISM_AC_HEX64_RE.match(tree):
            payload = serialized.encode("utf-8")
            if len(payload) <= BUILT_INPUTS_PRISM_MAX_BYTES:
                _prismd_uds_request(
                    prism_sock,
                    "PUT",
                    f"/v1/ac/{BUILT_INPUTS_PRISM_SCOPE}/{tree}",
                    body=payload,
                    headers={
                        "Content-Type": "text/plain; charset=utf-8",
                        "X-Prism-TTL-Seconds": str(BUILT_INPUTS_PRISM_TTL_S),
                    },
                    timeout=0.25,
                    max_bytes=4096,
                )
    return _built_inputs[key]


def parse(doc: dict, root: Path = ROOT) -> Table:
    jobs = doc.get("jobs") or {}
    if not jobs or not all(isinstance(v, str) for v in jobs.values()):
        raise TableError("[jobs] names each job with a one-line description")
    if len(jobs) > MAX_JOBS:
        raise TableError(f"[jobs] has {len(jobs)} jobs; the PR pipeline has at most {MAX_JOBS}")
    setup = doc.get("setup") or {}
    for job, command in setup.items():
        if job not in jobs:
            raise TableError(f"[setup] {job!r} is not one of [jobs] {sorted(jobs)}")
        if not isinstance(command, str) or not command.strip():
            raise TableError(f"[setup] {job}: a command")
    tools = doc.get("tools") or {}
    for tool, command in tools.items():
        if not isinstance(command, str) or not command.strip():
            raise TableError(f"[tools] {tool}: a command")
    steps: dict[str, Step] = {}
    raw_inputs: dict[str, tuple[str, ...]] = {}
    known = set(Step.__dataclass_fields__) - {"name", "klass"} | {"class"}
    tree_snapshot_box: list = []
    static_inputs_cache: dict[str, tuple[str, ...]] = {}
    for name, raw in (doc.get("step") or {}).items():
        unknown = set(raw) - known
        if unknown:
            raise TableError(f"step {name}: unknown keys {sorted(unknown)}")
        for key in ("job", "run"):
            if not isinstance(raw.get(key), str) or not raw[key].strip():
                raise TableError(f"step {name}: `{key}` is required")
        step = Step(
            name=name,
            job=raw["job"],
            run=raw["run"],
            blocks=raw.get("blocks", True),
            klass=raw.get("class", "pr"),
            inputs=tuple(raw.get("inputs", ())),
            ignore=tuple(raw.get("ignore", ())),
            labels=tuple(raw.get("labels", ())),
            timeout=raw.get("timeout", 600),
            title=raw.get("title", ""),
            about=raw.get("about", ""),
            needs=tuple(raw.get("needs", ())),
            alone=raw.get("alone", False),
            remote=raw.get("remote", False),
            reuse=raw.get("reuse", True),
            pr_scope=raw.get("pr_scope", True),
            tier=raw.get("tier", "pr"),
            nightly=tuple(raw.get("nightly", ())),
            land_gate=raw.get("land_gate", False),
            inputs_from=raw.get("inputs_from", ""),
            workflow=raw.get("workflow", ""),
            size=raw.get("size", ""),
            key=raw.get("key", "tree"),
            key_inputs=tuple(raw.get("key_inputs", ())),
            reads_diff=raw.get("reads_diff", True),
            contended_retry=raw.get("contended_retry", True),
        )
        if step.key not in KEY_KINDS:
            raise TableError(f"step {name}: `key` is one of {list(KEY_KINDS)}")
        if step.key_inputs and step.key != "diff":
            raise TableError(f"step {name}: `key_inputs` goes with key = \"diff\"")
        if not isinstance(step.reads_diff, bool) or (step.key == "diff" and not step.reads_diff):
            raise TableError(f"step {name}: `reads_diff` is true or false, and a key = \"diff\" step reads the diff")
        if step.inputs_from:
            raw_inputs[name] = step.inputs
        if step.inputs_from in BUILT_INPUTS:
            step = replace(step, inputs=step.inputs + built_inputs(step.inputs_from, root,
                                                                   _snapshot_box=tree_snapshot_box))
        elif step.inputs_from:
            cached_lines = static_inputs_cache.get(step.inputs_from)
            if cached_lines is None:
                listed = root / step.inputs_from
                if not listed.is_file():
                    raise TableError(f"step {name}: `inputs_from` {step.inputs_from} is not a file")
                cached_lines = tuple(
                    line.strip() for line in listed.read_text(encoding="utf-8").splitlines()
                    if line.strip() and not line.startswith("#"))
                static_inputs_cache[step.inputs_from] = cached_lines
            step = replace(step, inputs=step.inputs + cached_lines)
        if step.workflow and (not isinstance(step.workflow, str) or not re.fullmatch(
                r"\.github/workflows/[A-Za-z0-9_.-]+\.ya?ml", step.workflow)):
            raise TableError(f"step {name}: `workflow` names the .github/workflows/ file that runs it")
        if step.size and (not isinstance(step.size, str) or not re.fullmatch(r"[0-9]+c[0-9]+g", step.size)):
            raise TableError(f"step {name}: `size` is COREScRAMg, e.g. 8c32g")
        if step.tier not in TIERS:
            raise TableError(f"step {name}: `tier` is one of {TIERS}")
        if step.job not in jobs:
            raise TableError(f"step {name}: job {step.job!r} is not one of [jobs] {sorted(jobs)}")
        if not isinstance(step.blocks, bool):
            raise TableError(f"step {name}: `blocks` is true or false")
        if not isinstance(step.alone, bool):
            raise TableError(f"step {name}: `alone` is true or false")
        if not isinstance(step.remote, bool):
            raise TableError(f"step {name}: `remote` is true or false")
        if step.remote and step.alone:
            raise TableError(f"step {name}: a `remote` step runs beside the others, an `alone` one after them: not both")
        if not isinstance(step.reuse, bool):
            raise TableError(f"step {name}: `reuse` is true or false")
        if not isinstance(step.pr_scope, bool):
            raise TableError(f"step {name}: `pr_scope` is true or false")
        if not all(isinstance(n, str) and re.fullmatch(r"nightly(-[a-z0-9-]+)?\.yml:[^:]+:.+", n) for n in step.nightly) or (
                step.nightly and not step.blocks):
            raise TableError(f"step {name}: `nightly` lists a blocking step's nightly*.yml:<job>:<step> counterparts")
        if not isinstance(step.land_gate, bool) or (step.land_gate and not step.blocks):
            raise TableError(f"step {name}: `land_gate` is true or false, on a blocking step")
        if step.tier in ("manual", "full") and (step.nightly or step.land_gate):
            raise TableError(f"step {name}: a {step.tier} step cannot have a nightly or landing gate")
        if step.klass not in CLASSES:
            raise TableError(f"step {name}: class {step.klass!r} is not one of {CLASSES}")
        if not step.blocks and (step.job != ADVISORY_JOB or step.klass != "idle"):
            raise TableError(f"step {name}: a step that does not block runs in job {ADVISORY_JOB!r}, class 'idle'")
        if step.blocks and step.job == ADVISORY_JOB:
            raise TableError(f"step {name}: job {ADVISORY_JOB!r} holds only steps that do not block")
        if not all(isinstance(t, str) and t in tools for t in step.needs):
            raise TableError(f"step {name}: `needs` names tools of [tools] {sorted(tools)}")
        if not isinstance(step.timeout, int) or step.timeout <= 0:
            raise TableError(f"step {name}: `timeout` is a positive number of seconds")
        if not all(isinstance(g, str) and g and not g.startswith(("/", "!")) for g in step.inputs):
            raise TableError(f"step {name}: `inputs` are repo-relative path globs")
        if not all(isinstance(g, str) and g.lstrip("!") and not g.lstrip("!").startswith("/") for g in step.ignore) or (
                step.ignore and (not step.inputs or step.ignore[0].startswith("!"))):
            raise TableError(f"step {name}: `ignore` holds repo-relative path globs, beside `inputs`")
        steps[name] = step
    return Table(jobs=dict(jobs), steps=steps, setup=dict(setup), tools=dict(tools), raw_inputs=raw_inputs)


def merge_entries(doc: dict, entries: Mapping[str, str]) -> dict:
    """The table's document with each `steps.d/NAME.toml` text (ENTRIES) merged in as its step NAME."""
    steps = dict(doc.get("step") or {})
    entry_before = doc.get("entry_before") or {}
    if not isinstance(entry_before, dict):
        raise TableError("entry_before is a map of step-file names to existing step names")
    for name, text in sorted(entries.items()):
        where = f"ci/{ENTRIES}/{name}.toml"
        if not ENTRY_NAME.fullmatch(name):
            raise TableError(f"{where}: a step file is named NAME.toml, NAME of letters, digits, `-` and `_`")
        try:
            raw = tomllib.loads(text)
        except tomllib.TOMLDecodeError as error:
            raise TableError(f"{where}: {error}") from error
        if set(raw) != {"step"} or not isinstance(raw["step"], dict) or set(raw["step"]) != {name}:
            raise TableError(f"{where}: holds the one table [step.{name}] and nothing else")
        if name in steps:
            raise TableError(f"step {name}: in both ci/steps.toml and {where}")
        before = entry_before.get(name)
        if before is None:
            steps[name] = raw["step"][name]
            continue
        if not isinstance(before, str) or before not in steps:
            raise TableError(f"entry_before[{name!r}] names no existing step {before!r}")
        ordered = {}
        for key, value in steps.items():
            if key == before:
                ordered[name] = raw["step"][name]
            ordered[key] = value
        steps = ordered
    return {**doc, "step": steps}


def entry_texts(path: Path = TABLE) -> dict[str, str]:
    """NAME -> text of each step file beside the table at PATH (none when it has no ENTRIES directory)."""
    entries = path.parent / ENTRIES
    if not entries.is_dir():
        return {}
    return {f.stem: f.read_text(encoding="utf-8") for f in sorted(entries.glob("*.toml"))}


def raw_steps(path: Path = TABLE) -> dict:
    """Every step's TOML table, the table's and its step files' (`tomllib.loads(...)["step"]`, merged)."""
    return merge_entries(tomllib.loads(path.read_text(encoding="utf-8")), entry_texts(path))["step"]


def table_texts(path: Path = TABLE) -> list[str]:
    """The table's text and each step file's: what a reader that greps the step table for a command reads."""
    return [path.read_text(encoding="utf-8"), *entry_texts(path).values()]


def load(path: Path = TABLE) -> Table:
    resolved = Path(path).resolve()
    table = parse(merge_entries(tomllib.loads(resolved.read_text(encoding="utf-8")), entry_texts(resolved)),
                  root=resolved.parent.parent)
    table.source = resolved
    return table


def own_inputs(name: str, path: Path = TABLE) -> list[str]:
    """A step's `inputs` as its table entry spells them, without its `inputs_from`."""
    doc = merge_entries(tomllib.loads(path.read_text(encoding="utf-8")), entry_texts(path))
    return list(doc["step"][name].get("inputs", ()))


def step_file(path: str) -> str | None:
    """The step a `ci/steps.d/NAME.toml` path defines, else None."""
    match = re.fullmatch(rf"ci/{re.escape(ENTRIES)}/({ENTRY_NAME.pattern})\.toml", path)
    return match.group(1) if match else None


def named_input(glob: str) -> bool:
    """An input that names the step's own files: a literal path or a glob inside one directory (no `**`). A `**`
    glob reaches a whole directory tree, so a pull request leaves a step it alone routes to the post-merge batch."""
    return "**" not in glob


def input_lines_to_add(inputs: list[str] | tuple[str, ...], files: list[str]) -> list[str]:
    """The exact `inputs = [...]` lines (one `DIR/*` per directory, sorted) a step needs so every file in FILES matches
    one of its named inputs. `**` is not an option: a `**` input leaves the step to the post-merge batch (named_input).
    Empty when every file is already routed."""
    named = [glob_pattern(g) for g in inputs if named_input(g)]
    dirs = sorted({f.rsplit("/", 1)[0] + "/*" for f in files if not any(p.match(f) for p in named)})
    return [f'  "{d}",' for d in dirs]


def diff_steps_toml(base_text: str, head_text: str) -> StepsTomlDiff:
    """Compare two ci/steps.toml texts section by section; fail open on parse error or [jobs] change."""
    try:
        base_doc = tomllib.loads(base_text)
        head_doc = tomllib.loads(head_text)
    except Exception:  # noqa: BLE001
        return StepsTomlDiff(all_steps=True)
    known = {"jobs", "setup", "tools", "step"}
    for key in (set(base_doc) | set(head_doc)) - known:
        if base_doc.get(key) != head_doc.get(key):
            return StepsTomlDiff(all_steps=True)
    if base_doc.get("jobs") != head_doc.get("jobs"):
        return StepsTomlDiff(all_steps=True)
    base_setup = base_doc.get("setup") or {}
    head_setup = head_doc.get("setup") or {}
    base_tools = base_doc.get("tools") or {}
    head_tools = head_doc.get("tools") or {}
    base_steps = base_doc.get("step") or {}
    head_steps = head_doc.get("step") or {}
    if not all(isinstance(d, dict) for d in (base_setup, head_setup, base_tools, head_tools, base_steps, head_steps)):
        return StepsTomlDiff(all_steps=True)
    changed_jobs = frozenset(j for j in (set(base_setup) | set(head_setup)) if base_setup.get(j) != head_setup.get(j))
    changed_tools = frozenset(t for t in (set(base_tools) | set(head_tools)) if base_tools.get(t) != head_tools.get(t))
    changed_steps = frozenset(s for s in (set(base_steps) | set(head_steps)) if base_steps.get(s) != head_steps.get(s))
    return StepsTomlDiff(all_steps=False, jobs=changed_jobs, tools=changed_tools, steps=changed_steps)


def steps_toml_diff_from_git(root: Path | None, rel: str = STEPS_TOML_PATH,
                             base_ref: str | None = None, head_ref: str | None = None) -> StepsTomlDiff:
    """Section-level diff of ci/steps.toml in git at ROOT.

    Without explicit refs, reads HEAD^1..HEAD only on a two-parent PR merge commit (HEAD^2 exists),
    so multi-commit push ranges never under-route. Any git/read error or identical bytes fails open.
    """
    if root is None:
        return StepsTomlDiff(all_steps=True)
    try:
        if base_ref is None and head_ref is None:
            merge = subprocess.run(["git", "-C", str(root), "rev-parse", "-q", "--verify", "HEAD^2"],
                                   capture_output=True, timeout=10)
            if merge.returncode != 0:
                return StepsTomlDiff(all_steps=True)
            base_ref, head_ref = "HEAD^1", "HEAD"
        elif base_ref is None or head_ref is None:
            return StepsTomlDiff(all_steps=True)
        base = subprocess.run(["git", "-C", str(root), "show", f"{base_ref}:{rel}"],
                              capture_output=True, text=True, timeout=10)
        head = subprocess.run(["git", "-C", str(root), "show", f"{head_ref}:{rel}"],
                              capture_output=True, text=True, timeout=10)
        if base.returncode != 0 or head.returncode != 0 or base.stdout == head.stdout:
            return StepsTomlDiff(all_steps=True)
        return diff_steps_toml(base.stdout, head.stdout)
    except Exception:  # noqa: BLE001
        return StepsTomlDiff(all_steps=True)


def _resolve_steps_toml_diff(table: Table, paths: list[str] | None,
                             steps_toml_diff: StepsTomlDiff | None = None) -> StepsTomlDiff | None:
    if steps_toml_diff is not None or not paths or STEPS_TOML_PATH not in paths:
        return steps_toml_diff
    root = table.source.parent.parent if table.source is not None else None
    return steps_toml_diff_from_git(root)


def routed(step: Step, paths: list[str] | None, pr_scope: bool = False,
           steps_toml_diff: StepsTomlDiff | None = None) -> bool:
    """Whether a diff of `paths` needs the step. No inputs, or an unknown diff, routes it. PR_SCOPE: only the step's
    named inputs route it, and a change to the pipeline does not route every step (see the module's `--pr-scope`)."""
    if step.tier == "manual":
        return False
    narrow = pr_scope and step.pr_scope and not step.nightly and not step.land_gate
    if not step.inputs or paths is None:
        return True
    if not narrow and any(p in NON_TABLE_PIPELINE_PATHS for p in paths):
        return True
    if STEPS_TOML_PATH in paths:
        diff = steps_toml_diff if steps_toml_diff is not None else StepsTomlDiff(all_steps=True)
        if diff.matches(step, narrow=narrow):
            return True
    # A step's own file routes that step, and only it: a change to one step reruns that step, not the table.
    if any(step_file(p) == step.name for p in paths):
        return True
    matches = input_matcher(g for g in step.inputs if not narrow or named_input(g))
    kept = ignore_filter(step)
    return any(matches(path) and kept(path) for path in paths)


def ignore_filter(step: Step):
    """path -> whether the step's `ignore` keeps it (a later `!glob` brings a path back): routed() and step_key()
    both read the step's inputs through it, so a note the step ignores neither routes it nor changes its key."""
    ignored = [(g.startswith("!"), glob_pattern(g.lstrip("!"))) for g in reversed(step.ignore)]

    def kept(path: str) -> bool:
        return next((back for back, i in ignored if i.match(path)), True)

    return kept


def nightly_gate_steps(table: Table, paths: list[str] | None, jobs: tuple[str, ...] | list[str] = (),
                       steps_toml_diff: StepsTomlDiff | None = None) -> list[str]:
    """The steps with a `nightly` counterpart or `land_gate` a diff of PATHS routes (every input kept), in JOBS when
    given."""
    diff = _resolve_steps_toml_diff(table, paths, steps_toml_diff)
    return [step.name for step in table.steps.values()
            if not step.workflow and (step.nightly or step.land_gate) and (not jobs or step.job in jobs)
            and routed(step, paths, pr_scope=True, steps_toml_diff=diff)]


def controller_land_gates(table: Table, paths: list[str] | None) -> list[str]:
    """The `land_gate` steps of the linux job a diff of PATHS routes (every input kept) that need no tool download and
    hold no remote machine: the ones the controller's `land-gates` required check runs at a landing head
    (feat-parity-check.sh land-gates). A `tier = "push"` step (bun, node or rust) and a `remote` one (the build
    fleet's compile) stay with pr-pipeline.yml's labeled linux job.

    Why: cmux#73232 and #75070 changed cmux-next.yml without tests/test_cmux_next_checks_workflow.py and merged from
    the cheap tier with no ready-to-land label, so next-checks-structure never ran on either; 17 reds sat on the base
    until #75260 (e9df6294), each blamed on later pull requests."""
    return [name for name in nightly_gate_steps(table, paths, ("linux",))
            if table.steps[name].land_gate and table.steps[name].tier != "push" and not table.steps[name].remote]


def route(table: Table, paths: list[str] | None, label: str | None = None,
          pr_scope: bool = False, tier: str = "full",
          steps_toml_diff: StepsTomlDiff | None = None) -> dict[str, list[str]]:
    """Each job's routed steps. TIER "pr" leaves out the steps marked `tier = "push"` but not a `land_gate` one; "pr" and
    "push" leave out those marked `tier = "full"`; "full" keeps every step.

    A land_gate step is the merge's check, so the pr tier keeps it: cmux#70405's landing head found the step table
    unreadable on the router's sparse checkout, ran the whole linux route with no --only list at `--tier pr`, and so
    never ran webviews-checks (push tier, land_gate); it merged 15 unused string keys onto feat-cmux-next
    (tests/test_ci_step_table.py LandGateStepsInThePrTierTest)."""
    diff = _resolve_steps_toml_diff(table, paths, steps_toml_diff)
    jobs: dict[str, list[str]] = {}
    for step in table.steps.values():
        if step.workflow:
            continue  # its own workflow runs it (Step.workflow)
        if tier == "pr" and step.tier == "push" and not step.land_gate:
            continue
        if tier != "full" and step.tier == "full":
            continue
        if label is not None and label not in step.labels:
            continue
        if routed(step, paths, pr_scope, steps_toml_diff=diff):
            jobs.setdefault(step.job, []).append(step.name)
    return jobs


# File path exported to each step: scripts/ci/new_red_only.sh writes a line here whenever it excuses a head failure
# against HEAD^1. Empty/absent on a clean head pass, so ci_steps.py distinguishes clean head passes from base-excused
# passes and never caches a base-excused pass under a tree key.
EXCUSED_FILE_ENV = "CI_NEW_RED_ONLY_EXCUSED_FILE"
# Substrings in a step's `run` indicating it reads a git diff, base revision, or changed-paths list directly even on
# a clean head pass; excluded from automatic `@shadow-clean` tree-key measurement.
_DIFF_READ_MARKERS = (
    "HEAD^",
    "HEAD~",
    "CI_PATHS_FILE",
    "--changed-range",
    "python_tests_reading_changes.py",
    "shell_guards_reading_changes.py",
    "acpmux_protocol_ir_gate.py",
    "test_ci_owned_pool_sources.py",
    "react-apps-check-fleet.sh",
    "git diff",
)


def uses_new_red_only(step: Step) -> bool:
    """Whether STEP wraps its command in scripts/ci/new_red_only.sh."""
    return "new_red_only.sh" in step.run


# Defense-in-depth stdout markers emitted by fast_gate_webviews_checks.py whenever a failing head check is
# excused (base comparison, new-check transition, optional-only typecheck, or nightly advisory), in addition
# to CI_NEW_RED_ONLY_EXCUSED_FILE.
_WEBVIEWS_EXCUSED_OUTPUT_MARKERS = (
    "and this adds nothing to it",
    "adds errors only in optional units",
    "base has no command, so this transition is not charged",
    "never fails the nightly",
)


def _uses_webviews_typecheck_gate(step: Step) -> bool:
    """Whether STEP runs fast_gate_webviews_checks.py exclusively for whole-tree `typecheck` (never `--skip`
    or lint checks that honor CMUX_WEB_LINT_CHANGED_FILES, so a clean head pass depends only on the head tree)."""
    if "fast_gate_webviews_checks.py" not in step.run or "--skip" in step.run:
        return False
    only_args = re.findall(r"--only(?:=|\s+)(\S+)", step.run)
    return bool(only_args) and all(arg == "typecheck" for arg in only_args)


def _new_red_only_tree_candidate(step: Step) -> bool:
    """A new_red_only.sh step whose run does not itself name a git diff or base revision: a clean head pass
    (never excused by HEAD^1) depends only on the head tree and is measured under `@shadow-clean`."""
    return uses_new_red_only(step) and not any(marker in step.run for marker in _DIFF_READ_MARKERS)


# Pure-tree steps gated by `python3 -I scripts/ci/web_subareas.py has <subarea> || exit 0`:
# when the diff does not touch <subarea>, web_subareas.py prints `web subarea <subarea>: not routed by N changed paths`
# and exits 1 (short-circuiting to exit 0 without running tests). Those unrun skips are marked `Result.not_routed=True`
# and NEVER stored as passes (nor counted as false-hit evictions on audit), while a full routed pass depends only on the
# head tree (e.g. agent-pane-real-acpmux, chat-flow-shift-budget, web-tests-1..4, web-production-build, web-instant-navigation).
_WEB_SUBAREAS_HAS_RE = re.compile(r"web_subareas\.py\s+has\s+([a-z0-9_]+)\s*\|\|\s*exit\s+0")
_WEB_SUBAREAS_NOT_ROUTED_RE = re.compile(r"^web subarea [a-z0-9_]+: not routed by \d+ changed paths$", re.M)


def _uses_web_subareas_gate(step: Step) -> bool:
    """Whether STEP short-circuits via `web_subareas.py has <subarea> || exit 0` and otherwise runs a pure-tree
    check with no diff/base reads (excludes react-apps-check-fleet.sh via _DIFF_READ_MARKERS)."""
    return bool(_WEB_SUBAREAS_HAS_RE.search(step.run)) and not any(
        marker in step.run for marker in _DIFF_READ_MARKERS
    )


def _clean_head_tree_candidate(step: Step) -> bool:
    """A diff-gated or base-fallback step whose genuine full-tree pass depends only on the head tree:
    pure-tree new_red_only.sh steps, fast_gate_webviews_checks.py --only typecheck, and pure-tree
    web_subareas.py has <subarea> || exit 0 steps."""
    return (
        _new_red_only_tree_candidate(step)
        or _uses_webviews_typecheck_gate(step)
        or _uses_web_subareas_gate(step)
    )


@dataclass
class Result:
    step: Step
    code: int | None  # None: ran past its timeout
    seconds: float
    output: str
    reused: str = ""  # the run whose pass this step reused; empty when it ran
    skipped: bool = False  # an alone step not started, or a remote one stopped: a blocking step had failed
    excused: bool = False  # True when new_red_only.sh excused a head failure against HEAD^1
    not_routed: bool = False  # True when web_subareas.py has <area> || exit 0 skipped without running tests

    @property
    def ok(self) -> bool:
        return self.skipped or self.code == 0


def reusable(step: Step) -> bool:
    """Whether the step's result is a function of the tree alone (see the module's "Step results")."""
    if not step.reuse or step.job == ADVISORY_JOB or step.labels or not step.blocks:
        return False
    return not any(re.search(r"\$\{?" + var + r"\b", step.run) for var in EVENT_VARS)


_MODE_INTERN = {"100644": "100644", "100755": "100755", "120000": "120000", "160000": "160000"}


def _parse_ls_tree_z(out: str) -> list[tuple[str, str, str]]:
    """Parse `git ls-tree -r -z` output into [(path, mode, oid), ...] with minimal string/tuple allocations."""
    files: list[tuple[str, str, str]] = []
    append = files.append
    intern_mode = _MODE_INTERN.get
    for entry in out.split("\0"):
        if not entry:
            continue
        tab = entry.find("\t")
        if tab > 12 and entry[6] == " " and entry[11] == " ":
            # Fast path for the 99.99% standard `100644 blob <oid>\t<path>` entry (6-char mode, 4-char kind).
            raw_mode = entry[:6]
            mode = intern_mode(raw_mode, raw_mode)
            append((entry[tab + 1:], mode, entry[12:tab]))
        elif tab != -1:
            mode, _kind, oid = entry[:tab].split(" ", 2)
            append((entry[tab + 1:], intern_mode(mode, mode), oid))
        else:
            mode, _kind, oid = entry.split(" ", 2)
            append(("", intern_mode(mode, mode), oid))
    return files


def tracked_files(root: Path) -> list[tuple[str, str, str]] | None:
    """(path, mode, object id) of every tracked path of the checkout's HEAD; None when git cannot say."""
    try:
        out = run_bounded(["git", "ls-tree", "-r", "-z", "--full-tree", "HEAD"], cwd=root, capture_output=True,
                             timeout=60, check=True).stdout.decode("utf-8", "surrogateescape")
    except (OSError, subprocess.SubprocessError):
        return None
    return _parse_ls_tree_z(out)


def head_tree(root: Path) -> str | None:
    try:
        return run_bounded(["git", "rev-parse", "HEAD^{tree}"], cwd=root, capture_output=True, text=True,
                              timeout=30, check=True).stdout.strip() or None
    except (OSError, subprocess.SubprocessError):
        return None


WORKFLOW_PATH = ".github/workflows/pr-pipeline.yml"


def job_block_hash(text: str, job: str) -> str | None:
    """sha256 of `jobs.<job>` in pr-pipeline.yml as it runs: its lines less comments, blank lines and the job's own
    `timeout-minutes` (a step's bound is its table entry's `timeout`, already in the key), with the workflow's
    top-level `env:` block, which every job's steps read. None: no such job."""
    lines: list[str] = []
    top_env: list[str] = []
    in_jobs = in_env = found = False
    for line in text.splitlines():
        if re.match(r"^\S", line):
            in_jobs = line.rstrip() == "jobs:"
            in_env = re.sub(r"\s+#.*$", "", line).rstrip() == "env:"
            found = False
            continue
        if in_env:
            if line.strip() and not line.lstrip().startswith("#"):
                top_env.append(re.sub(r"\s+#\s.*$", "", line).rstrip())
            continue
        head = re.match(r"^  ([A-Za-z0-9_-]+):\s*(#.*)?$", line)
        if in_jobs and head:
            found = head.group(1) == job
            if found:
                lines.append(line.split("#", 1)[0].rstrip())
            continue
        if not found or not line.strip() or line.lstrip().startswith("#"):
            continue
        if re.match(r"^    timeout-minutes:", line):
            continue
        lines.append(re.sub(r"\s+#\s.*$", "", line).rstrip())
    if not lines:
        return None
    if top_env:
        lines = ["env:", *top_env, *lines]
    return hashlib.sha256("\n".join(lines).encode("utf-8", "surrogateescape")).hexdigest()


def job_blocks(root: Path, env: Mapping[str, str], jobs: Iterable[str]) -> dict[str, str]:
    """Each job's job_block_hash at the checkout, when CI_STEP_KEY_JOB_BLOCK=1; empty otherwise or unreadable."""
    if env.get("CI_STEP_KEY_JOB_BLOCK", "") != "1":
        return {}
    try:
        text = (root / WORKFLOW_PATH).read_text(encoding="utf-8", errors="surrogateescape")
    except OSError:
        return {}
    return {j: h for j in sorted(set(jobs)) if (h := job_block_hash(text, j))}


def _result_key():
    """scripts/ci/result_key.py, beside this file: the one key encoding. Loaded on first use, by path (`python3 -I`
    puts no script folder on sys.path); every sparse checkout that holds this file holds it too
    (tests/test_ci_step_table.py)."""
    import importlib.util

    if "result_key" in sys.modules:
        return sys.modules["result_key"]
    spec = importlib.util.spec_from_file_location("result_key", Path(__file__).resolve().parent / "result_key.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    sys.modules["result_key"] = module
    return module


def _deadline_http():
    """scripts/ci/deadline_http.py, beside this file: bounded HTTP transport for prism-blobs /ac/ calls."""
    import importlib.util

    if "deadline_http" in sys.modules:
        return sys.modules["deadline_http"]
    spec = importlib.util.spec_from_file_location("deadline_http", Path(__file__).resolve().parent / "deadline_http.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    sys.modules["deadline_http"] = module
    return module


_PIPELINE_KEY_PATHS = tuple(p for p in PIPELINE_PATHS if p != "ci/steps.toml")
_PIPELINE_KEY_PATH_SET = frozenset(_PIPELINE_KEY_PATHS)


def _prefix_upper_bound(prefix: str) -> str | None:
    """Smallest string strictly greater than every string starting with PREFIX, or None if unrepresentable."""
    code = ord(prefix[-1])
    if code >= 0x10FFFF:
        return None
    return prefix[:-1] + chr(code + 1)


def _glob_literal_prefix(glob: str) -> str:
    """Leading literal path prefix before the first `*` or `?` wildcard in GLOB."""
    star = glob.find("*")
    qmark = glob.find("?")
    if star == -1:
        cut = qmark
    elif qmark == -1:
        cut = star
    else:
        cut = min(star, qmark)
    return glob if cut == -1 else glob[:cut]


def _classify_unanchored_glob(glob: str) -> tuple[str, str] | None:
    """Classify common unanchored globs for O(1) index lookup (when paths have no newlines):
    - `**/<literal>` (no `*`, `?`, `/` in literal) -> `("basename", literal)`
    - `**/*<suffix>` (no `*`, `?`, `/` in suffix, starting with `.`) -> `("ext", suffix)`
    Returns None for any other pattern (handled by full regex fallback)."""
    if not glob.startswith("**/"):
        return None
    tail = glob[3:]
    if not tail or "/" in tail:
        return None
    if "*" not in tail and "?" not in tail:
        return ("basename", tail)
    if tail.startswith("*.") and "*" not in tail[1:] and "?" not in tail[1:]:
        return ("ext", tail[1:])
    return None


def _digest_with_files_json(doc_without_files: dict, files_json_bytes: bytes) -> str:
    """Compute the exact same SHA-256 as `result_key.digest({**doc_without_files, 'files': matched})`
    without re-serializing `matched` through `json.dumps`."""
    sentinel = f"__CMUX_FILES_JSON_SLOT_{id(doc_without_files)}__"
    doc_stub = dict(doc_without_files)
    doc_stub["files"] = sentinel
    raw = json.dumps(doc_stub, sort_keys=True, separators=(",", ":"), default=list)
    quoted = f'"{sentinel}"'
    first = raw.find(quoted)
    if first == -1 or raw.find(quoted, first + len(quoted)) != -1:
        # Impossible in practice, fail-safe to standard digest via decoded JSON.
        doc_stub["files"] = json.loads(files_json_bytes.decode("utf-8"))
        return _result_key().digest(doc_stub)
    h = hashlib.sha256()
    h.update(raw[:first].encode("utf-8", "surrogateescape"))
    h.update(files_json_bytes)
    h.update(raw[first + len(quoted):].encode("utf-8", "surrogateescape"))
    return h.hexdigest()


# Printable ASCII (0x20..0x7e) excluding `"` (0x22) and `\` (0x5c): safe for direct JSON string bytes
# without escaping, 100% bit-identical to `json.dumps([path, mode, oid], separators=(",", ":"))`.
_SAFE_JSON_ASCII_RE = re.compile(r"^[\x20\x21\x23-\x5b\x5d-\x7e]+$")


def _encode_file_entry_json(path: str, mode: str, oid: str) -> bytes:
    if (
        _SAFE_JSON_ASCII_RE.match(path) is not None
        and _SAFE_JSON_ASCII_RE.match(mode) is not None
        and _SAFE_JSON_ASCII_RE.match(oid) is not None
    ):
        return f'["{path}","{mode}","{oid}"]'.encode("ascii")
    return json.dumps([path, mode, oid], separators=(",", ":")).encode("utf-8", "surrogateescape")


class TrackedFilesIndex:
    """Single-pass in-memory index over `tracked_files(root)` for O(1) literal/basename/ext/pipeline
    lookups, O(log N + K) prefix-bisect glob matching, and memoized `(inputs, ignore)` JSON payloads
    across `step_key()` and `shadow_keys()`. Guaranteed bit-exact with linear scans over `files`."""

    __slots__ = (
        "files",
        "by_path",
        "sorted_paths",
        "sorted_indices",
        "has_newline",
        "has_duplicates",
        "_pipeline_oids",
        "_by_basename",
        "_by_ext",
        "_entry_json",
        "_match_cache",
        "_match_json_cache",
        "_lock",
    )

    def __init__(self, files: list[tuple[str, str, str]]) -> None:
        self.files = files
        by_path: dict[str, tuple[int, str, str]] = {}
        has_newline = False
        has_duplicates = False
        pipeline_oids: dict[str, str] = {}
        wanted = _PIPELINE_KEY_PATH_SET
        paths_in_order: list[str] = []
        is_sorted = True
        prev_path = ""

        for idx, (path, mode, oid) in enumerate(files):
            if "\n" in path:
                has_newline = True
            if path in by_path:
                has_duplicates = True
            by_path[path] = (idx, mode, oid)
            if path in wanted:
                pipeline_oids[path] = oid
            if is_sorted and idx > 0 and path < prev_path:
                is_sorted = False
            prev_path = path
            paths_in_order.append(path)

        if is_sorted:
            self.sorted_paths = paths_in_order
            self.sorted_indices = list(range(len(files)))
        else:
            # C-level tuple Timsort: zero Python key-lambda callbacks across 90k+ paths.
            pairs = sorted((path, idx) for idx, path in enumerate(paths_in_order))
            self.sorted_paths = [p for p, _ in pairs]
            self.sorted_indices = [i for _, i in pairs]
        self.by_path = by_path
        self.has_newline = has_newline
        self.has_duplicates = has_duplicates
        self._pipeline_oids = pipeline_oids
        self._by_basename: dict[str, list[int]] | None = None
        self._by_ext: dict[str, list[int]] | None = None
        self._entry_json: list[bytes | None] = [None] * len(files)
        self._match_cache: dict[tuple[tuple[str, ...], tuple[str, ...]], list[list[str]]] = {}
        self._match_json_cache: dict[tuple[tuple[str, ...], tuple[str, ...]], bytes] = {}
        self._lock = threading.Lock()

    def _ensure_tail_indexes(self) -> tuple[dict[str, list[int]], dict[str, list[int]]]:
        by_base = self._by_basename
        by_ext = self._by_ext
        if by_base is not None and by_ext is not None:
            return by_base, by_ext
        by_base = {}
        by_ext = {}
        for idx, (path, _mode, _oid) in enumerate(self.files):
            slash = path.rfind("/")
            base = path if slash == -1 else path[slash + 1:]
            by_base.setdefault(base, []).append(idx)
            dot = base.rfind(".")
            if dot != -1:
                by_ext.setdefault(base[dot:], []).append(idx)
        with self._lock:
            if self._by_basename is None:
                self._by_basename = by_base
                self._by_ext = by_ext
            return self._by_basename, self._by_ext

    def pipeline_files(self, job: str, blocks: Mapping[str, str] | None) -> dict[str, str]:
        pipeline = {p: self._pipeline_oids.get(p, "") for p in _PIPELINE_KEY_PATHS}
        if blocks and job in blocks:
            pipeline[WORKFLOW_PATH] = f"job:{blocks[job]}"
        return pipeline

    def head_state(self, path: str) -> str:
        entry = self.by_path.get(path)
        return f"{entry[1]} {entry[2]}" if entry is not None else ""

    def _match_indices(self, inputs: tuple[str, ...], ignore: tuple[str, ...]) -> list[int]:
        files = self.files
        if not inputs:
            return []
        literals: list[str] = []
        pure_prefixes: list[str] = []
        prefix_suffixes: dict[str, list[str]] = {}
        prefix_wildcards: dict[str, list[str]] = {}
        basename_globs: list[str] = []
        ext_globs: list[str] = []
        unanchored_wildcards: list[str] = []
        match_all = False

        for glob in inputs:
            if "*" not in glob and "?" not in glob:
                literals.append(glob)
            elif glob == "**" and not self.has_newline:
                match_all = True
                break
            else:
                prefix = _glob_literal_prefix(glob)
                if (
                    not self.has_newline
                    and prefix
                    and glob == prefix + "**"
                    and _prefix_upper_bound(prefix) is not None
                ):
                    pure_prefixes.append(prefix)
                elif (
                    not self.has_newline
                    and prefix
                    and prefix.endswith("/")
                    and glob.startswith(prefix + "**/*.")
                    and "*" not in glob[len(prefix) + 4:]
                    and "?" not in glob[len(prefix) + 4:]
                    and "/" not in glob[len(prefix) + 4:]
                    and _prefix_upper_bound(prefix) is not None
                ):
                    prefix_suffixes.setdefault(prefix, []).append(glob[len(prefix) + 4:])
                elif prefix and _prefix_upper_bound(prefix) is not None:
                    prefix_wildcards.setdefault(prefix, []).append(glob_pattern(glob).pattern)
                else:
                    classified = None if self.has_newline else _classify_unanchored_glob(glob)
                    if classified is not None:
                        kind, val = classified
                        if kind == "basename":
                            basename_globs.append(val)
                        else:
                            ext_globs.append(val)
                    else:
                        unanchored_wildcards.append(glob_pattern(glob).pattern)

        if match_all:
            if ignore:
                ignored = [(g.startswith("!"), glob_pattern(g.lstrip("!"))) for g in reversed(ignore)]
                return [
                    idx
                    for idx, (path, _mode, _oid) in enumerate(files)
                    if next((back for back, pat in ignored if pat.match(path)), True)
                ]
            return list(range(len(files)))
        if unanchored_wildcards or self.has_duplicates:
            matches = input_matcher(inputs)
            if ignore:
                ignored = [(g.startswith("!"), glob_pattern(g.lstrip("!"))) for g in reversed(ignore)]
                return [
                    idx
                    for idx, (path, _mode, _oid) in enumerate(files)
                    if matches(path) and next((back for back, pat in ignored if pat.match(path)), True)
                ]
            return [idx for idx, (path, _mode, _oid) in enumerate(files) if matches(path)]

        matched_indices: set[int] = set()
        by_path = self.by_path
        for lit in literals:
            hit = by_path.get(lit)
            if hit is not None:
                matched_indices.add(hit[0])

        if basename_globs or ext_globs:
            by_base, by_ext = self._ensure_tail_indexes()
            for name in basename_globs:
                hits = by_base.get(name)
                if hits:
                    matched_indices.update(hits)
            for ext in ext_globs:
                if ext.count(".") == 1:
                    hits = by_ext.get(ext)
                    if hits:
                        matched_indices.update(hits)
                else:
                    last_ext = ext[ext.rfind("."):]
                    hits = by_ext.get(last_ext)
                    if hits:
                        for idx in hits:
                            path = files[idx][0]
                            slash = path.rfind("/")
                            base = path if slash == -1 else path[slash + 1:]
                            if base.endswith(ext):
                                matched_indices.add(idx)

        sorted_paths = self.sorted_paths
        sorted_indices = self.sorted_indices

        # Prune redundant pure prefixes (e.g. "a/b/" when "a/" is already present).
        if len(pure_prefixes) > 1:
            pure_prefixes.sort()
            pruned: list[str] = []
            for pref in pure_prefixes:
                if not pruned or not pref.startswith(pruned[-1]):
                    pruned.append(pref)
            pure_prefixes = pruned

        for pref in pure_prefixes:
            lo = bisect.bisect_left(sorted_paths, pref)
            hi_key = _prefix_upper_bound(pref)
            hi = bisect.bisect_left(sorted_paths, hi_key) if hi_key is not None else len(sorted_paths)
            if lo < hi:
                matched_indices.update(sorted_indices[lo:hi])

        for pref, suffixes in prefix_suffixes.items():
            lo = bisect.bisect_left(sorted_paths, pref)
            hi_key = _prefix_upper_bound(pref)
            hi = bisect.bisect_left(sorted_paths, hi_key) if hi_key is not None else len(sorted_paths)
            if lo >= hi:
                continue
            suf_tuple = tuple(suffixes)
            for pos in range(lo, hi):
                if sorted_paths[pos].endswith(suf_tuple):
                    matched_indices.add(sorted_indices[pos])

        for pref, pats in prefix_wildcards.items():
            lo = bisect.bisect_left(sorted_paths, pref)
            hi_key = _prefix_upper_bound(pref)
            hi = bisect.bisect_left(sorted_paths, hi_key) if hi_key is not None else len(sorted_paths)
            if lo >= hi:
                continue
            rx = re.compile("|".join(f"(?:{pat})" for pat in pats)).match
            for pos in range(lo, hi):
                if rx(sorted_paths[pos]) is not None:
                    matched_indices.add(sorted_indices[pos])

        ordered = sorted(matched_indices)
        if not ignore:
            return ordered
        ignored = [(g.startswith("!"), glob_pattern(g.lstrip("!"))) for g in reversed(ignore)]
        return [
            idx
            for idx in ordered
            if next((back for back, pat in ignored if pat.match(files[idx][0])), True)
        ]

    def match(self, inputs: Iterable[str], ignore: Iterable[str] = ()) -> list[list[str]]:
        inputs = tuple(inputs)
        ignore = tuple(ignore)
        cache_key = (inputs, ignore)
        with self._lock:
            cached = self._match_cache.get(cache_key)
        if cached is not None:
            return cached
        files = self.files
        ordered = self._match_indices(inputs, ignore)
        result = [[files[idx][0], files[idx][1], files[idx][2]] for idx in ordered]
        with self._lock:
            self._match_cache[cache_key] = result
        return result

    def match_json_bytes(self, inputs: Iterable[str], ignore: Iterable[str] = ()) -> bytes:
        """Cached UTF-8 JSON array bytes for `self.match(inputs, ignore)`.

        Lazily encodes each matched file entry once across all steps in this index without
        allocating intermediate `[path, mode, oid]` lists per step.
        """
        inputs = tuple(inputs)
        ignore = tuple(ignore)
        # Normalize match-all without ignore to a single shared cache key `("**",)` so every
        # `**`-input step shares ONE serialized 90k-file JSON payload!
        norm_key = (("**",), ignore) if (not self.has_newline and "**" in inputs) else (inputs, ignore)
        with self._lock:
            cached = self._match_json_cache.get(norm_key)
        if cached is not None:
            return cached
        ordered = self._match_indices(norm_key[0], norm_key[1])
        if not ordered:
            encoded = b"[]"
        else:
            files = self.files
            entry_json = self._entry_json
            parts: list[bytes] = []
            append = parts.append
            for idx in ordered:
                piece = entry_json[idx]
                if piece is None:
                    path, mode, oid = files[idx]
                    piece = _encode_file_entry_json(path, mode, oid)
                    entry_json[idx] = piece
                append(piece)
            encoded = b"[" + b",".join(parts) + b"]"
        with self._lock:
            self._match_json_cache[norm_key] = encoded
        return encoded


def build_files_index(files: list[tuple[str, str, str]]) -> TrackedFilesIndex:
    """Build a reusable [`TrackedFilesIndex`] over `tracked_files(root)`."""
    return TrackedFilesIndex(files)


def pipeline_files(files: list[tuple[str, str, str]], job: str, blocks: Mapping[str, str] | None,
                   _index: TrackedFilesIndex | None = None) -> dict[str, str]:
    """The pipeline's own files every key holds (their blob ids; pr-pipeline.yml by its job block with BLOCKS)."""
    if _index is not None:
        return _index.pipeline_files(job, blocks)
    oids: dict[str, str] = {}
    wanted = _PIPELINE_KEY_PATH_SET
    for path, _mode, oid in files:
        if path in wanted:
            oids[path] = oid
    pipeline = {p: oids.get(p, "") for p in _PIPELINE_KEY_PATHS}
    if blocks and job in blocks:
        pipeline[WORKFLOW_PATH] = f"job:{blocks[job]}"
    return pipeline


COVERED_PYTHON_TESTS_ENV = "CI_COVERED_PYTHON_TESTS"
_PYTHON_TEST_PATH_RE = re.compile(r"(?<![A-Za-z0-9_./-])tests/test_[A-Za-z0-9_]+\.py\b")
_FOR_LIST_RE = re.compile(r"^for\s+([A-Za-z_][A-Za-z0-9_]*)\s+in\s+([^;]+?);\s*do\b")
_CHECKS_GROUP_RE = re.compile(r"\bg=([A-Za-z0-9_-]+)\b.*scripts/ci/cmux-next-slow-checks\.txt")


def _unconditional_python_tests_in_step(
    step: Step,
    root: Path = ROOT,
    *,
    _slow_checks_cache: list[str] | None = None,
) -> set[str]:
    """tests/test_*.py files that STEP unconditionally executes when routed in this job.

    Conservative by design (fail-closed toward keeping a test in python-tests-reading-changes):
    - Advisory (`not step.blocks`), `alone`, `remote`, and `python-tests-reading-changes*` steps cover nothing.
    - Steps with dynamic PR-scope selectors (`tooling_steps.py` or `want ` helpers) cover nothing.
    - Lines starting with `if`/`elif` or inside conditional branches are skipped.
    """
    if (
        not step.blocks
        or step.alone
        or step.remote
        or step.name.startswith("python-tests-reading-changes")
    ):
        return set()
    run = step.run or ""
    if "tooling_steps.py" in run or "want " in run:
        return set()

    # Join shell line continuations (`\` + newline) and drop comments.
    logical_lines: list[str] = []
    buf = ""
    for raw_line in run.splitlines():
        stripped = raw_line.strip()
        if not stripped or stripped.startswith("#"):
            if buf:
                logical_lines.append(buf)
                buf = ""
            continue
        if stripped.endswith("\\"):
            buf += stripped[:-1] + " "
        else:
            logical_lines.append(buf + stripped)
            buf = ""
    if buf:
        logical_lines.append(buf)

    found: set[str] = set()
    loop_vars: dict[str, list[str]] = {}
    in_if_depth = 0
    for line in logical_lines:
        # Track simple top-level if/fi depth so tests inside conditional `if ...; then` blocks are not assumed covered.
        if re.match(r"^(?:if|elif)\b", line):
            if not re.search(r"\bfi\b\s*$", line):
                in_if_depth += 1
            continue
        if re.match(r"^fi\b", line):
            in_if_depth = max(0, in_if_depth - 1)
            continue
        if in_if_depth > 0:
            continue

        m_for = _FOR_LIST_RE.match(line)
        if m_for:
            var, items = m_for.group(1), m_for.group(2).split()
            loop_vars[var] = [item.strip("\"'") for item in items if item.strip("\"'")]
            for item in loop_vars[var]:
                if _PYTHON_TEST_PATH_RE.fullmatch(item):
                    found.add(item)
            continue

        # Expand `python3 "tests/test_ci_$t.py"` from an unconditional `for t in ...; do` loop.
        for var, items in loop_vars.items():
            for pat_m in re.finditer(
                r"tests/(test_[A-Za-z0-9_]*)(?:\$" + re.escape(var) + r"|\$\{" + re.escape(var) + r"\})([A-Za-z0-9_]*\.py)",
                line,
            ):
                prefix, suffix = pat_m.group(1), pat_m.group(2)
                for item in items:
                    cand = f"tests/{prefix}{item}{suffix}"
                    if _PYTHON_TEST_PATH_RE.fullmatch(cand):
                        found.add(cand)

        # Direct `python3 ... tests/test_*.py` or `new_red_only.sh ... -- python3 tests/test_*.py` invocations.
        if "python3" in line:
            for match in _PYTHON_TEST_PATH_RE.findall(line):
                found.add(match)

        # Named group from scripts/ci/cmux-next-slow-checks.txt (e.g. `checks-structure`).
        m_grp = _CHECKS_GROUP_RE.search(line)
        if m_grp:
            group_name = m_grp.group(1)
            if _slow_checks_cache is not None and _slow_checks_cache:
                slow_text = _slow_checks_cache[0]
            else:
                slow_path = root / "scripts" / "ci" / "cmux-next-slow-checks.txt"
                try:
                    slow_text = slow_path.read_text(encoding="utf-8")
                except OSError:
                    slow_text = ""
                if _slow_checks_cache is not None:
                    _slow_checks_cache.append(slow_text)
            on = False
            for sline in slow_text.splitlines():
                s = sline.strip()
                if s.startswith("["):
                    on = (s == f"[{group_name}]")
                    continue
                if on and s and not s.startswith("#") and "python3" in s:
                    for match in _PYTHON_TEST_PATH_RE.findall(s):
                        found.add(match)

    return found


def covered_python_tests(steps: list[Step], root: Path = ROOT) -> set[str]:
    """Every tests/test_*.py unconditionally executed by blocking sibling steps in STEPS."""
    covered: set[str] = set()
    slow_checks_cache: list[str] = []
    for step in steps:
        covered.update(_unconditional_python_tests_in_step(step, root, _slow_checks_cache=slow_checks_cache))
    return covered


def _step_built_inputs(step: Step) -> tuple[str, ...]:
    raw = getattr(step, "built_inputs", ())
    if not raw:
        return ()
    return tuple(str(p) for p in raw if p)


def _has_unbuilt_inputs(step: Step, root: Path) -> bool:
    built = _step_built_inputs(step)
    return bool(built) and any(not (root / p).is_file() for p in built)


def _sha256_file(path: Path) -> str:
    """Stream-hash PATH without allocating whole-file bytes in Python heap (C file_digest on 3.11+)."""
    with path.open("rb") as fh:
        file_digest = getattr(hashlib, "file_digest", None)
        if file_digest is not None:
            return file_digest(fh, "sha256").hexdigest()
        h = hashlib.sha256()
        buf = bytearray(65536)
        mv = memoryview(buf)
        while True:
            n = fh.readinto(mv)
            if not n:
                break
            h.update(mv[:n])
        return h.hexdigest()


def _built_inputs_digest(
    step: Step,
    root: Path,
    *,
    _digest_cache: dict[tuple[str, int, int, int], str] | None = None,
) -> list[list[str]] | None:
    built = _step_built_inputs(step)
    if not built:
        return []
    digests: list[list[str]] = []
    for rel in sorted(set(built)):
        target = root / rel
        try:
            st = target.stat()
            if not stat.S_ISREG(st.st_mode):
                return None
            stat_key = (rel, st.st_size, st.st_mtime_ns, st.st_ino)
            hex_digest = _digest_cache.get(stat_key) if _digest_cache is not None else None
            if hex_digest is None:
                hex_digest = _sha256_file(target)
                if _digest_cache is not None:
                    _digest_cache[stat_key] = hex_digest
        except OSError:
            return None
        digests.append([rel, hex_digest])
    return digests


_PTRC_CORE_INPUTS: tuple[str, ...] = (
    "scripts/ci/python_tests_reading_changes.py",
    "scripts/ci/focused_tests.py",
    "scripts/ci/run_python_test_lane.py",
    "scripts/ci/new_red_only.sh",
    "scripts/ci/new_red_only_base_cache.py",
    "scripts/ci/focused-tests-extra.json",
    "scripts/ci/test_execution_registry.py",
    "tests/test-execution.toml",
    "tests/test-execution.d/**",
)


_SGRC_CORE_INPUTS: tuple[str, ...] = (
    "scripts/ci/shell_guards_reading_changes.py",
    "scripts/ci/ci_process_tree.py",
    "scripts/ci/new_red_only.sh",
    "scripts/ci/new_red_only_base_cache.py",
    ".github/workflows/ci-guards.yml",
)


def _is_python_reading_changes_step(step: Step) -> bool:
    return step.name == "python-tests-reading-changes" or step.name.startswith("python-tests-reading-changes-")


def _shell_guards_reading_changes_scope(
    root: Path,
    paths: list[str] | None,
    files: list[tuple[str, str, str]],
) -> tuple[tuple[str, ...], tuple[str, ...], bool] | None:
    if paths is None:
        return None
    try:
        import shell_guards_reading_changes as sgrc
    except ImportError:
        return None
    helper = getattr(sgrc, "step_key_scope", None)
    if not callable(helper):
        return None
    try:
        return helper(root, paths, inventory=[p for p, _mode, _oid in files])
    except Exception:
        return None


def _python_reading_changes_shard_scopes(
    root: Path,
    candidates: list[Step],
    paths: list[str] | None,
    covered: list[str],
    env: Mapping[str, str],
    files: list[tuple[str, str, str]],
) -> dict[str, tuple[tuple[str, ...], tuple[str, ...], bool]]:
    if paths is None or not candidates:
        return {}
    try:
        import python_tests_reading_changes as ptrc
    except ImportError:
        return {}
    helper = getattr(ptrc, "shard_key_scopes", None)
    if not callable(helper):
        return {}
    try:
        return helper(
            root,
            [(s.name, s.run) for s in candidates],
            paths,
            covered,
            env,
            inventory=[p for p, _mode, _oid in files],
        )
    except Exception:
        return {}


def step_key(step: Step, table: Table, files: list[tuple[str, str, str]], tree: str, paths: list[str] | None,
             env: Mapping[str, str], blocks: Mapping[str, str] | None = None,
             covered: list[str] | None = None,
             built_hashes: list[list[str]] | None = None,
             shard_scope: tuple[tuple[str, ...], tuple[str, ...], bool] | None = None,
             guard_scope: tuple[tuple[str, ...], tuple[str, ...], bool] | None = None,
             _index: TrackedFilesIndex | None = None) -> str:
    """The step's input hash: what it runs, where, and every tracked file its inputs match. BLOCKS (job_blocks)
    keys pr-pipeline.yml by the step's job block instead of the file's blob id."""
    result_key = _result_key()
    pipeline = pipeline_files(files, step.job, blocks, _index=_index)
    files_json_bytes: bytes | None = None
    use_shard_scope = (
        shard_scope is not None
        and _is_python_reading_changes_step(step)
        and step.name in table.raw_inputs
    )
    use_guard_scope = (
        not use_shard_scope
        and guard_scope is not None
        and step.name == "shell-guards-reading-changes"
        and step.name in table.raw_inputs
    )
    if use_shard_scope:
        selected_tests, extra_globs, reads_changed = shard_scope
        effective_inputs = tuple(dict.fromkeys((*table.raw_inputs[step.name], *_PTRC_CORE_INPUTS, *extra_globs)))
        if _index is not None:
            files_json_bytes = _index.match_json_bytes(effective_inputs, step.ignore)
            matched: list | str = ""
        else:
            matches = input_matcher(effective_inputs)
            kept = ignore_filter(step)
            matched = [[path, mode, oid] for path, mode, oid in files if matches(path) and kept(path)]
        changed = sorted(paths) if (reads_changed and paths is not None) else None
    elif use_guard_scope:
        selected_guards, extra_globs, reads_changed = guard_scope
        effective_inputs = tuple(dict.fromkeys((*table.raw_inputs[step.name], *_SGRC_CORE_INPUTS, *extra_globs)))
        if _index is not None:
            files_json_bytes = _index.match_json_bytes(effective_inputs, step.ignore)
            matched = ""
        else:
            matches = input_matcher(effective_inputs)
            kept = ignore_filter(step)
            matched = [[path, mode, oid] for path, mode, oid in files if matches(path) and kept(path)]
        changed = sorted(paths) if (reads_changed and paths is not None) else None
    elif step.inputs:
        effective_inputs = step.inputs
        if _index is not None:
            files_json_bytes = _index.match_json_bytes(step.inputs, step.ignore)
            matched = ""
            if paths is None:
                changed = None
            else:
                matches = input_matcher(step.inputs)
                kept = ignore_filter(step) if step.ignore else None
                changed = sorted(p for p in paths if matches(p) and (kept is None or kept(p)))
        else:
            matches = input_matcher(step.inputs)
            kept = ignore_filter(step)
            matched = [[path, mode, oid] for path, mode, oid in files if matches(path) and kept(path)]
            changed = None if paths is None else sorted(p for p in paths if matches(p) and kept(p))
    else:
        effective_inputs = step.inputs
        matched = tree
        changed = None if paths is None else sorted(paths)
    step_doc = {f: getattr(step, f) for f in Step.__dataclass_fields__ if f not in UNKEYED_FIELDS}
    if use_shard_scope or use_guard_scope:
        step_doc["inputs"] = effective_inputs
    doc = {
        "v": STEP_KEY_VERSION,
        "step": step_doc,
        "setup": table.setup.get(step.job, ""),
        "tools": {t: table.tools[t] for t in sorted(step.needs)},
        "pipeline": pipeline,
        "machine": {v: env.get(v, "") for v in MACHINE_VARS},
        "files": matched,
        "changed": changed,
    }
    if use_shard_scope:
        doc["shard_scope"] = {"v": 1, "selected_tests": list(selected_tests)}
    elif use_guard_scope:
        doc["guard_scope"] = {"v": 1, "selected_guards": list(selected_guards)}
    elif covered and step.name.startswith("python-tests-reading-changes"):
        doc["covered"] = covered
    if built_hashes:
        doc["built_inputs"] = built_hashes
    if files_json_bytes is not None:
        return _digest_with_files_json(doc, files_json_bytes)
    return result_key.digest(doc)


def hash_doc(doc: dict) -> str:
    """The one key encoding (scripts/ci/result_key.py digest) for the shadow keys too."""
    return _result_key().digest(doc)


def diff_base_states(root: Path, base: str, paths: list[str]) -> dict[str, str] | None:
    """`mode oid` of each of PATHS at BASE (absent: not in the map); None when git cannot say."""
    if not paths:
        return {}
    try:
        out = run_bounded(["git", "ls-tree", "-z", "--full-tree", base, "--", *paths], cwd=root,
                             capture_output=True, timeout=60, check=True).stdout.decode("utf-8", "surrogateescape")
    except (OSError, subprocess.SubprocessError):
        return None
    states = {}
    for entry in out.split("\0"):
        if entry:
            meta, _, path = entry.partition("\t")
            mode, _kind, oid = meta.split(" ", 2)
            states[path] = f"{mode} {oid}"
    return states


def shadow_keys(step: Step, table: Table, files: list[tuple[str, str, str]], tree: str, paths: list[str] | None,
                env: Mapping[str, str], blocks: Mapping[str, str] | None,
                base_states: Mapping[str, str] | None,
                *, skip_nodiff: bool = False, skip_clean: bool = False,
                _index: TrackedFilesIndex | None = None) -> dict[str, str]:
    """The step's shadow keys (the module's "Shadow keys"): `nodiff` and `diff`, each only where it applies; a kind
    whose key cannot be had is absent. BASE_STATES: `mode oid` at the diff's base of the changed paths."""
    real = dict(env)
    out: dict[str, str] = {}
    if not step.reads_diff:
        if not skip_nodiff:
            # The real key's document with no changed list: steps keyed on an unknown diff (None) already have none.
            out["nodiff"] = hash_doc(
                {"shadow": "nodiff", "of": step_key(step, table, files, tree, None, real, blocks, _index=_index)}
            )
    elif step.key != "diff" and _clean_head_tree_candidate(step):
        if not skip_clean:
            # A new_red_only.sh step whose head passes cleanly (not excused by HEAD^1) is a function of the head tree
            # alone; measure its diff-free hit rate and wrong_pass under `@shadow-clean` before promoting to reads_diff=false.
            out["clean"] = hash_doc(
                {"shadow": "clean", "of": step_key(step, table, files, tree, None, real, blocks, _index=_index)}
            )
    if step.key == "diff" and paths is not None and base_states is not None:
        matches = input_matcher(step.inputs) if step.inputs else None
        changed = sorted(p for p in paths if matches is None or matches(p))
        if _index is not None:
            diff = [[p, base_states.get(p, ""), _index.head_state(p)] for p in changed]
        else:
            changed_set = set(changed)
            head = {path: f"{mode} {oid}" for path, mode, oid in files if path in changed_set}
            diff = [[p, base_states.get(p, ""), head.get(p, "")] for p in changed]
        # A path the diff names that is the same at both ends: the base is not the diff's, so the key would lie.
        if all(b != h for _p, b, h in diff):
            own = step.key_inputs or tuple(g for g in step.inputs if "**" not in g)
            if not own:
                own_files: list[list[str]] = []
            elif _index is not None:
                own_files = _index.match(own)
            else:
                keep = input_matcher(own)
                own_files = [[p, m, o] for p, m, o in files if keep(p)]
            doc = {"shadow": "diff", "v": STEP_KEY_VERSION,
                   "step": {f: getattr(step, f) for f in Step.__dataclass_fields__ if f not in ("title", "about")},
                   "setup": table.setup.get(step.job, ""),
                   "tools": {t: table.tools[t] for t in sorted(step.needs)},
                   "pipeline": pipeline_files(files, step.job, blocks, _index=_index),
                   "machine": {v: env.get(v, "") for v in MACHINE_VARS},
                   "own": own_files,
                   "diff": diff}
            out["diff"] = hash_doc(doc)
    return out


PRISM_AC_SCOPE_RE = re.compile(r"^[a-z0-9][a-z0-9._-]{0,63}$")
PRISM_AC_HEX64_RE = re.compile(r"^[0-9a-f]{64}$")
PRISM_AC_MAX_BYTES = 64 * 1024
PRISM_AC_HAS_BATCH = 1000
PRISM_AC_TTL_S = 14 * 24 * 3600
PRISM_DAEMON_HAS_BATCH = 256
PRISM_DAEMON_TIMEOUT_S = 0.25


_STDLIB_URLOPEN = urllib.request.urlopen


class _MockAwareHttpPool:
    """Thin wrapper around deadline_http.ConnectionPool that honors patched urllib.request.urlopen in tests."""

    __slots__ = ("_pool",)

    def __init__(self, pool) -> None:
        self._pool = pool

    def request(self, req, seconds: float = 30.0, *, follow_redirects: bool = True,
                max_bytes: int | None = None, raise_errors: bool = False):
        opener = urllib.request.urlopen
        if opener is not _STDLIB_URLOPEN:
            try:
                with opener(req, timeout=seconds) as resp:
                    raw = resp.read(max_bytes + 1) if max_bytes is not None else resp.read()
                    if max_bytes is not None and len(raw) > max_bytes:
                        raise ValueError(f"response over {max_bytes} bytes")
                    return getattr(resp, "status", 200), raw, getattr(resp, "headers", {})
            except urllib.error.HTTPError as err:
                if raise_errors:
                    raise
                raw = err.read(max_bytes) if getattr(err, "fp", None) is not None else b""
                return err.code, raw, getattr(err, "headers", {})
        return self._pool.request(
            req,
            seconds=seconds,
            follow_redirects=follow_redirects,
            max_bytes=max_bytes,
            raise_errors=raise_errors,
        )

    def close(self) -> None:
        close = getattr(self._pool, "close", None)
        if close is not None:
            close()

    def __getattr__(self, name: str):
        return getattr(self._pool, name)


def _make_http_pool(max_per_host: int = 16):
    """Return a keep-alive deadline_http.ConnectionPool, falling back to deadline_http on older overlays."""
    http = _deadline_http()
    pool_cls = getattr(http, "ConnectionPool", None)
    pool = pool_cls(max_per_host=max_per_host) if pool_cls is not None else http
    return _MockAwareHttpPool(pool)


def _decode_chunked_bytes(data: bytes, max_bytes: int) -> bytes | None:
    out = bytearray()
    pos = 0
    n = len(data)
    while True:
        crlf = data.find(b"\r\n", pos)
        if crlf == -1:
            return None
        size_line = data[pos:crlf].split(b";", 1)[0].strip()
        try:
            chunk_len = int(size_line, 16)
        except ValueError:
            return None
        if chunk_len < 0:
            return None
        pos = crlf + 2
        if chunk_len == 0:
            return bytes(out)
        if len(out) + chunk_len > max_bytes or pos + chunk_len + 2 > n:
            return None
        out.extend(data[pos : pos + chunk_len])
        pos += chunk_len
        if data[pos : pos + 2] != b"\r\n":
            return None
        pos += 2


def _prismd_uds_request(
    sock_path: str,
    method: str,
    path: str,
    *,
    body: bytes | None = None,
    headers: Mapping[str, str] | None = None,
    timeout: float = PRISM_DAEMON_TIMEOUT_S,
    max_bytes: int = PRISM_AC_MAX_BYTES,
) -> tuple[int, bytes] | None:
    """Bounded HTTP/1.1 call over AF_UNIX to local prismd L1 Action Cache (fail-open -> None)."""
    deadline = time.monotonic() + max(0.01, timeout)
    req_lines = [f"{method} {path} HTTP/1.1", "Host: localhost", "Connection: close"]
    if headers:
        for k, v in headers.items():
            req_lines.append(f"{k}: {v}")
    payload = body if body is not None else b""
    if body is not None:
        req_lines.append(f"Content-Length: {len(payload)}")
    raw_req = ("\r\n".join(req_lines) + "\r\n\r\n").encode("ascii") + payload
    max_resp = max_bytes + 8192

    sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    try:
        left = deadline - time.monotonic()
        if left <= 0:
            return None
        sock.settimeout(left)
        sock.connect(sock_path)
        view = memoryview(raw_req)
        sent = 0
        while sent < len(raw_req):
            left = deadline - time.monotonic()
            if left <= 0:
                return None
            sock.settimeout(left)
            n = sock.send(view[sent:])
            if n <= 0:
                return None
            sent += n
        chunks: list[bytes] = []
        total = 0
        while total <= max_resp:
            left = deadline - time.monotonic()
            if left <= 0:
                return None
            sock.settimeout(left)
            chunk = sock.recv(8192)
            if not chunk:
                break
            chunks.append(chunk)
            total += len(chunk)
        if total > max_resp:
            return None
    except (OSError, TimeoutError):
        return None
    finally:
        try:
            sock.close()
        except OSError:
            pass

    raw_resp = b"".join(chunks)
    head, sep, rest = raw_resp.partition(b"\r\n\r\n")
    if not sep:
        return None
    header_lines = head.split(b"\r\n")
    if not header_lines:
        return None
    parts = header_lines[0].decode("latin1", "replace").split(" ", 2)
    if len(parts) < 2 or not parts[1].isdigit():
        return None
    status = int(parts[1])
    resp_headers: dict[str, str] = {}
    for hline in header_lines[1:]:
        if b":" in hline:
            k, v = hline.split(b":", 1)
            resp_headers[k.decode("latin1", "replace").strip().lower()] = v.decode("latin1", "replace").strip()
    if resp_headers.get("transfer-encoding", "").lower() == "chunked":
        decoded = _decode_chunked_bytes(rest, max_bytes)
        return (status, decoded) if decoded is not None else None
    if "content-length" in resp_headers:
        try:
            clen = int(resp_headers["content-length"])
        except ValueError:
            return None
        if clen < 0 or clen > max_bytes or len(rest) < clen:
            return None
        return status, rest[:clen]
    if len(rest) > max_bytes:
        return None
    return status, rest


def prism_ac_scope(step_name: str, tenant: str = "") -> str:
    """Map STEP_NAME (and optional TENANT prefix) into prism-blobs AC_SCOPE (`^[a-z0-9][a-z0-9._-]{0,63}$`)."""
    raw = re.sub(r"[^a-z0-9._-]+", "-", (step_name or "").strip().lower()).strip("._-")
    if not raw:
        raw = "step"
    if not raw[0].isalnum():
        raw = "s-" + raw
    base = f"step.{raw}"
    t_clean = (tenant or "").strip().lower()
    if t_clean.startswith("x/"):
        t_clean = t_clean[2:]
    t_clean = re.sub(r"[^a-z0-9_-]+", "-", t_clean).strip("_-")
    full = f"x.{t_clean}.{base}" if t_clean else base
    if len(full) <= 64 and PRISM_AC_SCOPE_RE.match(full):
        return full
    digest = hashlib.sha256(full.encode("utf-8")).hexdigest()[:8]
    prefix = full[:55].rstrip("._-")
    if not prefix or not prefix[0].isalnum():
        prefix = "s"
    return f"{prefix}-{digest}"[:64]


def _read_token_file(path_str: str) -> str:
    if not path_str:
        return ""
    try:
        return Path(path_str).read_text(encoding="utf-8").strip()
    except OSError:
        return ""


class PrismActionCache:
    """Plain-HTTPS (443) Buck2 action-cache client for workers/prism-blobs (`/ac/<scope>/<digest64>` + `POST /ac/has`).

    Designed for Cloud VMs and external tenants without Tailscale, SSH, or controller connectivity:
    - Uses Bearer auth (`PRISM_TOKEN` for read-write, `PRISM_READ_TOKEN` for read-only, `TENANT_TOKENS` for isolated
      `x/<tenant>/ac/` namespaces) over `deadline_http.request` (no bare urlopen).
    - Supports batch `POST /ac/has` pre-filtering so multi-step jobs avoid wasted 404 GETs.
    - Gracefully ignores HTTP 403 on PUT/DELETE (latching read-only without failing the job).
    - Evicts stale cached entries via `DELETE /ac/<scope>/<digest64>` on audited failures (fail-closed).
    """

    def __init__(
        self,
        url: str = "",
        token: str = "",
        *,
        write: bool = True,
        read_only: bool = False,
        tenant: str = "",
        meta: dict[str, str] | None = None,
        timeout: float = 4.0,
        write_headers: dict[str, str] | None = None,
        daemon_socket: str | None = None,
        daemon_timeout: float = PRISM_DAEMON_TIMEOUT_S,
    ) -> None:
        self.url = (url or "").rstrip("/")
        self.token = token
        self.write = bool(write) and not bool(read_only)
        self.read_only = bool(read_only) or not bool(write)
        self.tenant = tenant.strip()
        self.meta = dict(meta or {})
        self.timeout = timeout
        self.write_headers = dict(write_headers or {})
        self.daemon_socket = (daemon_socket or "").strip() or None
        self.daemon_timeout = daemon_timeout
        self.error = ""
        self.down = False
        self.write_down = False
        self.stored = 0
        # Standalone PrismActionCache does not pollute R2 /ac/ with @shadow-* keys.
        self.shadow = False
        self.nodiff_reuse = os.environ.get("CI_STEP_NODIFF_REUSE", "1").lower() not in ("off", "0", "false")
        self.clean_reuse = os.environ.get("CI_STEP_CLEAN_REUSE", "1").lower() not in ("off", "0", "false")
        self._state_lock = threading.Lock()
        self._pool = _make_http_pool(max_per_host=16)

    @classmethod
    def from_env(
        cls,
        env: Mapping[str, str],
        *,
        meta: dict[str, str] | None = None,
        write_allowed: bool = True,
        auto_discover_daemon: bool = True,
    ) -> "PrismActionCache | None":
        url = (env.get("CI_PRISM_AC_URL") or env.get("CMUX_PRISM_AC_URL") or "").strip()
        daemon_socket = _resolve_prismd_socket(env, auto_discover=auto_discover_daemon)
        if not url and not daemon_socket:
            return None
        ro_raw = (env.get("CI_PRISM_AC_READ_ONLY") or env.get("CMUX_PRISM_AC_READ_ONLY") or "").strip().lower()
        tenant = (env.get("CI_PRISM_AC_TENANT") or env.get("CMUX_PRISM_AC_TENANT") or "").strip()
        if not url:
            read_only = ro_raw in ("1", "true", "on", "yes") or not write_allowed
            return cls(
                "",
                "",
                write=not read_only,
                read_only=read_only,
                tenant=tenant,
                meta=meta,
                daemon_socket=daemon_socket,
            )
        token = ""
        inferred_ro = False
        for key_file in ("CI_PRISM_AC_TOKEN_FILE", "CMUX_PRISM_AC_TOKEN_FILE"):
            tok = _read_token_file((env.get(key_file) or "").strip())
            if tok:
                token = tok
                break
        if not token:
            for var, ro in (
                ("CI_PRISM_AC_TOKEN", False),
                ("CMUX_PRISM_AC_TOKEN", False),
                ("PRISM_TOKEN", False),
                ("PRISM_READ_TOKEN", True),
            ):
                val = (env.get(var) or "").strip()
                if val:
                    token = val
                    inferred_ro = ro
                    break
        if ro_raw in ("1", "true", "on", "yes"):
            read_only = True
        elif ro_raw in ("0", "false", "off", "no"):
            read_only = False
        else:
            read_only = inferred_ro
        if not write_allowed:
            read_only = True
        guest_class = (env.get("CI_PRISM_AC_GUEST_CLASS") or env.get("CMUX_PRISM_AC_GUEST_CLASS") or "").strip()
        w_tok = ""
        for kf in ("CI_PRISM_AC_WRITE_TOKEN_FILE", "CMUX_PRISM_AC_WRITE_TOKEN_FILE"):
            w_tok = _read_token_file((env.get(kf) or "").strip())
            if w_tok:
                break
        if not w_tok:
            w_tok = (env.get("CI_PRISM_AC_WRITE_TOKEN") or env.get("CMUX_PRISM_AC_WRITE_TOKEN") or "").strip()
        write_headers = (
            {"X-Prism-Guest-Class": guest_class, "X-Prism-Write-Token": w_tok}
            if guest_class and w_tok
            else {}
        )
        return cls(
            url,
            token,
            write=not read_only,
            read_only=read_only,
            tenant=tenant,
            meta=meta,
            write_headers=write_headers,
            daemon_socket=daemon_socket,
        )

    def _failed(self, what: str, err: object) -> None:
        with self._state_lock:
            if not self.error:
                self.error = f"{what} failed: {str(err)[:160]}"

    def _headers(self, extra: Mapping[str, str] | None = None) -> dict[str, str]:
        hdrs = {"User-Agent": USER_AGENT}
        if self.token:
            hdrs["Authorization"] = f"Bearer {self.token}"
        if extra:
            hdrs.update(extra)
        return hdrs

    def _call_timeout(self, attempt: int) -> float:
        return self.timeout if attempt == 0 else max(self.timeout * 3, RETRY_TIMEOUT)

    def _request(
        self,
        method: str,
        path: str,
        *,
        body: bytes | None = None,
        extra_headers: Mapping[str, str] | None = None,
        max_bytes: int | None = None,
        is_write: bool = False,
    ) -> tuple[int | None, bytes]:
        if not self.url or (is_write and self.write_down) or (not is_write and self.down):
            return None, b""
        hdrs = self._headers(extra_headers)
        url = f"{self.url}{path}"
        for attempt in range(RETRY_CALLS):
            if (is_write and self.write_down) or (not is_write and self.down):
                return None, b""
            req = urllib.request.Request(url, data=body, headers=hdrs, method=method)
            try:
                status, data, _resp_headers = self._pool.request(
                    req,
                    seconds=self._call_timeout(attempt),
                    follow_redirects=False,
                    max_bytes=max_bytes,
                    raise_errors=False,
                )
            except (OSError, ValueError) as err:
                if isinstance(err, OSError) and attempt + 1 < RETRY_CALLS:
                    continue
                self._failed(f"prism-ac {method.lower()}", err)
                if isinstance(err, OSError):
                    if is_write:
                        self.write_down = True
                    else:
                        self.down = True
                return None, b""
            if status in RETRY_STATUS and attempt + 1 < RETRY_CALLS:
                continue
            return status, data
        return None, b""

    def has_many(self, items: list[tuple[str, str]]) -> set[tuple[str, str]]:
        """Batch-probe `POST /ac/has` for (key, step) pairs; returns the subset present in R2."""
        if not self.url or self.down or not items:
            return set()
        line_to_pairs: dict[str, list[tuple[str, str]]] = {}
        lines: list[str] = []
        for key, step in items:
            if "@shadow-" in step or not PRISM_AC_HEX64_RE.match(key):
                continue
            scope = prism_ac_scope(step, tenant=self.tenant)
            line = f"{scope}/{key}"
            if line not in line_to_pairs:
                line_to_pairs[line] = []
                lines.append(line)
            line_to_pairs[line].append((key, step))
        if not lines:
            return set()
        found: set[tuple[str, str]] = set()
        for start in range(0, len(lines), PRISM_AC_HAS_BATCH):
            chunk = lines[start : start + PRISM_AC_HAS_BATCH]
            body = ("\n".join(chunk) + "\n").encode("utf-8")
            status, raw = self._request(
                "POST",
                "/ac/has",
                body=body,
                extra_headers={"Content-Type": "text/plain; charset=utf-8"},
                max_bytes=256 << 10,
                is_write=False,
            )
            if status != 200:
                if status is not None and status != 404:
                    self._failed("prism-ac has", f"HTTP {status}")
                continue
            for resp_line in raw.decode("utf-8", errors="replace").splitlines():
                entry = resp_line.strip()
                if entry in line_to_pairs:
                    for pair in line_to_pairs[entry]:
                        found.add(pair)
        return found

    def _live_daemon_socket(self) -> str | None:
        sock = self.daemon_socket
        if not sock:
            return None
        try:
            st = os.stat(sock)
        except OSError:
            return None
        return sock if stat.S_ISSOCK(st.st_mode) else None

    def _validate_doc(self, raw: bytes, key: str, step: str) -> dict | None:
        try:
            doc = json.loads(raw.decode("utf-8"))
        except (UnicodeDecodeError, ValueError):
            return None
        if not isinstance(doc, dict) or doc.get("key") != key or doc.get("step") != step or doc.get("outcome") != "pass":
            return None
        recorded_at = doc.get("recorded_at")
        if recorded_at is not None:
            try:
                if time.time() - float(recorded_at) > PRISM_AC_TTL_S:
                    return None
            except (TypeError, ValueError):
                return None
        return doc

    def _daemon_has_many(self, sock: str, items: list[tuple[str, str]]) -> set[tuple[str, str]]:
        key_to_pairs: dict[str, list[tuple[str, str]]] = {}
        keys_list: list[str] = []
        for key, step in items:
            if "@shadow-" in step or not PRISM_AC_HEX64_RE.match(key):
                continue
            scope = prism_ac_scope(step, tenant=self.tenant)
            entry = f"{scope}/{key}"
            if entry not in key_to_pairs:
                key_to_pairs[entry] = []
                keys_list.append(entry)
            key_to_pairs[entry].append((key, step))
        if not keys_list:
            return set()
        found: set[tuple[str, str]] = set()
        for start in range(0, len(keys_list), PRISM_DAEMON_HAS_BATCH):
            chunk = keys_list[start : start + PRISM_DAEMON_HAS_BATCH]
            body = json.dumps({"keys": chunk}, separators=(",", ":")).encode("utf-8")
            resp = _prismd_uds_request(
                sock,
                "POST",
                "/v1/ac/has",
                body=body,
                headers={"Content-Type": "application/json"},
                timeout=self.daemon_timeout,
                max_bytes=256 << 10,
            )
            if resp is None or resp[0] != 200:
                return set()
            try:
                parsed = json.loads(resp[1].decode("utf-8"))
            except (UnicodeDecodeError, ValueError):
                return set()
            present = parsed.get("present") if isinstance(parsed, dict) else None
            if not isinstance(present, list):
                return set()
            for entry in present:
                if isinstance(entry, str) and entry in key_to_pairs:
                    for pair in key_to_pairs[entry]:
                        found.add(pair)
        return found

    def _daemon_get(self, sock: str, key: str, step: str) -> dict | None:
        if "@shadow-" in step or not PRISM_AC_HEX64_RE.match(key):
            return None
        scope = prism_ac_scope(step, tenant=self.tenant)
        resp = _prismd_uds_request(
            sock,
            "GET",
            f"/v1/ac/{scope}/{key}",
            timeout=self.daemon_timeout,
            max_bytes=PRISM_AC_MAX_BYTES,
        )
        if resp is None or resp[0] != 200:
            return None
        return self._validate_doc(resp[1], key, step)

    def _daemon_put(self, sock: str, key: str, step: str, body: bytes) -> bool:
        if "@shadow-" in step or not PRISM_AC_HEX64_RE.match(key):
            return False
        if not body or len(body) > PRISM_AC_MAX_BYTES:
            return False
        scope = prism_ac_scope(step, tenant=self.tenant)
        resp = _prismd_uds_request(
            sock,
            "PUT",
            f"/v1/ac/{scope}/{key}",
            body=body,
            headers={
                "Content-Type": "application/json",
                "X-Prism-TTL-Seconds": str(PRISM_AC_TTL_S),
            },
            timeout=self.daemon_timeout,
            max_bytes=8192,
        )
        return resp is not None and resp[0] in (200, 201, 204)

    def _daemon_delete(self, sock: str, key: str, step: str) -> None:
        if "@shadow-" in step or not PRISM_AC_HEX64_RE.match(key):
            return
        scope = prism_ac_scope(step, tenant=self.tenant)
        _prismd_uds_request(
            sock,
            "DELETE",
            f"/v1/ac/{scope}/{key}",
            timeout=self.daemon_timeout,
            max_bytes=8192,
        )

    def _remote_lookup(self, key: str, step: str, *, backfill_sock: str | None = None) -> dict | None:
        if not self.url or self.down or "@shadow-" in step or not PRISM_AC_HEX64_RE.match(key):
            return None
        scope = prism_ac_scope(step, tenant=self.tenant)
        status, raw = self._request(
            "GET",
            f"/ac/{scope}/{key}",
            extra_headers={"Accept": "application/json"},
            max_bytes=PRISM_AC_MAX_BYTES,
            is_write=False,
        )
        if status == 404 or status is None:
            return None
        if status != 200:
            self._failed("prism-ac lookup", f"HTTP {status}")
            return None
        doc = self._validate_doc(raw, key, step)
        if doc is not None and backfill_sock:
            self._daemon_put(backfill_sock, key, step, raw)
        return doc

    def lookup(self, key: str, step: str, audit: bool = False) -> dict | None:
        if "@shadow-" in step or not PRISM_AC_HEX64_RE.match(key):
            return None
        sock = self._live_daemon_socket()
        if sock:
            local_hit = self._daemon_get(sock, key, step)
            if local_hit is not None:
                return local_hit
        return self._remote_lookup(key, step, backfill_sock=sock)

    def lookup_many(self, items: list[tuple[str, str, bool]]) -> dict[str, dict | None]:
        """Pre-probe local prismd AF_UNIX L1 (`/v1/ac/has`), then batch-probe remote `/ac/has` for misses."""
        results: dict[str, dict | None] = {name: None for name, _key, _audit in items}
        if not items:
            return results
        unique: list[tuple[str, str, bool]] = []
        seen_pairs: set[tuple[str, str]] = set()
        for name, key, is_audit in items:
            if (name, key) not in seen_pairs:
                seen_pairs.add((name, key))
                unique.append((name, key, is_audit))

        sock = self._live_daemon_socket()
        if sock:
            local_present = self._daemon_has_many(sock, [(key, name) for name, key, _audit in unique])
            for name, key, _audit in unique:
                if (key, name) in local_present:
                    hit = self._daemon_get(sock, key, name)
                    if hit is not None:
                        results[name] = hit

        missed = [(name, key, is_audit) for name, key, is_audit in unique if results.get(name) is None]
        if not self.url or self.down or not missed:
            return results
        present = self.has_many([(key, name) for name, key, _audit in missed])
        to_fetch = [(name, key, is_audit) for name, key, is_audit in missed if (key, name) in present]
        if not to_fetch:
            return results
        if len(to_fetch) == 1:
            name, key, _audit = to_fetch[0]
            results[name] = self._remote_lookup(key, name, backfill_sock=sock)
            return results
        with ThreadPoolExecutor(max_workers=min(16, len(to_fetch))) as pool:
            fetched = list(pool.map(lambda it: self._remote_lookup(it[1], it[0], backfill_sock=sock), to_fetch))
        for (name, _key, _audit), hit in zip(to_fetch, fetched):
            results[name] = hit
        return results

    def prefetch(self, items: list[tuple[str, str, bool]]) -> dict[str, dict | None]:
        return self.lookup_many(items)

    def post(self, key: str, step: str, outcome: str, seconds: float, audit: bool = False) -> None:
        if "@shadow-" in step or not self.write or self.read_only or self.write_down:
            return
        if not PRISM_AC_HEX64_RE.match(key):
            return
        scope = prism_ac_scope(step, tenant=self.tenant)
        sock = self._live_daemon_socket()
        if outcome == "fail":
            # Fail-closed eviction on audited mismatch (local L1 + remote L2).
            if sock:
                self._daemon_delete(sock, key, step)
            if not self.url:
                return
            status, _ = self._request(
                "DELETE",
                f"/ac/{scope}/{key}",
                extra_headers=self.write_headers,
                is_write=True,
            )
            if status == 403:
                with self._state_lock:
                    self.read_only = True
                    self.write = False
            elif status is not None and status not in (200, 204, 404):
                self._failed("prism-ac evict", f"HTTP {status}")
            return
        if outcome != "pass":
            return
        now_ts = time.time()
        payload = {
            "v": 1,
            "key": key,
            "step": step,
            "outcome": "pass",
            "seconds": round(seconds, 1),
            "recorded_at": now_ts,
            "at": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(now_ts)),
            **self.meta,
        }
        body = json.dumps(payload, sort_keys=True, separators=(",", ":")).encode("utf-8")
        if not body or len(body) > PRISM_AC_MAX_BYTES:
            return
        l1_ok = self._daemon_put(sock, key, step, body) if sock else False
        if not self.url:
            if l1_ok:
                with self._state_lock:
                    self.stored += 1
            return
        extra = {"Content-Type": "application/json", **self.write_headers}
        status, _ = self._request(
            "PUT",
            f"/ac/{scope}/{key}",
            body=body,
            extra_headers=extra,
            is_write=True,
        )
        if status == 403:
            # Read-only Cloud VM token or untrusted writer: degrade gracefully without erroring.
            with self._state_lock:
                self.read_only = True
                self.write = False
            return
        if status is not None and 200 <= status < 300:
            with self._state_lock:
                self.stored += 1
        elif status is not None:
            self._failed("prism-ac write", f"HTTP {status}")


def _normalize_step_results_url(url: str, oidc: tuple[str, str] | None) -> str:
    """Append the step-results route once even when CI_STEP_RESULTS_URL already carries the endpoint suffix.

    Owned build-fleet workers inject CI_STEP_RESULTS_URL=<controller>/v1/ci/step-results (step_results_env.go),
    while older callers pass the controller base URL. Without stripping an existing suffix, owned land-gates
    steps requested /v1/ci/step-results/v1/ci/step-results (HTTP 404 -> silent 0% hit rate).
    """
    base = url.rstrip("/")
    for suffix in ("/v1/ci/step-results", "/github/step-results"):
        if base.endswith(suffix):
            base = base[:-len(suffix)]
            break
    return base + ("/github/step-results" if oidc else "/v1/ci/step-results")


class StepResults:
    """The fleet controller's step-result store. Every error is a miss and a write that did not happen."""

    def __init__(self, url: str, write: bool, meta: dict[str, str], timeout: float = 4.0,
                 oidc: tuple[str, str] | None = None, prism_ac: PrismActionCache | None = None,
                 batch: bool | None = None) -> None:
        # With oidc (the job's ACTIONS_ID_TOKEN_REQUEST_URL and _TOKEN) the store is the controller's public route,
        # which takes a GitHub Actions OIDC token: the Linux runner pool is off the tailnet, so the tailnet route
        # timed out there and nothing was ever stored (2026-11-25).
        self.oidc = oidc
        self.url = _normalize_step_results_url(url, oidc)
        self.write = write
        self.meta = meta
        self.timeout = timeout
        self.error = ""  # the first failed call, for the job's summary line: a silent miss hides a refusal
        # An unreachable store costs one retried call per phase, not one per step and write. Reads and writes are
        # apart: a lookup that timed out at the job's start (the public route's 530s and read timeouts, 2026-12-01
        # 01:30Z, 03:07Z) left the store `down` for the whole job, so its writes an hour later never ran, the passes
        # of a 98-minute post-merge linux leg were never stored, and the next batch reused 0 of 116 steps again.
        self.down = False  # lookups
        self.write_down = False  # writes
        self.stored = 0  # writes the store took
        # Shadow keys (the module's "Shadow keys"): looked up and stored beside the real key, never a skip.
        self.shadow = os.environ.get("CI_STEP_SHADOW", "").lower() not in ("off", "0", "false")
        # Proven nodiff real-key promotion: steps with `reads_diff = false` key directly on the diff-free tree key
        # (paths=None) so passes reuse across any change list on the same matched input tree. Off: CI_STEP_NODIFF_REUSE=off.
        self.nodiff_reuse = os.environ.get("CI_STEP_NODIFF_REUSE", "1").lower() not in ("off", "0", "false")
        # Clean-head-pass tree-key reuse for pure-tree new_red_only.sh steps: when head passes cleanly
        # (CI_NEW_RED_ONLY_EXCUSED_FILE empty), the verdict depends only on the head tree; base-excused passes
        # are never stored and audited base-excused runs evict any stale pass. Off: CI_STEP_CLEAN_REUSE=off.
        self.clean_reuse = os.environ.get("CI_STEP_CLEAN_REUSE", "1").lower() not in ("off", "0", "false")
        self._oidc_lock = threading.Lock()
        self._oidc_tokens: dict[str, tuple[str, float]] = {}
        self._state_lock = threading.Lock()
        self.prism_ac = prism_ac
        self._pool = _make_http_pool(max_per_host=16)
        self._batch_supported = (
            bool(batch)
            if batch is not None
            else os.environ.get("CI_STEP_RESULTS_BATCH", "").lower() in ("1", "true", "on")
        )

    def failed(self, what: str, err: Exception) -> None:
        with self._state_lock:
            if not self.error:
                code = getattr(err, "code", None)
                reason = getattr(err, "reason", None) or err
                self.error = f"{what} {'HTTP ' + str(code) if code else 'failed'}: {str(reason)[:160]}"

    def _invalidate_oidc(self, phase: str, token: str | None = None) -> None:
        with self._oidc_lock:
            current = self._oidc_tokens.get(phase)
            if current is not None and (token is None or current[0] == token):
                self._oidc_tokens.pop(phase, None)

    def headers(self, phase: str = "default") -> dict[str, str]:
        """Reuse a minted OIDC token per phase ("lookup" vs "write") for OIDC_TOKEN_TTL seconds.

        Keeping lookup and write phases separate ensures end-of-job writes get a fresh token while
        reusing one mint across all calls in a phase.

        Always a named User-Agent: Cloudflare in front of gh-events.cmux.com refuses Python's default
        one ("Python-urllib/3.x") with 403, error code 1010, before the controller sees the request."""
        if not self.oidc:
            return {"User-Agent": USER_AGENT}
        with self._oidc_lock:
            now = time.monotonic()
            cached = self._oidc_tokens.get(phase)
            if cached and cached[0] and now < cached[1]:
                return {"Authorization": f"Bearer {cached[0]}", "User-Agent": USER_AGENT}
            url, bearer = self.oidc
            sep = "&" if "?" in url else "?"
            req = urllib.request.Request(f"{url}{sep}audience={OIDC_AUDIENCE}", headers={"Authorization": f"bearer {bearer}"})
            # user-agent: GitHub's OIDC token URL, no CDN of ours
            _status, raw, _resp_headers = self._pool.request(
                req,
                seconds=self.timeout,
                follow_redirects=False,
                max_bytes=64 << 10,
                raise_errors=True,
            )
            token = json.loads(raw).get("value") or ""
            if not token:
                raise ValueError("the OIDC token request returned no token")
            self._oidc_tokens[phase] = (token, time.monotonic() + OIDC_TOKEN_TTL)
            return {"Authorization": f"Bearer {token}", "User-Agent": USER_AGENT}

    @classmethod
    def from_env(cls, env: dict[str, str]) -> "StepResults | PrismActionCache | None":
        switch = env.get("CI_STEP_RESULTS", "").lower()
        if switch in ("off", "0", "false"):
            return None
        if env.get("GITHUB_ACTIONS") != "true":
            meta = {"repo": env.get("CI_STEP_RESULTS_REPO", ""), "sha": env.get("CI_STEP_RESULTS_SHA", ""),
                    "run_url": env.get("CI_STEP_RESULTS_RUN_URL", ""),
                    "runner": env.get("CI_STEP_RESULTS_RUNNER", "") or os.uname().nodename}
            write = env.get("CI_STEP_RESULTS_WRITE", "1").lower() not in ("off", "0", "false")
            auto_discover = switch in ("on", "1", "true") or bool(
                (env.get("CI_PRISM_AC_URL") or env.get("CMUX_PRISM_AC_URL") or "").strip()
            )
            prism_ac = PrismActionCache.from_env(
                env,
                meta=meta,
                write_allowed=write,
                auto_discover_daemon=auto_discover,
            )
            # Off Actions: Cloud VMs with CI_PRISM_AC_URL / CMUX_PRISM_AC_URL (or local runs with an
            # explicit PRISM_DAEMON_SOCKET / CMUX_PRISMD_SOCKET) use standalone PrismActionCache; fleet
            # pool jobs with CI_STEP_RESULTS=on attach local prismd L1 beside the controller.
            if switch not in ("on", "1", "true"):
                return prism_ac
            batch = env.get("CI_STEP_RESULTS_BATCH", "1").lower() not in ("0", "false", "off")
            return cls(env.get("CI_STEP_RESULTS_URL") or CONTROLLER, write, meta, prism_ac=prism_ac, batch=batch)
        write = True
        if env.get("GITHUB_EVENT_NAME", "").startswith("pull_request"):
            try:
                event = json.loads(Path(env.get("GITHUB_EVENT_PATH", "")).read_text(encoding="utf-8"))
                head_repo = event["pull_request"]["head"]["repo"]["full_name"]
            except (OSError, ValueError, KeyError, TypeError):
                head_repo = ""
            write = head_repo == env.get("GITHUB_REPOSITORY")  # a fork's pull request reads, never writes
        server = env.get("GITHUB_SERVER_URL", "https://github.com")
        run_url = f"{server}/{env.get('GITHUB_REPOSITORY', '')}/actions/runs/{env.get('GITHUB_RUN_ID', '')}"
        if env.get("GITHUB_RUN_ATTEMPT"):
            run_url += f"/attempts/{env['GITHUB_RUN_ATTEMPT']}"
        meta = {"repo": env.get("GITHUB_REPOSITORY", ""), "sha": env.get("GITHUB_SHA", ""), "run_url": run_url,
                "runner": env.get("RUNNER_NAME", "")}
        prism_ac = PrismActionCache.from_env(env, meta=meta, write_allowed=write)
        if env.get("RUNNER_ENVIRONMENT") == "github-hosted":
            # A GitHub VM is not on the tailnet, but can still hit public HTTPS prism-blobs /ac/ when configured.
            return prism_ac
        oidc = (env.get("ACTIONS_ID_TOKEN_REQUEST_URL", ""), env.get("ACTIONS_ID_TOKEN_REQUEST_TOKEN", ""))
        batch = env.get("CI_STEP_RESULTS_BATCH", "1").lower() not in ("0", "false", "off")
        if all(oidc):
            return cls(env.get("CI_STEP_RESULTS_PUBLIC_URL") or PUBLIC_CONTROLLER, write, meta, oidc=oidc,
                       prism_ac=prism_ac, batch=batch)
        return cls(env.get("CI_STEP_RESULTS_URL") or CONTROLLER, write, meta, prism_ac=prism_ac, batch=batch)

    def lookup(self, key: str, step: str, audit: bool = False) -> dict | None:
        if self.down:
            return None
        query = urllib.parse.urlencode({"key": key, "step": step, **({"audit": "1"} if audit else {})})
        found = None
        for attempt in range(RETRY_CALLS):
            if self.down:
                return None
            hdrs: dict[str, str] = {}
            try:
                hdrs = self.headers("lookup")
                req = urllib.request.Request(f"{self.url}?{query}", headers=hdrs)
                status, raw, _resp_headers = self._pool.request(
                    req,
                    seconds=self.call_timeout(attempt),
                    follow_redirects=False,
                    max_bytes=2 << 20,
                    raise_errors=False,
                )
            except (OSError, ValueError) as err:
                if isinstance(err, OSError) and not self.down and attempt + 1 < RETRY_CALLS:
                    continue
                self.failed("lookup", err)
                self.down = isinstance(err, OSError)
                return None
            if status == 404:  # 404 is the store's plain miss
                return None
            if status == 401 and self.oidc and attempt + 1 < RETRY_CALLS:
                self._invalidate_oidc("lookup", hdrs.get("Authorization", "").removeprefix("Bearer "))
                continue
            if status in RETRY_STATUS and attempt + 1 < RETRY_CALLS:
                continue
            if status != 200:
                self.failed("lookup", RuntimeError(f"HTTP {status}"))
                if status in RETRY_STATUS:
                    self.down = True
                return None
            try:
                found = json.loads(raw)
            except ValueError as err:
                self.failed("lookup", err)
                return None
            break
        return found if isinstance(found, dict) and found.get("key") == key else None

    def _lookup_batch(self, items: list[tuple[str, str, bool]]) -> dict[str, dict | None] | None:
        """Single-round-trip POST <url>/batch lookup via deadline_http; returns None to fall back to GETs."""
        if self.down or not self._batch_supported or not items:
            return None
        payload = json.dumps({
            "items": [{"step": name, "key": key, "audit": bool(is_audit)} for name, key, is_audit in items],
        }).encode("utf-8")
        batch_url = f"{self.url}/batch"
        for attempt in range(RETRY_CALLS):
            if self.down:
                return None
            hdrs: dict[str, str] = {}
            try:
                hdrs = self.headers("lookup")
                req = urllib.request.Request(
                    batch_url,
                    data=payload,
                    method="POST",
                    headers={"Content-Type": "application/json", "Accept": "application/json", **hdrs},
                )
                status, raw, _resp_headers = self._pool.request(
                    req,
                    seconds=self.call_timeout(attempt),
                    follow_redirects=False,
                    max_bytes=2 << 20,
                    raise_errors=False,
                )
            except (OSError, ValueError) as err:
                if isinstance(err, OSError) and not self.down and attempt + 1 < RETRY_CALLS:
                    continue
                self.failed("batch lookup", err)
                self.down = isinstance(err, OSError)
                return None
            if status in (404, 405, 501):
                with self._state_lock:
                    self._batch_supported = False
                return None
            if status == 401 and self.oidc and attempt + 1 < RETRY_CALLS:
                self._invalidate_oidc("lookup", hdrs.get("Authorization", "").removeprefix("Bearer "))
                continue
            if status in RETRY_STATUS and attempt + 1 < RETRY_CALLS:
                continue
            if status != 200:
                self.failed("batch lookup", RuntimeError(f"HTTP {status}"))
                if status in RETRY_STATUS:
                    self.down = True
                return None
            try:
                doc = json.loads(raw.decode("utf-8"))
            except ValueError as err:
                self.failed("batch lookup", err)
                return None
            raw_results = doc.get("results") if isinstance(doc, dict) else None
            if not isinstance(raw_results, dict):
                return None
            out: dict[str, dict | None] = {}
            for name, key, _is_audit in items:
                hit = raw_results.get(name)
                out[name] = hit if isinstance(hit, dict) and hit.get("key") == key else None
            return out
        return None

    def lookup_many(self, items: list[tuple[str, str, bool]]) -> dict[str, dict | None]:
        """Look up candidates in the controller (single-round-trip /batch when enabled, else bounded parallel GETs),
        short-circuiting cleanly when controller is down, and falling back to prism-blobs /ac/ (batched POST /ac/has)."""
        if not items:
            return {}
        unique: list[tuple[str, str, bool]] = []
        seen_names: set[str] = set()
        for name, key, is_audit in items:
            if name not in seen_names:
                seen_names.add(name)
                unique.append((name, key, is_audit))
        found: dict[str, dict | None] = {name: None for name, _k, _a in unique}
        l1_sock: str | None = None
        if self.prism_ac is not None and hasattr(self.prism_ac, "_live_daemon_socket"):
            l1_sock = self.prism_ac._live_daemon_socket()
            if l1_sock:
                local_present = self.prism_ac._daemon_has_many(l1_sock, [(key, name) for name, key, _a in unique])
                for name, key, _a in unique:
                    if (key, name) in local_present:
                        hit = self.prism_ac._daemon_get(l1_sock, key, name)
                        if hit is not None:
                            found[name] = hit
        controller_todo = [it for it in unique if not found.get(it[0])]
        if controller_todo and not self.down:
            batched = self._lookup_batch(controller_todo) if self._batch_supported and len(controller_todo) > 1 else None
            if batched is not None:
                found.update(batched)
            elif not self.down:
                if len(controller_todo) == 1:
                    name, key, is_audit = controller_todo[0]
                    found[name] = self.lookup(key, name, is_audit)
                else:
                    with ThreadPoolExecutor(max_workers=min(16, len(controller_todo))) as pool:
                        for (name, _k, _a), hit in zip(
                            controller_todo,
                            pool.map(lambda it: self.lookup(it[1], it[0], it[2]), controller_todo),
                        ):
                            found[name] = hit
            if l1_sock and self.prism_ac is not None:
                for name, key, _a in controller_todo:
                    hit = found.get(name)
                    if hit is not None:
                        try:
                            l1_doc = dict(hit)
                            l1_doc.setdefault("v", 1)
                            l1_doc.setdefault("key", key)
                            l1_doc.setdefault("step", name)
                            l1_doc.setdefault("outcome", "pass")
                            l1_doc.setdefault("recorded_at", time.time())
                            raw_hit = json.dumps(l1_doc, sort_keys=True, separators=(",", ":")).encode("utf-8")
                            self.prism_ac._daemon_put(l1_sock, key, name, raw_hit)
                        except (OSError, TypeError, ValueError):
                            pass
        if self.prism_ac is not None and (not l1_sock or getattr(self.prism_ac, "url", "")):
            missed = [it for it in unique if not found.get(it[0])]
            if missed:
                for name, hit in self.prism_ac.lookup_many(missed).items():
                    if hit:
                        found[name] = hit
        return found

    def prefetch(self, items: list[tuple[str, str, bool]]) -> dict[str, dict | None]:
        return self.lookup_many(items)

    def post(self, key: str, step: str, outcome: str, seconds: float, audit: bool = False) -> None:
        if self.prism_ac is not None and "@shadow-" not in step:
            self.prism_ac.post(key, step, outcome, seconds, audit)
        if not self.write or self.write_down:
            return
        body = json.dumps({"key": key, "step": step, "outcome": outcome, "seconds": round(seconds, 1),
                           "audit": audit, **self.meta}).encode()
        for attempt in range(RETRY_CALLS):
            if self.write_down:
                return
            hdrs: dict[str, str] = {}
            try:
                hdrs = self.headers("write")
                req = urllib.request.Request(self.url, data=body, method="POST",
                                             headers={"Content-Type": "application/json", **hdrs})
                status, _raw, _resp_headers = self._pool.request(
                    req,
                    seconds=self.call_timeout(attempt),
                    follow_redirects=False,
                    max_bytes=64 << 10,
                    raise_errors=False,
                )
            except (OSError, ValueError) as err:
                if isinstance(err, OSError) and not self.write_down and attempt + 1 < RETRY_CALLS:
                    continue
                self.failed("write", err)
                self.write_down = isinstance(err, OSError)
                return
            if 200 <= status < 300:
                with self._state_lock:
                    self.stored += 1
                return
            if status == 401 and self.oidc and attempt + 1 < RETRY_CALLS:
                self._invalidate_oidc("write", hdrs.get("Authorization", "").removeprefix("Bearer "))
                continue
            if status in RETRY_STATUS and attempt + 1 < RETRY_CALLS:
                continue
            self.failed("write", RuntimeError(f"HTTP {status}"))
            return

    def call_timeout(self, attempt: int) -> float:
        """The first call's bound, then a longer one: a busy controller answers late, not never."""
        return self.timeout if attempt == 0 else max(self.timeout * 3, RETRY_TIMEOUT)


def audited(key: str, env: dict[str, str]) -> bool:
    """AUDIT_PERCENT of hits run anyway, seeded by the key and the run so a rerun does not re-roll it."""
    seed = f"{key}:{env.get('GITHUB_RUN_ID', '')}".encode()
    return int(hashlib.sha256(seed).hexdigest()[:8], 16) % 100 < AUDIT_PERCENT


# Steps a job runs once more after they exited non-zero on an infra failure (infra_failure.py: the network, GitHub's
# 5xx, a killed rustc, a busy cache or git lock) with no compile error or failed test in their output. Goal
# ci-false-reds-under-half-pct: 182 rerun-green reds in the 24 h to 2026-11-30 12Z fell over about 70 signatures,
# most of five or fewer, which a whole-job rerun cleared; this clears them inside the job, where the attempt stays green.
INFRA_RETRY_MAX = int(os.environ.get("CI_INFRA_RETRY_MAX", "3"))
INFRA_RETRY_PAUSE_S = 10.0
_infra_retry_lock = threading.Lock()
_infra_retries = [0]


# A step that could not reach a verdict in its time and says so (scripts/ci/new_red_only.sh: the head is red and the
# base re-run that would tell whose red it is ran out of the step's time) exits NO_VERDICT_EXIT with a NO_VERDICT_LINE
# line. It is skipped, as a step cut at the job's budget is: not red, not stored as a pass, a later run (the
# post-merge batch at the merged tip) judges it. Both are needed: 75 alone (EX_TEMPFAIL) is some tool's own exit.
NO_VERDICT_EXIT = 75
NO_VERDICT_LINE = "ci-step: no verdict:"


def no_verdict(result: Result) -> Result:
    """RESULT as a skipped step when it is a step's own no-verdict exit; RESULT otherwise."""
    if result.code != NO_VERDICT_EXIT or not any(line.startswith(NO_VERDICT_LINE)
                                                 for line in result.output.splitlines()):
        return result
    return Result(result.step, 0, result.seconds, result.output, skipped=True)


def run_step(step: Step, env: dict[str, str] | None = None, stop: threading.Event | None = None) -> Result:
    """Run the step to its end or its timeout (run_step_once); once more after an exit whose output infra_failure.py
    calls a retryable infra failure, up to INFRA_RETRY_MAX steps a job. A stopped step and a timeout are not retried
    here (contended_retries owns a timeout). A no-verdict exit (NO_VERDICT_EXIT) is a skipped step."""
    result = no_verdict(run_step_once(step, env, stop))
    if result.code in (0, None) or (stop is not None and stop.is_set()):
        return result
    try:
        import infra_failure  # scripts/ci, beside this file
    except ImportError:
        return result
    p = infra_failure.retryable(result.output)
    if p is None:
        return result
    with _infra_retry_lock:
        if _infra_retries[0] >= INFRA_RETRY_MAX:
            return result
        _infra_retries[0] += 1
    print(infra_failure.warning(step.name, "step", p, f"running it once more in {INFRA_RETRY_PAUSE_S:.0f} s"),
          flush=True)
    time.sleep(INFRA_RETRY_PAUSE_S)
    second = no_verdict(run_step_once(step, env, stop))
    print(infra_failure.warning(step.name, "step", p, "it passed on the second try" if second.code == 0
                                else f"it failed again (exit {second.code})"), flush=True)
    return Result(step, second.code, result.seconds + second.seconds,
                  f"{result.output}\n[infra retry: {p.name}]\n{second.output}",
                  skipped=second.skipped, excused=second.excused, not_routed=second.not_routed)


def run_step_once(step: Step, env: dict[str, str] | None = None, stop: threading.Event | None = None) -> Result:
    """Run the step to its end or its timeout. STOP, once set, ends it as a timeout does (code None).

    The step sees CI_STEP_DEADLINE, the epoch second it is stopped at, so a step with a second phase (new_red_only.sh's
    base re-run) can fit it in the time left or say it has no verdict instead of being cut red."""
    start = time.monotonic()
    base_env = os.environ if env is None else env
    temp_dir = base_env.get("RUNNER_TEMP") or None
    if temp_dir and not os.path.isdir(temp_dir):
        temp_dir = None
    excused_fd, excused_path = tempfile.mkstemp(
        prefix="ci-new-red-only-excused-",
        dir=temp_dir,
    )
    os.close(excused_fd)
    env = dict(base_env, CI_STEP_DEADLINE=str(int(time.time() + step.timeout)), **{EXCUSED_FILE_ENV: excused_path})
    excused = False
    try:
        proc = subprocess.Popen(
            ["bash", "-euo", "pipefail", "-c", step.run],
            stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True,
            env=env, start_new_session=True,
        )
        try:
            if stop is None:
                out, _ = proc.communicate(timeout=step.timeout)
            else:
                deadline = start + step.timeout
                while True:
                    if stop.is_set():
                        raise subprocess.TimeoutExpired(step.run, step.timeout)
                    try:
                        out, _ = proc.communicate(timeout=max(0.0, min(1.0, deadline - time.monotonic())))
                        break
                    except subprocess.TimeoutExpired:
                        if time.monotonic() >= deadline:
                            raise
            code: int | None = proc.returncode
        except subprocess.TimeoutExpired:
            # The step's own process group, which start_new_session made: its children go with it. A group that is
            # gone (ESRCH), or on macOS one whose processes are all zombies (EPERM), has nothing left to stop.
            try:
                os.killpg(proc.pid, signal.SIGKILL)
            except (ProcessLookupError, PermissionError):
                pass
            out = drain(proc)
            code = None
        try:
            excused = os.path.getsize(excused_path) > 0
        except OSError:
            excused = False
        if not excused and _uses_webviews_typecheck_gate(step) and any(m in (out or "") for m in _WEBVIEWS_EXCUSED_OUTPUT_MARKERS):
            excused = True
        not_routed = (
            code == 0
            and _uses_web_subareas_gate(step)
            and bool(_WEB_SUBAREAS_NOT_ROUTED_RE.search(out or ""))
        )
    finally:
        try:
            os.unlink(excused_path)
        except OSError:
            pass
    return Result(step, code, time.monotonic() - start, out or "", excused=excused, not_routed=not_routed)


def contended_retries(results: list[Result], run, out=sys.stdout) -> list[Result]:
    """RESULTS with each blocking step that ran past its timeout beside others run once more by RUN, alone: up to
    CONTENDED_RETRY_MAX of them, and none once a blocking step failed by exiting (the job is red on its own)."""
    timed_out = [r for r in results if r.code is None and r.step.blocks and not r.skipped and r.step.contended_retry]
    if not timed_out or any(r.code not in (0, None) and r.step.blocks and not r.skipped for r in results):
        return results
    again = {id(r) for r in timed_out[:CONTENDED_RETRY_MAX]}
    kept = []
    for r in results:
        if id(r) not in again:
            kept.append(r)
            continue
        second = run(r.step)
        print_log(second, out)
        if second.ok:
            print(f"::warning title=Step table::step {r.step.name} ran past its {r.step.timeout} s beside other "
                  f"steps, then passed alone in {second.seconds:.0f} s: the machine was contended, not the step",
                  file=out)
        kept.append(second)
    return kept


def drain(proc: subprocess.Popen) -> str:
    """What a killed step printed, read for at most DRAIN_TIMEOUT: a pipe still held by a process outside the step's
    group is closed with what came, and the log says so, instead of blocking the job to its ceiling."""
    try:
        out, _ = proc.communicate(timeout=DRAIN_TIMEOUT)
        return out or ""
    except subprocess.TimeoutExpired as err:
        got = err.output or ""
        got = got.decode("utf-8", "replace") if isinstance(got, bytes) else got
    if proc.stdout is not None:
        proc.stdout.close()
    try:
        proc.wait(timeout=DRAIN_TIMEOUT)
    except subprocess.TimeoutExpired:
        pass
    return (got.rstrip("\n") + f"\nci/run: the output stayed open {DRAIN_TIMEOUT} s after the step was stopped: a process "
            "it started outside its process group (setsid, a daemon) still holds it; that process was not stopped\n")


def print_log(r: Result, out=sys.stdout) -> None:
    """One step's output as one log group, whole: steps end on several threads."""
    lines = r.output.rstrip("\n").split("\n")
    depth = 0
    # Fail-fast can kill a child while its test group is open. Close those groups inside
    # the step so later verdict annotations still belong to the runner's outer log.
    for i, line in enumerate(lines):
        if line.startswith(("::group::", "##[group]")):
            depth += 1
        elif line in ("::endgroup::", "##[endgroup]"):
            if depth:
                depth -= 1
            else:
                lines[i] = f"ci/run: unmatched group closer {line}"
    lines.extend(["::endgroup::"] * depth)
    output = "\n".join(lines)
    with LOG_LOCK:
        print(f"::group::{r.step.name}\n{output}\n::endgroup::", file=out, flush=True)


# A red step whose output carries no annotation of its own reads as "step X exited 1" alone, and land-judge cannot
# judge it: cmux#78989 (run 48636558643, 2026-12-10) failed workflow-twins on a plain-text twin mismatch, and its log
# "names no failing test". red_cause names the first failing test (unittest FAIL:/ERROR:, pytest FAILED, a Rust
# panic), else the last line the step printed. A step that annotated its own red (::error) names it already.
RED_TEST = re.compile(r"^(?:(?:FAIL|ERROR): \S|FAILED \S|thread '.*' panicked at|test \S+ \.\.\. FAILED$|error(?:\[E\d+\])?: )")
RED_NOISE = re.compile(r"^(?:-+|=+|OK|Ran \d+ tests? in .*|FAILED \(.*\)|::(?:end)?group::.*|\.+[sxEF.]*)$")


def red_cause(output: str) -> str:
    """The line that names why a red step failed, for its annotation; empty when the step annotated it itself."""
    lines = [l.strip() for l in (output or "").splitlines() if l.strip()]
    if any(l.startswith(("::error", "##[error]")) for l in lines):
        return ""
    hit = next((l for l in lines if RED_TEST.match(l)), None)
    if hit is None:
        hit = next((l for l in reversed(lines) if not RED_NOISE.match(l)), "")
    hit = hit.replace("%", "%25").replace("\r", "%0D").replace("\n", "%0A")
    return hit if len(hit) <= 300 else hit[:297] + "..."


def report(results: list[Result], job: str, out=sys.stdout, logs: bool = True) -> str:
    """Print each step's log (unless it was printed as the step ended) and annotation; return the
    summary table's Markdown."""
    rows = [f"### Job `{job}`", "", "| Step | Blocks | Class | Result | Seconds |", "|---|---|---|---|---|"]
    for r in results:
        if logs:
            print_log(r, out)
        result = ("skipped" if r.skipped else "reused" if r.reused else "passed" if r.ok
                  else ("timed out" if r.code is None else f"exit {r.code}"))
        if not r.ok:
            level = "error" if r.step.blocks else "warning"
            what = f"ran past its {r.step.timeout} s" if r.code is None else f"exited {r.code}"
            note = "" if r.step.blocks else " (advisory: never blocks)"
            print(f"::{level} title={r.step.title or r.step.name}::step {r.step.name} {what}{note}; see its log group", file=out)
            why = red_cause(r.output)
            if why:
                print(f"::{level} title={r.step.name} failed at::{why}", file=out)
        rows.append(f"| {r.step.name} | {'yes' if r.step.blocks else 'no'} | {r.step.klass} | {result} | {r.seconds:.1f} |")
    return "\n".join(rows) + "\n"


# One job's steps across N machines (`--shard I/N`, CI_RUN_SHARD): the post-merge linux batch ran about 84 steps at
# once on one 16-vCPU pool VM, then its 24 alone steps one after another. In job 141446000189 (11-29 18:21-20:22Z) 11
# steps ran past their bounds in the first 15 minutes, among them tooling-tests-1..5, egress-scan-guards 600 s,
# diff-sidecar-check 300 s and cmux-next-daemon-crates 360 s (contention, not the steps). The alone cargo steps were
# SIGKILLed at CARGO_BUILD_JOBS=1, and the job before it ran out of disk (141198680755). Each shard takes a disjoint
# part of the job's steps, balanced by bound (longest first onto the lightest shard, parallel, alone and remote steps
# each balanced on their own). The split reads the job's whole table, not the route, so a step stays on its shard
# whatever a commit routes, and a bisect probe of one shard (`only` linux-I) runs the step that went red.
SHARD_RE = re.compile(r"^(\d+)/(\d+)$")


def parse_shard(text: str | None) -> tuple[int, int] | None:
    """`I/N` (1 <= I <= N) as (I, N); empty or `1/1` is no shard. Anything else is refused."""
    text = (text or "").strip()
    if not text:
        return None
    m = SHARD_RE.match(text)
    if not m or not 1 <= int(m.group(1)) <= int(m.group(2)):
        raise ValueError(f"shard {text!r} is not I/N with 1 <= I <= N")
    index, count = int(m.group(1)), int(m.group(2))
    return None if count == 1 else (index, count)


def shard_of(table: Table, job: str, count: int) -> dict[str, int]:
    """Each of job's steps to its shard, 1..count: longest bound first onto the shard with the least bound so far
    (ties: the lower shard), parallel, alone and remote steps each balanced on their own. Deterministic."""
    steps = [s for s in table.steps.values() if s.job == job and not s.workflow]
    out: dict[str, int] = {}
    for kind in ("parallel", "alone", "remote"):
        group = [s for s in steps if (s.remote and kind == "remote") or (not s.remote and s.alone and kind == "alone")
                 or (not s.remote and not s.alone and kind == "parallel")]
        load_s = [0] * count
        for s in sorted(group, key=lambda s: (-s.timeout, s.name)):
            i = min(range(count), key=lambda k: (load_s[k], k))
            load_s[i] += s.timeout
            out[s.name] = i + 1
    return out


def parse_only(text: str | None) -> list[str]:
    """`--only`'s names, comma or space separated, in order; empty means no filter."""
    return [name for name in re.split(r"[\s,]+", text or "") if name]


def shadow_lookups(table: Table, candidates: list[Step], paths: list[str] | None, store: StepResults,
                   env: dict[str, str], root: Path, files: list[tuple[str, str, str]], tree: str,
                   blocks: Mapping[str, str], keys: Mapping[str, str], found: Mapping[str, dict | None],
                   *, skip_nodiff: bool = False, skip_clean: bool = False,
                   _index: TrackedFilesIndex | None = None) -> dict:
    """Each candidate's shadow keys and whether the store has a pass under each (the module's "Shadow keys"):
    {step: {"key": real key, "hit": bool, "shadow": {kind: key}, "would": {kind: bool}}}. Nothing is skipped."""
    base_states = None
    if paths is not None and any(s.key == "diff" for s in candidates):
        base = env.get("CI_DIFF_BASE") or "HEAD^1"
        base_states = diff_base_states(root, base, sorted(set(paths)))
    index = _index if _index is not None else (TrackedFilesIndex(files) if len(candidates) > 1 else None)
    records = {}
    for s in candidates:
        kinds = shadow_keys(s, table, files, tree, paths, env, blocks, base_states,
                            skip_nodiff=skip_nodiff, skip_clean=skip_clean, _index=index)
        if kinds:
            records[s.name] = {"key": keys[s.name], "hit": bool(found.get(s.name)), "shadow": kinds, "would": {}}
    asks = [(name, kind, key) for name, r in records.items() for kind, key in r["shadow"].items()]
    if asks and not (getattr(store, "down", False) and getattr(store, "prism_ac", None) is None):
        if hasattr(store, "lookup_many"):
            batch_items = [(f"{name}@shadow-{kind}", key, False) for name, kind, key in asks]
            batched = store.lookup_many(batch_items)
            for name, kind, _key in asks:
                records[name]["would"][kind] = bool(batched.get(f"{name}@shadow-{kind}"))
        else:
            with ThreadPoolExecutor(max_workers=min(16, len(asks))) as pool:
                hits = list(pool.map(lambda a: store.lookup(a[2], f"{a[0]}@shadow-{a[1]}"), asks))
            for (name, kind, _key), hit in zip(asks, hits):
                records[name]["would"][kind] = bool(hit)
    return records


def _rmtree_entry(entry: Path) -> None:
    try:
        if entry.is_symlink() or not entry.is_dir():
            entry.unlink(missing_ok=True)
        else:
            shutil.rmtree(entry, ignore_errors=True)
    except OSError:
        pass


def _remove_base_worktrees(root: Path, base_cache: Path) -> None:
    """Remove shared new_red_only.sh base worktrees in parallel before pruning git worktree metadata.

    `git worktree remove --force` deletes all ~91k files single-threaded (42-89 s on Linux runners after
    every step has already finished). Removing top-level and second-level entries across a bounded thread
    pool and then running `git worktree prune` reclaims the same disk space 4-8x faster.
    """
    wt_dirs = [p for p in base_cache.glob("*.tree") if p.is_dir()]
    if not wt_dirs:
        return
    entries: list[Path] = []
    for wt_dir in wt_dirs:
        try:
            top = list(wt_dir.iterdir())
        except OSError:
            top = []
        for child in top:
            if child.is_dir() and not child.is_symlink():
                try:
                    sub = list(child.iterdir())
                except OSError:
                    sub = []
                if sub:
                    entries.extend(sub)
                    continue
            entries.append(child)
    workers = min(max(2, usable_cpus()), 8, max(1, len(entries)))
    if entries:
        with ThreadPoolExecutor(max_workers=workers) as pool:
            list(pool.map(_rmtree_entry, entries))
    for wt_dir in wt_dirs:
        shutil.rmtree(wt_dir, ignore_errors=True)
        if wt_dir.exists():
            subprocess.run(["git", "-C", str(root), "worktree", "remove", "--force", str(wt_dir)],
                           capture_output=True, check=False)
    subprocess.run(["git", "-C", str(root), "worktree", "prune"], capture_output=True, check=False)


def _post_many(store: StepResults, posts: list[tuple[str, str, str, float, bool]]) -> None:
    """Write end-of-job results with a bounded thread pool, preserving non-fatal and write_down semantics."""
    if not posts or not getattr(store, "write", True) or getattr(store, "write_down", False):
        return
    if len(posts) == 1:
        store.post(*posts[0])
        return
    with ThreadPoolExecutor(max_workers=min(POST_WORKERS, len(posts))) as pool:
        list(pool.map(lambda item: store.post(*item), posts))


def shadow_report(records: dict, results: list[Result], store: StepResults, out=sys.stdout) -> None:
    """After the steps ran: one `step-key-shadow=` line per shadowed step that ran to a verdict, a pass stored under
    each shadow key, a shadow hit on a failed run evicted (and counted as wrong_pass), and one summary line."""
    path = os.environ.get("CI_STEP_SHADOW_OUT", "")
    totals: dict[str, dict[str, float]] = {}
    lines = []
    posts: list[tuple[str, str, str, float, bool]] = []
    for r in results:
        rec = records.get(r.step.name)
        if rec is None or r.reused or r.skipped or r.not_routed or r.code is None:
            continue
        clean_pass = r.ok and not r.excused
        row = {"step": r.step.name, "full_key": rec["key"], "full_hit": rec["hit"], "actual": "pass" if r.ok else "fail",
               "seconds": round(r.seconds, 1)}
        if r.excused:
            row["excused"] = True
        for kind, key in rec["shadow"].items():
            would = rec["would"].get(kind, False)
            # A tree-only pass (nodiff or clean) holds only on a clean head pass: a base-excused failure means head
            # was red and a prior clean-head pass did not hold.
            holds = clean_pass if kind in ("nodiff", "clean") else r.ok
            wrong = would and not holds
            row[f"{kind}_key"] = key
            row[f"would_reuse_{kind}"] = would
            row[f"wrong_pass_{kind}"] = wrong
            t = totals.setdefault(kind, {"steps": 0, "would": 0, "wrong_pass": 0, "seconds": 0.0})
            t["steps"] += 1
            t["would"] += would
            t["wrong_pass"] += wrong
            t["seconds"] += r.seconds if would and holds and not rec["hit"] else 0.0
            if clean_pass:
                posts.append((key, f"{r.step.name}@shadow-{kind}", "pass", r.seconds, False))
            elif wrong:
                posts.append((key, f"{r.step.name}@shadow-{kind}", "fail", r.seconds, True))
        line = "step-key-shadow=" + json.dumps(row, sort_keys=True, separators=(",", ":"))
        lines.append(line)
        print(line, file=out)
    _post_many(store, posts)
    if path and lines:
        try:
            with open(path, "a", encoding="utf-8") as f:
                f.write("".join(line.split("=", 1)[1] + "\n" for line in lines))
        except OSError as err:
            print(f"::warning title=Step results::shadow records not written to {path}: {err}", file=out)
    for kind, t in sorted(totals.items()):
        print(f"Shadow key {kind}: {t['would']} of {t['steps']} step(s) would have reused "
              f"({round(t['seconds'] / 60, 1)} min the real key ran), wrong_pass {t['wrong_pass']}; nothing skipped.",
              file=out)


def reuse_passes(table: Table, steps: list[Step], paths: list[str] | None, store: StepResults,
                 env: dict[str, str], root: Path, out=sys.stdout,
                 shadow: dict | None = None,
                 tree_cache: dict[str, object] | None = None) -> tuple[list[Result], dict[str, str], set[str]]:
    """Ask the store for each reusable step's key: the reused results, every step's key, the audited names. SHADOW,
    a dict, is filled with shadow_lookups' records when the store does shadow keys."""
    candidates = [s for s in steps if reusable(s)]
    ready_candidates: list[Step] = []
    deferred_candidates: list[Step] = []
    ready_built_hashes: dict[str, list[list[str]]] = {}
    built_digest_cache: dict[tuple[str, int, int, int], str] = {}
    if tree_cache is not None:
        existing_cache = tree_cache.get("built_digest_cache")
        if isinstance(existing_cache, dict):
            built_digest_cache = existing_cache
        else:
            tree_cache["built_digest_cache"] = built_digest_cache
    for s in candidates:
        if _has_unbuilt_inputs(s, root):
            deferred_candidates.append(s)
            continue
        bh = _built_inputs_digest(s, root, _digest_cache=built_digest_cache)
        if bh is None:
            deferred_candidates.append(s)
            continue
        ready_candidates.append(s)
        if bh:
            ready_built_hashes[s.name] = bh
    files = tracked_files(root) if ready_candidates else None
    tree = head_tree(root) if files is not None else None
    if files is None or tree is None:
        if deferred_candidates:
            print(f"step-results prefetch: 0/0 hits in 0 ms, {len(deferred_candidates)} deferred (built_inputs)",
                  file=out)
        return [], {}, set()
    blocks = job_blocks(root, env, (s.job for s in ready_candidates))
    index = TrackedFilesIndex(files)
    if tree_cache is not None:
        tree_cache["files"] = files
        tree_cache["tree"] = tree
        tree_cache["blocks"] = blocks
        tree_cache["index"] = index
    covered = (
        sorted(covered_python_tests(steps, root))
        if env.get("CMUX_DEDUP_COVERED_TESTS", "1") != "0"
        and any(s.name.startswith("python-tests-reading-changes") for s in ready_candidates)
        else []
    )
    if tree_cache is not None and env.get("CMUX_DEDUP_COVERED_TESTS", "1") != "0" and any(
        s.name.startswith("python-tests-reading-changes") for s in ready_candidates
    ):
        tree_cache["covered"] = covered
    use_nodiff = bool(getattr(store, "nodiff_reuse", False))
    use_clean = bool(getattr(store, "clean_reuse", False))
    ptrc_candidates = [
        s for s in ready_candidates
        if paths is not None
        and s.inputs_from == "ci/test-reads.txt"
        and _is_python_reading_changes_step(s)
        and s.name in table.raw_inputs
    ]
    shard_scopes = (
        _python_reading_changes_shard_scopes(root, ptrc_candidates, paths, covered, env, files)
        if ptrc_candidates
        else {}
    )
    has_sgrc = any(
        paths is not None
        and s.name == "shell-guards-reading-changes"
        and s.inputs_from == "ci/shell-guard-reads.txt"
        and s.name in table.raw_inputs
        for s in ready_candidates
    )
    shell_guard_scope = (
        _shell_guards_reading_changes_scope(root, paths, files)
        if has_sgrc
        else None
    )
    def _compute_step_key(s: Step) -> tuple[str, str]:
        step_paths = (
            None if ((use_nodiff and not s.reads_diff)
                     or (use_clean and s.key != "diff" and _clean_head_tree_candidate(s)))
            else paths
        )
        return s.name, step_key(
            s, table, files, tree,
            step_paths,
            env, blocks,
            covered=covered if s.name.startswith("python-tests-reading-changes") else None,
            built_hashes=ready_built_hashes.get(s.name),
            shard_scope=shard_scopes.get(s.name) if step_paths is not None else None,
            guard_scope=(
                shell_guard_scope
                if (s.name == "shell-guards-reading-changes" and step_paths is not None)
                else None
            ),
            _index=index,
        )

    if len(ready_candidates) >= 4:
        key_workers = min(8, os.cpu_count() or 4, len(ready_candidates))
        with ThreadPoolExecutor(max_workers=key_workers) as key_pool:
            keys = dict(key_pool.map(_compute_step_key, ready_candidates))
    else:
        keys = dict(_compute_step_key(s) for s in ready_candidates)
    audit_flags = {s.name: audited(keys[s.name], env) for s in ready_candidates}
    lookup_items = [(s.name, keys[s.name], audit_flags[s.name]) for s in ready_candidates]
    t0 = time.monotonic()
    found: dict[str, dict | None] = {}
    try:
        if hasattr(store, "lookup_many"):
            found = store.lookup_many(lookup_items) or {}
        else:
            with ThreadPoolExecutor(max_workers=min(16, max(1, len(ready_candidates)))) as pool:
                found = dict(zip(keys, pool.map(lambda it: store.lookup(it[1], it[0], it[2]), lookup_items)))
    except Exception as err:  # fail-closed: prefetch errors never crash the job
        print(f"::warning title=Step results::prefetch failed ({type(err).__name__}: {err}); running steps without reuse",
              file=out)
        found = {}
    elapsed_ms = int(round((time.monotonic() - t0) * 1000))
    hit_count = sum(1 for hit in found.values() if hit)
    deferred_note = f", {len(deferred_candidates)} deferred (built_inputs)" if deferred_candidates else ""
    print(f"step-results prefetch: {hit_count}/{len(lookup_items)} hits in {elapsed_ms} ms{deferred_note}", file=out)
    if shadow is not None and getattr(store, "shadow", False):
        try:
            shadow.update(shadow_lookups(table, ready_candidates, paths, store, env, root, files, tree, blocks, keys,
                                         found, skip_nodiff=use_nodiff, skip_clean=use_clean, _index=index))
        except Exception as err:  # a shadow is a measurement: it never fails the job
            print(f"::warning title=Step results::shadow keys not computed: {err}", file=out)
    reused, audit = [], set()
    for name, hit in found.items():
        if not hit or name not in keys:
            continue
        if audit_flags.get(name):
            audit.add(name)
            print(f"Step {name}: a pass under its key ({hit.get('run_url', '?')}); audited, so it runs anyway.",
                  file=out)
            continue
        where = f"ran {hit.get('at', '?')} on {hit.get('runner') or '?'}, {hit.get('seconds', '?')} s"
        reused.append(Result(table.steps[name], 0, 0.0,
                             f"Reused: this step's inputs (key {keys[name][:16]}) passed in {hit.get('run_url', '?')} "
                             f"({where}); it did not run again.", reused=hit.get("run_url") or "?"))
    return reused, keys, audit


def step_env(base: Mapping[str, str], tools: str) -> dict[str, str]:
    """The environment every step of a job runs with: the caller's, `$CI_TOOLS/bin` first on PATH, and on a
    GitHub Actions Linux runner CARGO_INCREMENTAL=0 unless the caller set it.

    Each Linux job builds into a fresh workspace's target, so rustc's incremental state (target/*/incremental, a
    copy of every workspace crate's query cache and object files, written for every lib, bin and test target) is
    never read again. It filled a pool VM's disk in run 45531606824 (the cmux_next_ daemon tests, "No space left on
    device" writing cmux-tui/target/debug/incremental), and sccache refuses to cache an incremental compile.
    A laptop or lane keeps cargo's default."""
    env = dict(base, CI_TOOLS=tools, PATH=f"{tools}/bin{os.pathsep}{base.get('PATH', '')}")
    if not (env.get("RUNNER_TOOL_CACHE") or "").strip():
        cache_root = (env.get("CMUX_CI_CACHE_DIR") or "").strip()
        if cache_root:
            tool_cache = Path(cache_root) / "tool-cache"
            try:
                tool_cache.mkdir(parents=True, exist_ok=True)
                if os.access(tool_cache, os.W_OK | os.X_OK):
                    env["RUNNER_TOOL_CACHE"] = str(tool_cache)
            except OSError:
                pass
    if base.get("GITHUB_ACTIONS") == "true" and base.get("RUNNER_OS") == "Linux":
        env.setdefault("CARGO_INCREMENTAL", "0")
    return env


def run_job(table: Table, job: str, paths: list[str] | None, label: str | None = None, out=sys.stdout,
            workers: int | None = None, only: list[str] | None = None, store: StepResults | None = None,
            root: Path = ROOT, pr_scope: bool = False, tier: str = "full", tools_only: bool = False,
            alone_on_red: bool = False, strict: bool = False, alone_deadline: float | None = None,
            alone_turn: int = 0, fail_fast: bool = False, shard: tuple[int, int] | None = None,
            named_step: str | None = None) -> int:
    names = ([named_step] if named_step is not None
             else route(table, paths, label, pr_scope=pr_scope, tier=tier).get(job, []))
    if shard is not None:
        index, count = shard
        owner = shard_of(table, job, count)
        names = [n for n in names if owner.get(n) == index]
        print(f"Shard {index}/{count}: {len(names)} routed step(s) of job {job} are this shard's.", file=out)
    if pr_scope:
        deferred = [n for n in route(table, paths, label, tier=tier).get(job, []) if n not in names]
        if deferred:
            print(f"--pr-scope: {len(deferred)} step(s) this change reaches only through a whole-directory input or the "
                  f"pipeline's own files run in the post-merge batch, not here: {', '.join(deferred)}", file=out)
    if only:
        for name in only:
            if name not in table.steps:
                print(f"::notice title=Step table::no step {name} in this table (a base from before it); skipped",
                      file=out)
        names = [n for n in names if n in only]
    steps = [table.steps[n] for n in names]
    if not steps:
        print(f"No step of job {job} is routed for this change.", file=out)
        return 0
    all_routed_steps = list(steps)
    results: list[Result] = []
    keys: dict[str, str] = {}
    audit: set[str] = set()
    shadow: dict = {}
    shared_tree_cache: dict[str, object] = {}
    if store is not None:
        reused, keys, audit = reuse_passes(table, steps, paths, store, dict(os.environ), root, out, shadow,
                                           tree_cache=shared_tree_cache)
        for r in reused:
            print_log(r, out)
        results += reused
        done = {r.step.name for r in reused}
        steps = [s for s in steps if s.name not in done]
        print(f"Step results: {len(done)} of {len(done) + len(steps)} routed steps reused, {len(keys)} keyed.",
              file=out)
    if not steps:
        return finish(results, job, out)
    # A tool a step leaves unremovable (a root-owned install) must not turn a job of green steps red at cleanup.
    with tempfile.TemporaryDirectory(prefix="ci-tools-", dir=os.environ.get("RUNNER_TEMP") or None,
                                     ignore_cleanup_errors=True) as tools:
        env = step_env(os.environ, tools)
        base_cache: Path | None = None
        if not env.get("NEW_RED_ONLY_BASE_CACHE") and env.get("NEW_RED_ONLY_SHARED_BASE", "1") != "0":
            base_cache = Path(tools) / "new-red-only-base"
            base_cache.mkdir(exist_ok=True)
            env["NEW_RED_ONLY_BASE_CACHE"] = str(base_cache)
        if named_step is None:
            env.pop("CI_STEP_NAMED", None)
        else:
            env["CI_STEP_NAMED"] = named_step
        # The change's paths, one a line, for a step whose own router is finer than path globs (a web subarea):
        # unset when the change is unknown, which a step reads as "everything changed".
        env.pop("CI_PATHS_FILE", None)
        if paths is not None:
            listed = Path(tools) / "changed-paths.txt"
            listed.write_text("".join(f"{p}\n" for p in paths), encoding="utf-8")
            env["CI_PATHS_FILE"] = str(listed)
        env.pop(COVERED_PYTHON_TESTS_ENV, None)
        if (
            env.get("CMUX_DEDUP_COVERED_TESTS", "1") != "0"
            and any(s.name.startswith("python-tests-reading-changes") for s in steps)
        ):
            cached_covered = shared_tree_cache.get("covered")
            covered_list = (
                list(cached_covered)
                if isinstance(cached_covered, list)
                else sorted(covered_python_tests(all_routed_steps, root))
            )
            if covered_list:
                covered_file = Path(tools) / "covered-python-tests.txt"
                covered_file.write_text("".join(f"{p}\n" for p in covered_list), encoding="utf-8")
                env[COVERED_PYTHON_TESTS_ENV] = str(covered_file)
        ready = True
        if job in table.setup:
            setup = run_step(Step(name=f"setup ({job})", job=job, run=table.setup[job], timeout=SETUP_TIMEOUT,
                                  title=f"{job} setup"), env)
            print_log(setup, out)
            results.append(setup)
            ready = setup.ok
        needed = sorted({t for step in steps for t in step.needs})
        overlap_tools = bool(ready and needed and not tools_only and any(not s.needs for s in steps))
        tool_pool: ThreadPoolExecutor | None = None
        tool_futures: dict[str, object] = {}
        if ready and needed and not overlap_tools:
            # Each tool is a download: all at once, and the steps wait for the slowest.
            with ThreadPoolExecutor(max_workers=len(needed)) as pool:
                def make_tool(tool: str) -> Result:
                    result = run_step(Step(name=f"tool ({tool})", job=job, run=table.tools[tool],
                                           timeout=TOOL_TIMEOUT, title=f"{tool} for {job}"), env)
                    print_log(result, out)
                    return result
                made = list(pool.map(make_tool, needed))
            results += made
            ready = all(r.ok for r in made)
        if ready and tools_only:
            # A warm only (a pool image bake): the tools are where a later job finds them (RUNNER_TOOL_CACHE,
            # CARGO_HOME, ZIG_TARBALL_CACHE_DIR); no step runs.
            pass
        elif ready:
            # Advisory steps wait on the network, not a CPU: they all start at once, as before.
            local = [s for s in steps if not s.remote]
            limit = len(local) if job == ADVISORY_JOB else min(len(local), workers or max(2, usable_cpus()))
            # A step's log prints when it ends, so a job cut by its own timeout still shows the steps
            # that finished and which one was running.
            red = threading.Event()
            red_name: list[str] = []
            # Remote steps wait on another machine: all at once, from the start, beside the CPU steps. A blocking
            # red (fail-fast, not the post-merge batch) stops the ones still waiting.
            remote = [s for s in steps if s.remote]
            stop_remote = threading.Event()
            stop_name: list[str] = []

            def stop_on_red(result: Result) -> None:
                # The job is red: an alone step would be skipped now, and a remote wait still running stops.
                if not result.ok and result.step.blocks and not alone_on_red and not stop_remote.is_set():
                    stop_name.append(result.step.name)
                    stop_remote.set()

            if overlap_tools:
                # Start tool downloads concurrently with independent steps (step.needs == ()), so
                # a 28s `tool (rust)` download never blocks 18 pure Python/shell steps from starting.
                # Steps that declare `needs` wait only for their own tools before running.
                tool_stop = red if (fail_fast and not alone_on_red) else None

                def make_tool_async(tool: str) -> Result:
                    if tool_stop is not None and tool_stop.is_set():
                        return Result(
                            Step(name=f"tool ({tool})", job=job, run=table.tools[tool],
                                 timeout=TOOL_TIMEOUT, title=f"{tool} for {job}"),
                            0, 0.0, "", skipped=True,
                        )
                    result = run_step(
                        Step(name=f"tool ({tool})", job=job, run=table.tools[tool],
                             timeout=TOOL_TIMEOUT, title=f"{tool} for {job}"),
                        env, tool_stop,
                    )
                    if tool_stop is not None and result.code is None and tool_stop.is_set():
                        print(f"::notice title=Step table::tool ({tool}) stopped: blocking step "
                              f"{red_name[0] if red_name else '?'} failed (fail-fast)", file=out)
                        result = Result(result.step, 0, result.seconds, result.output, skipped=True)
                    print_log(result, out)
                    return result

                tool_pool = ThreadPoolExecutor(max_workers=len(needed))
                tool_futures = {t: tool_pool.submit(make_tool_async, t) for t in needed}

            def _wait_step_tools(step: Step) -> str | None:
                if not step.needs or not tool_futures:
                    return None
                for t in step.needs:
                    tool_res = tool_futures[t].result()  # type: ignore[attr-defined]
                    if not tool_res.ok or tool_res.skipped:
                        return t
                return None

            def run_remote(step: Step) -> Result:
                failed_tool = _wait_step_tools(step)
                if failed_tool is not None:
                    print(f"::notice title=Step table::step {step.name} skipped: tool ({failed_tool}) did not complete",
                          file=out)
                    return Result(step, 0, 0.0, "", skipped=True)
                result = run_step(step, env, stop_remote)
                if result.code is None and stop_remote.is_set():
                    print(f"::notice title=Step table::step {step.name} stopped: blocking step "
                          f"{stop_name[0] if stop_name else '?'} failed", file=out)
                    result = Result(step, 0, result.seconds, result.output, skipped=True)
                print_log(result, out)
                if fail_fast and not result.ok and result.step.blocks and not red.is_set():
                    red_name.append(result.step.name)
                    red.set()
                stop_on_red(result)
                return result
            remote_pool = ThreadPoolExecutor(max_workers=len(remote)) if remote else None
            remote_runs = [remote_pool.submit(run_remote, s) for s in remote] if remote_pool else []
            with ThreadPoolExecutor(max_workers=max(limit, 1)) as pool:

                deferred_lock = threading.Lock()
                deferred_tree_cache: dict[str, object] = shared_tree_cache

                def check_deferred_reuse(step: Step) -> Result | None:
                    if store is None or not _step_built_inputs(step) or not reusable(step):
                        return None
                    with deferred_lock:
                        if step.name in keys:
                            return None
                    with deferred_lock:
                        bcache = deferred_tree_cache.setdefault("built_digest_cache", {})
                    bh = _built_inputs_digest(step, root, _digest_cache=bcache if isinstance(bcache, dict) else None)
                    if not bh:
                        return None
                    with deferred_lock:
                        if "files" not in deferred_tree_cache:
                            deferred_tree_cache["files"] = tracked_files(root)
                            deferred_tree_cache["tree"] = (
                                head_tree(root) if deferred_tree_cache["files"] is not None else None
                            )
                            deferred_tree_cache["blocks"] = (
                                job_blocks(root, env, (step.job,)) if deferred_tree_cache["files"] is not None else {}
                            )
                            deferred_tree_cache["index"] = (
                                TrackedFilesIndex(deferred_tree_cache["files"])
                                if deferred_tree_cache["files"] is not None
                                else None
                            )
                        d_files = deferred_tree_cache["files"]
                        d_tree = deferred_tree_cache["tree"]
                        d_blocks = deferred_tree_cache["blocks"]
                        d_index = deferred_tree_cache.get("index")
                    if d_files is None or d_tree is None:
                        return None
                    use_nodiff = bool(getattr(store, "nodiff_reuse", False))
                    use_clean = bool(getattr(store, "clean_reuse", False))
                    k = step_key(
                        step, table, d_files, d_tree,
                        None if ((use_nodiff and not step.reads_diff)
                                 or (use_clean and step.key != "diff" and _clean_head_tree_candidate(step)))
                        else paths,
                        env, d_blocks,
                        built_hashes=bh,
                        _index=d_index,
                    )
                    is_audit = audited(k, env)
                    with deferred_lock:
                        keys[step.name] = k
                    try:
                        hit = store.lookup(k, step.name, is_audit)
                    except Exception as err:
                        print(f"::warning title=Step results::deferred lookup for {step.name} failed ({err}); running step",
                              file=out)
                        return None
                    if not hit:
                        return None
                    if is_audit:
                        with deferred_lock:
                            audit.add(step.name)
                        print(f"Step {step.name}: a pass under its key ({hit.get('run_url', '?')}); audited, so it runs anyway.",
                              file=out)
                        return None
                    where = f"ran {hit.get('at', '?')} on {hit.get('runner') or '?'}, {hit.get('seconds', '?')} s"
                    return Result(step, 0, 0.0,
                                  f"Reused: this step's inputs (key {k[:16]}) passed in {hit.get('run_url', '?')} "
                                  f"({where}); it did not run again.", reused=hit.get("run_url") or "?")

                def run_and_print(step: Step) -> Result:
                    # fail_fast: once a blocking step is red the job is red and the re-run runs every step again,
                    # so a step not yet started would only spend the machine (253 of 493 linux runs were red on
                    # 11-28 and held 3835 of 6006 runner-min). A step already running stops too, as a remote wait
                    # does: #67181's linux job (141274038697) was red at 07:52:27 and held its runner to 07:57:09
                    # for guard-steps-reached, 4.7 of its 6 min.
                    if fail_fast and red.is_set() and not alone_on_red:
                        print(f"::notice title=Step table::step {step.name} skipped: blocking step "
                              f"{red_name[0]} failed (fail-fast)", file=out)
                        return Result(step, 0, 0.0, "", skipped=True)
                    failed_tool = _wait_step_tools(step)
                    if failed_tool is not None:
                        print(f"::notice title=Step table::step {step.name} skipped: tool ({failed_tool}) did not complete",
                              file=out)
                        return Result(step, 0, 0.0, "", skipped=True)
                    if fail_fast and red.is_set() and not alone_on_red:
                        print(f"::notice title=Step table::step {step.name} skipped: blocking step "
                              f"{red_name[0]} failed (fail-fast)", file=out)
                        return Result(step, 0, 0.0, "", skipped=True)
                    deferred_hit = check_deferred_reuse(step)
                    if deferred_hit is not None:
                        print_log(deferred_hit, out)
                        return deferred_hit
                    stop = red if fail_fast and not alone_on_red else None
                    result = run_step(step, env, stop)
                    if stop is not None and result.code is None and stop.is_set() and red_name \
                            and red_name[0] != step.name:
                        print(f"::notice title=Step table::step {step.name} stopped: blocking step "
                              f"{red_name[0]} failed (fail-fast)", file=out)
                        result = Result(step, 0, result.seconds, result.output, skipped=True)
                    print_log(result, out)
                    if contended and result.code is None and result.step.blocks and not step.alone:
                        return result  # judged after the batch: it may run again alone (contended_retries)
                    if fail_fast and not result.ok and result.step.blocks and not red.is_set():
                        red_name.append(result.step.name)
                        red.set()
                    stop_on_red(result)
                    return result
                # The remote steps (waits on the build fleet) started above, beside this batch: as `alone` steps the
                # compiles they wait on began only after every other step ended, and ended the linux job 10 to 25 min
                # after the batch (11-28/29; #66590, lane ci-wall-resource-signal).
                parallel = [s for s in local if not s.alone]
                contended = limit > 1 and len(parallel) > 1
                if overlap_tools:
                    # Dispatch tool-free steps first so worker slots stay busy while tools download.
                    parallel.sort(key=lambda s: (1 if s.needs else 0, s.timeout if fail_fast else 0))
                elif fail_fast:
                    # The cheap steps first, so the likeliest reds (guards, lints) come before a heavy step starts.
                    parallel.sort(key=lambda s: s.timeout)
                results += pool.map(run_and_print, parallel)
                if contended:
                    results = contended_retries(results, lambda s: run_step(s, env), out)
                    for r in results:
                        if r.code is None and r.step.blocks:
                            if fail_fast and not red.is_set():
                                red_name.append(r.step.name)
                                red.set()
                            stop_on_red(r)
            # An `alone` step takes the whole machine: it runs by itself, after the others, in table order.
            # Once a blocking step failed the job is red, and the re-run runs every step again: an alone step
            # (the long ones: 15 to 65 minutes) would only spend the machine, so it is skipped. `alone_on_red`
            # (the post-merge batch, which nothing re-runs) runs it anyway: it is that commit's only run of it.
            alone = [s for s in local if s.alone]
            # Not `red`: run_and_print reads that Event when it runs an alone step below.
            # The budget holds on a green job too: batch 46246862008 (11-29) had no blocking red before its alone
            # steps, so none was bounded and they ran one after another for 170 min (10:07Z to 12:57Z, past the
            # 120-minute CI_ALONE_BUDGET_MINUTES); its linux job held every later batch for 3 h 36 min.
            if alone_on_red and alone_deadline is not None and alone:
                # A turn of the order, so each alone step gets its run on a base whose budget fits only some.
                turn = alone_turn % len(alone)
                alone = alone[turn:] + alone[:turn]
            for s in alone:
                failed = next((r.step.name for r in results if not r.ok and r.step.blocks), None)
                if failed is None and stop_name:
                    failed = stop_name[0]  # a remote step's red: its result joins `results` at the end
                if failed is None and (not alone_on_red or alone_deadline is None):
                    results.append(run_and_print(s))
                    continue
                if failed is not None and not alone_on_red:
                    print(f"::notice title=Step table::step {s.name} skipped: blocking step {failed} failed",
                          file=out)
                    results.append(Result(s, 0, 0.0, "", skipped=True))
                    continue
                if alone_deadline is None:
                    results.append(run_and_print(s))
                    continue
                left = int(alone_deadline - time.time())
                why = f"blocking step {failed} failed" if failed is not None else "no blocking step failed yet"
                if left < ALONE_MIN_LEFT:
                    print(f"::notice title=Step table::step {s.name} skipped: {max(left, 0)} s of the job's budget "
                          f"left ({why}; a later run takes its turn)", file=out)
                    results.append(Result(s, 0, 0.0, "", skipped=True))
                    continue
                cut = left < s.timeout
                result = run_and_print(replace(s, timeout=left) if cut else s)
                result.step = s
                if cut and result.code is None:
                    print(f"::warning title=Step table::step {s.name} was cut at the job's budget after {left} s "
                          f"(its timeout is {s.timeout} s; {why}): no verdict, a later run "
                          f"takes its turn", file=out)
                    result = Result(s, 0, result.seconds, result.output, skipped=True)
                results.append(result)
            if remote_pool is not None:
                results += [f.result() for f in remote_runs]
                remote_pool.shutdown()
            if tool_pool is not None:
                results += [tool_futures[t].result() for t in needed]  # type: ignore[attr-defined]
                tool_pool.shutdown()
        if base_cache is not None and base_cache.is_dir():
            _remove_base_worktrees(root, base_cache)
    if store is not None:
        posts: list[tuple[str, str, str, float, bool]] = []
        for r in results:
            key = keys.get(r.step.name)
            if not key or r.reused or r.skipped or r.not_routed or r.code is None:
                continue
            if r.ok and not r.excused:
                posts.append((key, r.step.name, "pass", r.seconds, r.step.name in audit))
            elif r.ok and r.excused:
                if r.step.name in audit:
                    posts.append((key, r.step.name, "fail", r.seconds, True))
                    print(f"::warning title=Step results::step {r.step.name} was excused by the base during audit: "
                          f"a stored clean pass of the same inputs did not hold (the key is evicted)", file=out)
            elif r.step.name in audit:
                posts.append((key, r.step.name, "fail", r.seconds, True))
                print(f"::error title=Step results::step {r.step.name} failed its audit: a stored pass of the same "
                      f"inputs did not hold (the key is evicted)", file=out)
        _post_many(store, posts)
        if shadow:
            try:
                shadow_report(shadow, results, store, out)
            except Exception as err:  # a shadow is a measurement: it never fails the job
                print(f"::warning title=Step results::shadow report failed: {err}", file=out)
        if store.error:
            after = "nothing reused or stored" if not store.stored else f"{store.stored} result(s) stored anyway"
            print(f"::warning title=Step results::{store.url} {store.error}; {after}", file=out)
    return finish(results, job, out, strict=strict)


def finish(results: list[Result], job: str, out=sys.stdout, strict: bool = False) -> int:
    summary = report(results, job, out, logs=False)
    if os.environ.get("GITHUB_STEP_SUMMARY"):
        with open(os.environ["GITHUB_STEP_SUMMARY"], "a", encoding="utf-8") as f:
            f.write(summary)
    # STRICT (`step`): the one step's own verdict, a step that does not block included.
    return 1 if any(not r.ok and (r.step.blocks or strict) for r in results) else 0


def run_named_step(table: Table, name: str, out=sys.stdout, workers: int | None = None, root: Path = ROOT,
             system: str | None = None) -> int:
    """`step NAME`: the one step, as its job runs it, with its own verdict (the module's docs). 2: no such step, or
    its job runs on another OS (a Linux step on a Mac would say nothing about the Linux check)."""
    step = table.steps.get(name)
    if step is None:
        print(f"ci/run step: no step {name!r} in {TABLE.relative_to(ROOT)} at this commit", file=out)
        return 2
    if step.job in NO_MACHINE_JOBS:
        print(f"ci/run step: step {name} is in job {step.job}, which runs on no machine", file=out)
        return 2
    if step.workflow:
        print(f"ci/run step: step {name} runs in {step.workflow}, not through ci/run", file=out)
        return 2
    want = STEP_JOB_OS.get(step.job, "Linux")
    here = system or platform.system()
    if here != want:
        print(f"ci/run step: step {name} is in job {step.job}, which runs on {want}; this machine is {here}", file=out)
        return 2
    label = step.labels[0] if step.labels else None
    print(f"ci/run step: {name} (job {step.job}{', label ' + label if label else ''})", file=out, flush=True)
    return run_job(table, step.job, None, label, out=out, workers=workers, store=None, root=root,
                   alone_on_red=True, strict=True, named_step=name)


PRISM_CHECKOUT_INCLUDE_ENV = "PRISM_CHECKOUT_INCLUDE"
# Explicit opt-out knob (CI_PRISM_SPARSE_CHECKOUT=0|false|off|no -> fail-closed full checkout).
SPARSE_CHECKOUT_OPT_OUT_ENV = "CI_PRISM_SPARSE_CHECKOUT"
SPARSE_CHECKOUT_ALLOWED_JOBS = frozenset(("linux", "advisory"))
# Always required so `ci/run` (scripts/ci/ci_steps.py), ci/steps.toml + ci/steps.d/*, and setup helpers exist.
SPARSE_CHECKOUT_BASE_PREFIXES = ("ci", "scripts/ci")
SPARSE_CHECKOUT_MAX_PREFIXES = 64
SPARSE_CHECKOUT_MAX_BYTES = 4096
# Commands / markers indicating a step may read outside its declared inputs (diff/base checkout, workspace builds,
# repo-wide walkers, or nested ci_steps invocations) -> fail closed to full checkout.
_SPARSE_UNSAFE_RUN_MARKERS = (
    *_DIFF_READ_MARKERS,
    "new_red_only.sh",
    "git ",
    "affected_jobs.py",
    "ci_steps.py",
    "ci/run",
    "--root",
    "$PWD",
    "${PWD}",
    "cargo ",
    "xcodebuild",
    "swift ",
    "bun ",
    "npm ",
    "npx ",
    "pnpm ",
    "yarn ",
    "go ",
    "zig ",
    "make ",
    "cmake ",
    "find ",
)
_SHELL_OPS = frozenset(("&&", "||", ";", "|", "&", ">", ">>", "<", "2>&1", "1>&2"))
_PATH_EXT_OR_DIR_RE = re.compile(r"^[A-Za-z0-9_.][A-Za-z0-9_.*?\-\[\]/]*/[A-Za-z0-9_.*?\-\[\]/]*$")


@dataclass(frozen=True)
class SparseCheckoutPlan:
    """Result of planning PRISM_CHECKOUT_INCLUDE for a job's routed steps.

    Empty `include` means fail-closed full checkout. `yielded=True` means Rule #0 Yield-If-Set honored a
    caller-provided PRISM_CHECKOUT_INCLUDE verbatim (even when set to empty string).
    """
    prefixes: tuple[str, ...] = ()
    include: str = ""
    yielded: bool = False
    reason: str = ""


def validate_checkout_include_prefix(prefix: str) -> str | None:
    """Validate and normalize one repo-relative PRISM_CHECKOUT_INCLUDE prefix (aligned with fast-checkout's
    sanitize_checkout_include, plus strict rejection of glob metacharacters and ':'). Returns None when invalid."""
    if not isinstance(prefix, str) or not prefix:
        return None
    if prefix.startswith("/") or any(c in prefix for c in ("\\", ":", "*", "?", "[", "]", " ", "\t", "\r", "\n", "\x00")):
        return None
    if any(ord(c) < 0x20 or ord(c) == 0x7f for c in prefix):
        return None
    trimmed = prefix.rstrip("/")
    if not trimmed:
        return None
    if any(seg in ("", ".", "..") for seg in trimmed.split("/")):
        return None
    return trimmed


def sanitize_prism_checkout_include(raw: str) -> tuple[int, str]:
    """Validate a colon-separated PRISM_CHECKOUT_INCLUDE string (fail-closed -> (0, ''))."""
    if not isinstance(raw, str) or not raw:
        return 0, ""
    clean: list[str] = []
    seen: set[str] = set()
    for part in raw.split(":"):
        if not part:
            continue
        valid = validate_checkout_include_prefix(part)
        if valid is None:
            return 0, ""
        if valid not in seen:
            seen.add(valid)
            clean.append(valid)
    return (len(clean), ":".join(clean)) if clean else (0, "")


def _glob_to_checkout_prefix(glob: str) -> str | None:
    """Reduce a repo-relative input glob to its minimal valid literal directory/file prefix, or None (fail-closed)
    when the glob can match repo-root paths or starts with a wildcard (e.g. '**', '*.md', '**/*.sh')."""
    if not isinstance(glob, str) or not glob or glob.startswith(("/", "!")):
        return None
    wild = min((i for i, c in enumerate(glob) if c in "*?["), default=-1)
    if wild == -1:
        return validate_checkout_include_prefix(glob)
    head = glob[:wild]
    if not head:
        return None
    if head.endswith("/"):
        return validate_checkout_include_prefix(head)
    if "/" not in head:
        return None
    return validate_checkout_include_prefix(head.rsplit("/", 1)[0])


def minimize_checkout_prefixes(prefixes: Iterable[str]) -> tuple[str, ...] | None:
    """Return the minimal canonical sorted, ancestor-deduplicated tuple of validated prefixes, or None if any prefix
    is invalid. Uses exact path-segment ancestor checks (never string-order tricks broken by '-' < '/')."""
    valid: list[str] = []
    for raw in prefixes:
        clean = validate_checkout_include_prefix(raw)
        if clean is None:
            return None
        valid.append(clean)
    if not valid:
        return ()
    kept: list[str] = []
    kept_set: set[str] = set()
    for p in sorted(set(valid)):
        parts = p.split("/")
        if any("/".join(parts[:i]) in kept_set for i in range(1, len(parts))):
            continue
        kept.append(p)
        kept_set.add(p)
    return tuple(kept)


def _prefix_covers(prefixes: Iterable[str], path: str) -> bool:
    """Whether PATH (normalized repo-relative path) is covered by at least one prefix in PREFIXES."""
    clean = validate_checkout_include_prefix(path)
    if clean is None:
        return False
    return any(clean == p or clean.startswith(p + "/") for p in prefixes)


def _table_load_prefixes(table: Table) -> tuple[str, ...] | None:
    """Minimal prefixes needed for `ci/run` to load TABLE (ci/steps.toml, ci/steps.d, scripts/ci, and every
    `inputs_from` file or BUILT_INPUTS_SPARSE closure that `parse()` reads when loading the table)."""
    needed: list[str] = list(SPARSE_CHECKOUT_BASE_PREFIXES)
    needs_built = False
    for step in table.steps.values():
        if not step.inputs_from:
            continue
        if step.inputs_from in BUILT_INPUTS:
            needs_built = True
        else:
            valid = validate_checkout_include_prefix(step.inputs_from)
            if valid is None:
                return None
            needed.append(valid)
    if needs_built:
        for glob in BUILT_INPUTS_SPARSE:
            prefix = _glob_to_checkout_prefix(glob)
            if prefix is None:
                return None
            needed.append(prefix)
    return minimize_checkout_prefixes(needed)


def _extract_run_path_refs(run: str) -> tuple[list[str], list[str]] | None:
    """Extract (required_prefixes, invoked_py_scripts) referenced by STEP.run, or None (fail-closed) if STEP.run
    uses unsafe shell constructs, heredocs, dynamic `cd`, parent traversal (`..`), or unparseable syntax."""
    if not isinstance(run, str) or not run.strip():
        return None
    if "<<" in run or "`" in run or "$(" in run:
        return None
    refs: list[str] = []
    py_scripts: list[str] = []
    for raw_line in run.splitlines():
        line = raw_line.strip()
        if not line or line.startswith("#"):
            continue
        try:
            tokens = shlex.split(line, comments=True, posix=True)
        except ValueError:
            return None
        expect_cd = False
        for tok in tokens:
            if tok in _SHELL_OPS:
                expect_cd = False
                continue
            if expect_cd:
                expect_cd = False
                if tok.startswith(("/", "-", "$", "~")) or ".." in tok.split("/"):
                    return None
                clean_cd = validate_checkout_include_prefix(tok)
                if clean_cd is None:
                    return None
                refs.append(clean_cd)
                continue
            if tok == "cd":
                expect_cd = True
                continue
            if tok.startswith(("-", "/", "$", "~")) or "://" in tok:
                continue
            # Env assignment `KEY=VAL`: skip unless it looks like a relative path assignment containing '..'.
            if "=" in tok and not tok.startswith("="):
                lhs, rhs = tok.split("=", 1)
                if re.fullmatch(r"[A-Za-z_][A-Za-z0-9_]*", lhs):
                    if ".." in rhs.split("/"):
                        return None
                    continue
            if "/" not in tok:
                continue
            if ".." in tok.split("/"):
                return None
            if not _PATH_EXT_OR_DIR_RE.match(tok):
                return None
            prefix = _glob_to_checkout_prefix(tok)
            if prefix is None:
                return None
            refs.append(prefix)
            if tok.endswith(".py") and not any(c in tok for c in "*?["):
                py_scripts.append(prefix)
        if expect_cd:
            return None
    return refs, py_scripts


def _verify_python_imports_covered(root: Path, py_scripts: Iterable[str], prefixes: tuple[str, ...]) -> str | None:
    """Fail-closed static check: when ROOT holds an invoked Python script, verify every repo-local module it
    statically imports (from its own directory, scripts/ci, tests, or repo root) is covered by PREFIXES.
    Returns None when verified, else a failure reason."""
    search_bases = (Path("scripts/ci"), Path("tests"), Path("scripts/cmux-next"), Path("."))
    for rel in py_scripts:
        script_path = root / rel
        if not script_path.is_file():
            return f"invoked script {rel} missing in root"
        try:
            tree = ast.parse(script_path.read_text(encoding="utf-8"), filename=rel)
        except (OSError, UnicodeDecodeError, SyntaxError) as err:
            return f"could not parse {rel}: {type(err).__name__}"
        script_dir = Path(rel).parent
        candidate_roots = (script_dir, *search_bases)
        imported_modules: set[str] = set()
        for node in ast.walk(tree):
            if isinstance(node, ast.Import):
                for alias in node.names:
                    imported_modules.add(alias.name)
            elif isinstance(node, ast.ImportFrom):
                if node.level > 0:
                    # Relative import inside the script's package directory
                    base = script_dir
                    for _ in range(node.level - 1):
                        base = base.parent
                    if node.module:
                        rel_mod = (base / Path(*node.module.split("."))).as_posix()
                        for cand in (f"{rel_mod}.py", f"{rel_mod}/__init__.py"):
                            if (root / cand).is_file() and not _prefix_covers(prefixes, cand):
                                return f"{rel} imports {cand} outside sparse prefixes"
                elif node.module:
                    imported_modules.add(node.module)
        for mod in imported_modules:
            parts = mod.split(".")
            for base in candidate_roots:
                rel_base = (base / Path(*parts)).as_posix() if str(base) != "." else "/".join(parts)
                for cand in (f"{rel_base}.py", f"{rel_base}/__init__.py"):
                    if (root / cand).is_file() and not _prefix_covers(prefixes, cand):
                        return f"{rel} statically imports {cand} outside sparse prefixes"
    return None


def _step_sparse_prefixes(step: Step) -> tuple[tuple[str, ...] | None, list[str], str]:
    """Derive exact minimal prefixes for one self-contained narrow STEP, or (None, [], reason) to fail closed."""
    if step.workflow:
        return None, [], f"step {step.name}: workflow-backed step"
    if step.job not in SPARSE_CHECKOUT_ALLOWED_JOBS:
        return None, [], f"step {step.name}: unsupported job {step.job!r}"
    if step.inputs_from in BUILT_INPUTS:
        return None, [], f"step {step.name}: dynamic BUILT_INPUTS ({step.inputs_from})"
    if step.needs:
        return None, [], f"step {step.name}: needs external tools {list(step.needs)}"
    if not step.inputs:
        return None, [], f"step {step.name}: empty inputs (unbounded)"
    for marker in _SPARSE_UNSAFE_RUN_MARKERS:
        if marker in step.run:
            return None, [], f"step {step.name}: run contains unsafe/repo-wide marker {marker!r}"
    prefixes: list[str] = []
    for glob in step.inputs:
        prefix = _glob_to_checkout_prefix(glob)
        if prefix is None:
            return None, [], f"step {step.name}: unbounded or invalid input glob {glob!r}"
        prefixes.append(prefix)
    extracted = _extract_run_path_refs(step.run)
    if extracted is None:
        return None, [], f"step {step.name}: run command has dynamic/unverifiable shell paths"
    run_refs, py_scripts = extracted
    step_minimal = minimize_checkout_prefixes(prefixes)
    if step_minimal is None:
        return None, [], f"step {step.name}: invalid prefix set"
    # Every path referenced in step.run must already be covered by the step's declared inputs or base ci/scripts/ci.
    step_and_base = minimize_checkout_prefixes((*SPARSE_CHECKOUT_BASE_PREFIXES, *step_minimal))
    if step_and_base is None:
        return None, [], f"step {step.name}: invalid combined prefix set"
    for ref in run_refs:
        if not _prefix_covers(step_and_base, ref):
            return None, [], f"step {step.name}: run references {ref!r} outside declared inputs"
    return step_minimal, py_scripts, "ok"


def plan_prism_checkout_include(
    table: Table,
    job: str,
    paths: list[str] | None,
    *,
    label: str | None = None,
    pr_scope: bool = False,
    tier: str = "full",
    only: list[str] | None = None,
    shard: tuple[int, int] | None = None,
    env: Mapping[str, str] | None = None,
    root: Path | None = None,
    steps_toml_diff: StepsTomlDiff | None = None,
) -> SparseCheckoutPlan:
    """Derive a sound, minimal, fail-closed `PRISM_CHECKOUT_INCLUDE` value for JOB's routed steps.

    - Rule #0 (Yield-If-Set): if `PRISM_CHECKOUT_INCLUDE` is already present in `env` (even empty), yield verbatim
      and never override it.
    - Explicit opt-out: `CI_PRISM_SPARSE_CHECKOUT=0|false|off|no` returns empty (full checkout).
    - Fail-closed: any unsupported job, unknown diff, dynamic/unbounded step input, external tool dependency,
      unsafe/repo-wide run command, uncovered run path or Python static import, or size/count limit returns empty
      (full checkout) with an explanatory reason.
    """
    try:
        if env is not None and PRISM_CHECKOUT_INCLUDE_ENV in env:
            return SparseCheckoutPlan(
                prefixes=(),
                include=env[PRISM_CHECKOUT_INCLUDE_ENV],
                yielded=True,
                reason="yielded: PRISM_CHECKOUT_INCLUDE already set",
            )
        if env is not None and env.get(SPARSE_CHECKOUT_OPT_OUT_ENV, "1").strip().lower() in ("0", "false", "off", "no"):
            return SparseCheckoutPlan(
                prefixes=(),
                include="",
                yielded=False,
                reason=f"disabled: {SPARSE_CHECKOUT_OPT_OUT_ENV} opt-out",
            )
        if job not in SPARSE_CHECKOUT_ALLOWED_JOBS:
            return SparseCheckoutPlan(reason=f"unsupported job {job!r}")
        if paths is None and not only:
            return SparseCheckoutPlan(reason="unknown diff (paths is None)")
        base_prefixes = _table_load_prefixes(table)
        if base_prefixes is None:
            return SparseCheckoutPlan(reason="table load closure could not be bounded")
        names = route(table, paths, label, pr_scope=pr_scope, tier=tier, steps_toml_diff=steps_toml_diff).get(job, [])
        if shard is not None:
            index, count = shard
            owner = shard_of(table, job, count)
            names = [n for n in names if owner.get(n) == index]
        if only:
            names = [n for n in names if n in only]
        steps = [table.steps[n] for n in names]
        collected: list[str] = list(base_prefixes)
        all_py_scripts: list[str] = []
        all_run_refs: list[str] = []
        for step in steps:
            step_prefixes, py_scripts, why = _step_sparse_prefixes(step)
            if step_prefixes is None:
                return SparseCheckoutPlan(reason=why)
            collected.extend(step_prefixes)
            all_py_scripts.extend(py_scripts)
            extracted = _extract_run_path_refs(step.run)
            if extracted is None:
                return SparseCheckoutPlan(reason=f"step {step.name}: re-verification of run paths failed")
            all_run_refs.extend(extracted[0])
        minimal = minimize_checkout_prefixes(collected)
        if not minimal:
            return SparseCheckoutPlan(reason="prefix minimization produced invalid or empty set")
        if len(minimal) > SPARSE_CHECKOUT_MAX_PREFIXES:
            return SparseCheckoutPlan(reason=f"prefix count {len(minimal)} exceeds cap {SPARSE_CHECKOUT_MAX_PREFIXES}")
        joined = ":".join(minimal)
        if len(joined.encode("utf-8")) > SPARSE_CHECKOUT_MAX_BYTES:
            return SparseCheckoutPlan(reason=f"serialized length exceeds {SPARSE_CHECKOUT_MAX_BYTES} bytes")
        # Final fail-closed verification: sanitize round-trip + coverage of every required prefix & run reference.
        count_ok, sanitized = sanitize_prism_checkout_include(joined)
        if count_ok != len(minimal) or sanitized != joined:
            return SparseCheckoutPlan(reason="sanitize_prism_checkout_include round-trip failed")
        for req in (*base_prefixes, *all_run_refs):
            if not _prefix_covers(minimal, req):
                return SparseCheckoutPlan(reason=f"final verification failed: {req!r} not covered")
        if root is not None and all_py_scripts:
            import_err = _verify_python_imports_covered(root, all_py_scripts, minimal)
            if import_err is not None:
                return SparseCheckoutPlan(reason=f"import verification failed: {import_err}")
        return SparseCheckoutPlan(prefixes=minimal, include=joined, yielded=False, reason="ok")
    except Exception as err:  # noqa: BLE001 - fail-closed on any unexpected planner error
        return SparseCheckoutPlan(reason=f"planner error: {type(err).__name__}: {err}")


def read_paths(path: str | None) -> list[str] | None:
    if not path:
        return None
    try:
        text = Path(path).read_text(encoding="utf-8")
    except (OSError, UnicodeDecodeError):
        return None
    # `git diff -z` ends each path with a NUL and quotes none; a list with no NUL is one path a line.
    return [p for p in (text.split("\0") if "\0" in text else text.splitlines()) if p]


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--table", default=str(TABLE))
    sub = parser.add_subparsers(dest="command", required=True)
    r = sub.add_parser("route")
    r.add_argument("--paths-file")
    r.add_argument("--pr-scope", action="store_true", help="route by named inputs only (see the module's docs)")
    r.add_argument("--tier", choices=RUN_TIERS, default="full",
                   help="pr: leave the steps marked `tier = \"push\"` to the push tier; push: leave out only those marked "
                        "`tier = \"full\"`; full (default): every routed step")
    ci_inc = sub.add_parser(
        "checkout-include",
        help="derive a sound, fail-closed PRISM_CHECKOUT_INCLUDE sparse prefix list for a job's routed steps",
    )
    ci_inc.add_argument("--job", required=True)
    ci_inc.add_argument("--paths-file")
    ci_inc.add_argument("--label", default="")
    ci_inc.add_argument("--only", default="")
    ci_inc.add_argument("--pr-scope", action="store_true")
    ci_inc.add_argument("--tier", choices=RUN_TIERS, default="full")
    ci_inc.add_argument("--shard", default=os.environ.get("CI_RUN_SHARD", ""))
    ci_inc.add_argument("--verify-root", action="store_true",
                        help="also statically verify Python imports of invoked scripts against the current checkout")
    ci_inc.add_argument("--json", action="store_true", help="emit plan details as JSON")
    one = sub.add_parser("step", help="run one step by name here and exit with its verdict (the module's docs)")
    one.add_argument("name")
    one.add_argument("--workers", type=int, default=0)
    x = sub.add_parser("run")
    x.add_argument("--job", required=True)
    x.add_argument("--paths-file")
    x.add_argument("--label", default="", help="the label of a labeled or unlabeled event; empty for other events")
    x.add_argument("--workers", type=int, default=0, help="steps at once (default: the machine's CPUs)")
    x.add_argument("--tier", choices=RUN_TIERS, default="full",
                   help="pr: leave the steps marked `tier = \"push\"` to the push tier; push: leave out only those marked "
                        "`tier = \"full\"`; full (default): every routed step")
    x.add_argument("--only", default="", help="run only these routed steps (comma or space separated); empty: all")
    x.add_argument("--only-land-gates", action="store_true",
                   help="compute controller_land_gates(table, paths) in the same table load and run only those steps")
    x.add_argument("--land-gates-names-out", default="",
                   help="with --only-land-gates, write the space-separated routed step names to this file")
    x.add_argument("--tools-only", action="store_true",
                   help="run the job's setup and the tools its routed steps need, then no step (a cache warm)")
    x.add_argument("--pr-scope", action="store_true",
                   help="a pull request's route: a step reached only by a whole-directory input or the pipeline's own "
                        "files is left to the post-merge batch")
    x.add_argument("--alone-on-red", action="store_true", default=os.environ.get("CI_RUN_ALONE_ON_RED") == "1",
                   help="run the `alone` steps even after a blocking step failed (the post-merge batch: no re-run); "
                        "CI_RUN_ALONE_ON_RED=1 says the same")
    x.add_argument("--alone-deadline", type=float, default=float(os.environ.get("CI_ALONE_DEADLINE") or 0) or None,
                   help="with --alone-on-red, red or green: the Unix time the alone steps must have ended by "
                        "(CI_ALONE_DEADLINE)")
    x.add_argument("--alone-turn", type=int, default=int(os.environ.get("CI_ALONE_TURN") or 0),
                   help="with --alone-deadline: which alone step starts first, rotating (CI_ALONE_TURN)")
    x.add_argument("--fail-fast", action="store_true", default=os.environ.get("CI_RUN_FAIL_FAST") == "1",
                   help="after a blocking step fails, start no further step (running ones finish); "
                        "CI_RUN_FAIL_FAST=1 says the same")
    x.add_argument("--shard", default=os.environ.get("CI_RUN_SHARD", ""),
                   help="I/N: run only shard I of the job's steps split N ways by bound (CI_RUN_SHARD; see shard_of)")
    args = parser.parse_args(argv)
    table = load(Path(args.table))
    paths = read_paths(getattr(args, "paths_file", None))
    if args.command == "route":
        print(json.dumps(route(table, paths, pr_scope=args.pr_scope, tier=args.tier), indent=1, sort_keys=True))
        return 0
    if args.command == "checkout-include":
        if args.job not in table.jobs:
            parser.error(f"--job {args.job!r} is not one of {sorted(table.jobs)}")
        try:
            shard = parse_shard(args.shard)
        except ValueError as err:
            parser.error(str(err))
        plan = plan_prism_checkout_include(
            table,
            args.job,
            paths,
            label=args.label or None,
            pr_scope=args.pr_scope,
            tier=args.tier,
            only=parse_only(args.only),
            shard=shard,
            env=os.environ,
            root=Path.cwd() if args.verify_root else None,
        )
        if args.json:
            print(json.dumps(
                {"include": plan.include, "prefixes": list(plan.prefixes), "yielded": plan.yielded, "reason": plan.reason},
                sort_keys=True,
            ))
        else:
            print(plan.include)
        return 0
    if args.command == "step":
        return run_named_step(table, args.name, workers=args.workers or None, root=Path.cwd())
    if args.job not in table.jobs:
        parser.error(f"--job {args.job!r} is not one of {sorted(table.jobs)}")
    try:
        shard = parse_shard(args.shard)
    except ValueError as err:
        parser.error(str(err))
    # The shard is this run's alone: a step's own `ci/run` (a test of the runner) would read it and split its job too
    # (batch 46332777249: tooling-tests-5 lost the steps of its fixture job to "Shard 1/6").
    os.environ.pop("CI_RUN_SHARD", None)
    # A routed run names no step, even when a step run by name starts it (a test of the runner).
    os.environ.pop("CI_STEP_NAMED", None)
    if args.only_land_gates:
        only_steps = controller_land_gates(table, paths)
        print(f"routed land_gate steps: {' '.join(only_steps) if only_steps else 'none'}", flush=True)
        if args.land_gates_names_out:
            Path(args.land_gates_names_out).write_text(" ".join(only_steps) + "\n", encoding="utf-8")
        if not only_steps:
            return 0
    else:
        only_steps = parse_only(args.only)
    # A label event runs only the steps that name the label: those read the event, so none is reused.
    store = None if args.label or args.tools_only else StepResults.from_env(dict(os.environ))
    return run_job(table, args.job, paths, args.label or None, workers=args.workers or None,
                   only=only_steps, store=store, root=Path.cwd(), pr_scope=args.pr_scope, tier=args.tier,
                   tools_only=args.tools_only, alone_on_red=args.alone_on_red,
                   alone_deadline=args.alone_deadline, alone_turn=args.alone_turn, fail_fast=args.fail_fast,
                   shard=shard)


if __name__ == "__main__":
    sys.exit(main())

