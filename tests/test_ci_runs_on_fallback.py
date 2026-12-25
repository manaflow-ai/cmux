#!/usr/bin/env python3
"""No job waits on one reserved machine, and no compile route evicts another's run.

Leo's rule (2026-10-24): every reservation, a label only one host serves, has a
fallback within minutes, and "a CI test fails on a runs-on that can resolve to a
single-host label with no fallback". Until this file, the only such check was
tests/test_ci_nightly_off_blacksmith.py, and it reads nightly workflows only, so a
single-host label anywhere else (a PR compile, a side lane) went unchecked.

This guard covers every workflow:
- a runs-on never names one machine literally (a glaeda-runner-* label, a mini's
  host name);
- a runs-on that reads a single-host variable (vars.*_TRUSTED_RUNNER) always has a
  later `||` alternative, so an unset or retired host falls through to a pool;
- a compile or fallback job's concurrency group never evicts another head's run.
  GitHub keeps one pending run per group and cancels the older pending one when a
  newer run queues, whatever cancel-in-progress says. So a group shared by
  unrelated heads cancels a fallback compile before it gets a runner: on
  2026-10-26 the private shadow Release compile's single group cancelled about
  forty dispatches in 13 minutes, nx-chat's two fallback compiles among them,
  each with 0 jobs. The group must be keyed per pull request, commit, run or
  branch ref. cancel-in-progress is allowed only where the key is the pull
  request or the ref, where the cancelled run is a superseded head;
- no runs-on lands on blacksmith-12vcpu-macos-26 when every picker before it
  answers nothing. That label started no job from about 02:11Z on 2026-10-28
  (and for hours on 10-20 and 10-26) while 61 cmux jobs queued on it; GitHub
  never moves a queued job. A job may still take 12 vCPU from a picker that
  skips a stalled label (next_macos_cascade.py, simple_pool_picker.py,
  nightly_sign_runner.py), never as its literal last resort. A variable naming
  12 vCPU is checked where its value is known, by ci-repo-variables.yml.
"""

from __future__ import annotations

import copy
import functools
import json
import importlib.util
import re
import sys
import tempfile
import unittest
from pathlib import Path

import yaml

_SAFE_LOADER = getattr(yaml, "CSafeLoader", yaml.SafeLoader)

ROOT = Path(__file__).resolve().parents[1]
WORKFLOWS = ROOT / ".github" / "workflows"
sys.path.insert(0, str(Path(__file__).resolve().parent))

import runs_on_labels  # noqa: E402
import workflow_jobs  # noqa: E402
sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts" / "ci"))
import gh_expressions  # noqa: E402  (finds each ${{ }}: a regex cuts at a }} in a string)

# Blacksmith's 12 vCPU macOS 26 label: 5 slots, and stalled for hours on 2026-10-20, -26 and -28.
LARGE_MAC = "blacksmith-12vcpu-macos-26"
# What a picker job, an input or a matrix leg gives a runs-on; '' when the picker answered nothing.
PICKER_CONTEXTS = ("needs", "inputs", "steps", "matrix", "env", "jobs", "strategy")
# Jobs that keep the label as their literal last resort, and why. None today: the keyed signing jobs read a
# stall-aware picker since cmux#27066. A new entry needs a reason; one no job needs any more fails the test.
LARGE_MAC_LAST_RESORT: dict[str, str] = {}
# Jobs that must run on one machine, and why. Each needs a declared outcome when that machine is away
# (nightly_terminal_labels in .github/single-host-fallbacks.json); one no job needs any more fails the test.
# None today: the macOS VM matrix left lead-mac-2 for a pool of VM hosts with a fallback per major (2026-12-04,
# docs/ci/nightly-workflow-notes/2026-12-04-macos-matrix-pool.md; Leo: "A host problem why dont we move them to more
# macs too?").
ONE_MACHINE_BY_DESIGN: dict[str, str] = {}
# Jobs only one owned GUI or session pool can run, and why: "file job" -> (label, reason). Such a job may wait on that
# pool on every attempt, but asks for exactly that label, and the label stays in LIVE_LABELS (a live runner is behind
# each one). An entry its job no longer needs fails the test (only_pool_problems()).
ONLY_POOL_BY_DESIGN: dict[str, tuple[str, str]] = {
    "stable-next.yml smoke-27": (
        "mac-gui-std",
        "cmux#88815: it needs macOS 27 and a GUI session, and no other pool promises both; two release runs that left "
        "the pool on a re-run met macOS 26.5.2 (50979131975) and a Mac without a session (50669496231)"),
}
LIVE_LABELS = ROOT / ".github" / "live-runner-labels.txt"

# One machine: a per-runner glaeda label, or a mini or perf host's name.
SINGLE_HOST = re.compile(
    r"\b(?:glaeda-runner-[a-z0-9][a-z0-9-]*|cmux\d+s?(?:-perf)?|cmuxs-mac-mini-\d+|cmux-austin-mini-\d+"
    r"|lead-mac)\b",
    re.IGNORECASE,
)
# A repository variable naming one trusted runner (vars.CI_NIGHTLY_TRUSTED_RUNNER and the like).
SINGLE_HOST_VAR = re.compile(r"\bvars\.([A-Z0-9_]*TRUSTED_RUNNER)\b")
# What may follow a single-host variable as its fallback: `||` then a non-empty label literal, or a variable
# that is not another single-host one. A configured variable naming a dead host still never falls through;
# the controller's fall-through and the queue rescue cover that at run time.
POOL_FALLBACK = re.compile(r"\|\|\s*(?:'[^'\s]+'|vars\.(?![A-Z0-9_]*TRUSTED_RUNNER\b)[A-Z0-9_]+|fromJSON\(vars\.RUNNER_POOLS\)\.[A-Za-z0-9_]+)")
# Declared pool members are unconditional fallbacks just like their former
# literal labels.
POOL_REFERENCE = re.compile(r"fromJSON\(vars\.RUNNER_POOLS\)\.[A-Za-z0-9_]+")
# A reserved slot's placement output: the DEV compile slot (side_lane_placement.fresh_route(), one side instance
# per opted-in mini, glaeda#1628, for the compiles a feed's freshness waits on). It names a label only while that slot is idle, and
# the runs-on alternative that reads it must check it is set, then fall through to a later pool literal, so a busy,
# unregistered or unread slot never holds a feed's compile.
RESERVED_OUTPUT = re.compile(r"needs\.[\w-]+\.outputs\.(fresh_runner)\b")
# Runner variables that name an owned, reserved or otherwise single-host route.
# A terminal value from any of these is a dead-end queue when its listener is
# offline; every one needs a later pool fallback in the same runs-on chain.
RESERVED_RUNNER_VARIABLES = (
    "vars.CI_SIDE_LANE_RUNNER", "vars.CI_LIGHT_LANE_RUNNER", "vars.CI_FAST_LANE_RUNNER",
    "vars.CI_SESSION_LANE_RUNNER", "vars.CI_NIGHTLY_NEXT_BUILD_RUNNER",
    "vars.CI_DEV_COMPILE_RUNNER", "vars.CI_NIGHTLY_TRUSTED_RUNNER",
    "vars.CI_NIGHTLY_NEXT_TRUSTED_RUNNER", "vars.CI_IOS_INTERNAL_RUNNER",
)
# An owned GUI or session label: one console-token or logged-in-session queue per pool, a single pool with no
# second member (glaeda_fleet_labels.gui_label(), session_label()). GitHub never moves a job queued on it.
# RFD 0185 (#61222): the unified mac-gui and mac-session labels name the same owned role pools.
OWNED_ROLE_LABEL = re.compile(r"'(glaeda-(?:[a-z]+-)*?(?:gui|session)-[a-z0-9.-]+|mac-(?:gui|session)(?:-[a-z0-9.-]+)?)'")
# A placement's role route and the health-checked overflow that must sit beside it (side_lane_placement.py).
ROLE_OUTPUT = re.compile(r"needs\.([\w-]+)\.outputs\.(?:gui_runner|session_runner)\b")
RESCUE = WORKFLOWS / "ci-owned-pool-rescue.yml"
# A session label (glaeda-session-<class>-xcode-<v>, pr_runner_pool.session_label()) and a variable naming one
# (vars.CI_SESSION_LANE_RUNNER; a switch like vars.CI_SESSION_LABEL names no label). A runs-on takes one only
# from a placement output that role_room() judged.
SESSION_LITERAL = re.compile(r"'(glaeda-(?:[a-z]+-)*?session-[a-z0-9.-]+)'")
SESSION_VARIABLE = re.compile(r"\bvars\.([A-Z0-9_]*SESSION[A-Z0-9_]*RUNNER[A-Z0-9_]*)\b")
SESSION_LANE_GUARD = re.compile(r"needs\.[\w-]+\.outputs\.session_lane_runner\s*!=\s*''")
# A job that compiles, or is a fallback route for one.
COMPILE_OR_FALLBACK = re.compile(r"compile|fallback", re.IGNORECASE)
# Keys that scope a group to one pull request, commit, run or branch, as whole identifiers
# (github.ref_type or inputs.profile are no key).
HEAD_KEY = re.compile(r"(?<![\w.])(?:github\.(?:run_id|sha|head_ref|ref|ref_name)|[\w.]*\.head_sha|[\w.]*\.head\.sha"
                      r"|inputs\.(?:sha|pr)|[\w.]*\.pull_request\.number|github\.event\.number)(?![\w.])")
# Keys under which a cancel only ever hits a superseded head of the same pull request or branch, or the same
# run (a group per run holds no other run).
SUPERSEDE_KEY = re.compile(r"(?<![\w.])(?:github\.(?:head_ref|ref|ref_name|run_id)|inputs\.pr|[\w.]*\.pull_request\.number"
                           r"|github\.event\.number)(?![\w.])")
# An alternative taken only on one named branch (`github.ref == 'refs/heads/main' && 'main'`) is a group per
# branch tip, like a github.ref key: a newer tip of that branch is what replaces its pending run.
PINNED_REF = re.compile(r"github\.(?:ref|ref_name)\s*==\s*'[^']+'")
EXPRESSION = gh_expressions.EXPRESSION


def unwrap(text: str) -> str:
    """`text` without whitespace and enclosing parentheses, `((a))` -> `a`."""
    text = text.strip()
    while wrapped(text):
        text = text[1:-1].strip()
    return text


def unconditional(alternative: str) -> bool:
    """Whether an `||` alternative always yields a runner label: a non-empty label literal, or a group one of
    whose own alternatives does. A variable may be unset, and a conjunction may be false."""
    alternative = unwrap(alternative)
    alternatives = split_top(alternative, "||")
    if len(alternatives) > 1:
        return any(unconditional(part) for part in alternatives)
    return (re.fullmatch(r"'[^'\s]+'", alternative) is not None
            or POOL_REFERENCE.fullmatch(alternative) is not None)


def terminal_reserved(expression: str, variable: str) -> bool:
    """Whether the final value of a runs-on chain is a reserved label variable.

    A variable in a guarded preference is safe only when a later alternative
    names a pool. If the final ``||``/``&&`` value is the reserved variable,
    an offline or non-listening reservation leaves GitHub with one dead queue.
    Keep this structural check independent of the particular runner class so
    newly added reserved labels cannot bypass the no-single-host rule.
    """
    text = unwrap(expression)
    alternatives = split_top(text, "||")
    if len(alternatives) > 1:
        return terminal_reserved(alternatives[-1], variable)
    operands = split_top(text, "&&")
    if len(operands) > 1:
        return terminal_reserved(operands[-1], variable)
    return text.strip() == variable


def conjuncts(text: str) -> list[str]:
    """The `&&` terms of `text`, with parenthesized conjunctions flattened: `a && (b && c)` -> [a, b, c].
    A parenthesized term holding an `||` stays one term."""
    terms = []
    for term in split_top(unwrap(text), "&&"):
        term = unwrap(term)
        nested = split_top(term, "&&")
        terms += conjuncts(term) if len(nested) > 1 and len(split_top(term, "||")) == 1 else [term]
    return terms


def reserved_unsafe(expression: str, falls_through: bool = False) -> list[str]:
    """The reserved-slot reads in `expression` that are not a guarded preference with a fallback.

    An alternative that reads a reserved output must be `... && OUT != '' && OUT`: it yields the slot only when
    one is set, and nothing else. Some later alternative, at its own level or an enclosing one
    (`falls_through`), must always yield a label, so an empty slot never leaves the job without a runner.
    """
    found = []
    alternatives = split_top(unwrap(expression), "||")
    for index, alternative in enumerate(alternatives):
        if not RESERVED_OUTPUT.search(alternative):
            continue
        tail = falls_through or any(unconditional(later) for later in alternatives[index + 1:])
        inner = unwrap(alternative)
        if len(split_top(inner, "||")) > 1:
            found += reserved_unsafe(inner, tail)
            continue
        terms = conjuncts(inner)
        for name in dict.fromkeys(match.group(0) for match in RESERVED_OUTPUT.finditer(inner)):
            guarded = any(re.fullmatch(re.escape(name) + r"\s*!=\s*''", term) for term in terms[:-1])
            if not (guarded and terms[-1] == name and tail):
                found.append(name)
    return found


@functools.lru_cache(maxsize=4096)
def _split_top_cached(text: str, operator: str) -> tuple[str, ...]:
    """`text` split on `operator` outside parentheses and quotes."""
    parts, depth, quoted, start, index = [], 0, False, 0, 0
    while index < len(text):
        char = text[index]
        if char == "'":
            quoted = not quoted
        elif not quoted and char == "(":
            depth += 1
        elif not quoted and char == ")":
            depth -= 1
        elif not quoted and depth == 0 and text.startswith(operator, index):
            parts.append(text[start:index])
            index += len(operator)
            start = index
            continue
        index += 1
    parts.append(text[start:])
    return tuple(parts)


def split_top(text: str, operator: str) -> list[str]:
    """`text` split on `operator` outside parentheses and quotes."""
    return list(_split_top_cached(text, operator))


def wrapped(text: str) -> bool:
    """Whether `text` is one parenthesized expression, `( ... )`."""
    return text.startswith("(") and text.endswith(")") and len(split_top(text[1:-1], ")(")) == 1 and \
        _closes_at_end(text)


def _closes_at_end(text: str) -> bool:
    depth, quoted = 0, False
    for index, char in enumerate(text):
        if char == "'":
            quoted = not quoted
        elif not quoted and char == "(":
            depth += 1
        elif not quoted and char == ")":
            depth -= 1
            if depth == 0 and index != len(text) - 1:
                return False
    return depth == 0


def always_keyed(expression: str, key: re.Pattern, falls_through: bool = False) -> bool:
    """Whether every value `expression` (one GitHub expression) can take carries `key`.

    An `||` holds when each alternative does; every alternative but the last falls through to the next when
    its value is falsy. An `&&` chain's value is its last operand, or a falsy operand when it is not the
    last alternative; so a chain holds only where it falls through, and then when a positive
    `github.ref == '<ref>'` operand pins it to one branch (a group per branch tip, like a ref key) or its
    last operand holds. format() holds when an argument its format string interpolates always does; a
    context path holds when it is the key; any other value (a literal, a comparison, a negation, another
    function) does not.
    """
    text = expression.strip()
    while wrapped(text):
        text = text[1:-1].strip()
    alternatives = split_top(text, "||")
    if len(alternatives) > 1:
        return all(always_keyed(alternative, key, index < len(alternatives) - 1 or falls_through)
                   for index, alternative in enumerate(alternatives))
    operands = split_top(text, "&&")
    if len(operands) > 1:
        return falls_through and (any(PINNED_REF.fullmatch(operand.strip()) for operand in operands[:-1])
                                  or always_keyed(operands[-1], key))
    call = re.fullmatch(r"format\s*\((.*)\)", text, re.DOTALL)
    if call and _closes_at_end(text[text.index("("):]):
        arguments = split_top(call.group(1), ",")
        used = {int(index) for index in re.findall(r"\{(\d+)\}", arguments[0])}
        return any(always_keyed(argument, key) for index, argument in enumerate(arguments[1:]) if index in used)
    return bool(re.fullmatch(r"[\w.]+", text)) and bool(key.fullmatch(text))


def keyed(group: str, key: re.Pattern) -> bool:
    """Whether every value `group` can take carries `key` (always_keyed() over one of its expressions)."""
    return any(always_keyed(body, key) for body in EXPRESSION.findall(group))


# Groups shared across heads on purpose, each with why no fallback compile waits in it.
SHARED_GROUP_ALLOWED = {
    # Branch-tip only (a dispatch, or a post-merge batch call keyed by its commit and job): each run compiles the
    # change since the last verified commit, so a newer tip that evicts a pending one covers its commits too.
    ("cmux-next-tip-test-compile.yml",
     "cmux-next-tip-test-compile${{ inputs.sha && format('-{0}-{1}', inputs.sha, inputs.only) || '' }}"
     # #61726: a call also keys by its caller run, so a confirm round's same-commit calls stop evicting each other.
     "${{ inputs.sha && format('-call-{0}', github.run_id) || '' }}"),
    # The same for the head compile check: each push run checks the change since the last commit it verified, and a
    # replay (a dispatch with a head) is keyed by that head.
    ("cmux-next-head-compile.yml",
     "cmux-next-head-compile${{ inputs.head && format('-replay-{0}', inputs.head) || '' }}"),
    # Dispatch-only, at the feat-cmux-next tip (main's screen-stream-eval-dispatch.yml starts it daily): every run
    # measures the same branch, so no head is evicted. gate-fallback is its no-gate.json record, not a compile route.
    ("screen-stream-eval.yml",
     "screen-stream-eval-${{ inputs.targets || 'rd,webrtc' }}-${{ inputs.worker || 'default' }}"),
    # #74202 (nightly-golden-compile.yml): "One compile runs and the newest push waits" at the feat-cmux-next tip; a
    # newer push that evicts a pending one compiles a tree holding its commits, and a dispatch on another ref keys by it.
    ("nightly-golden-compile.yml",
     "nightly-golden-compile${{ github.ref != 'refs/heads/feat-cmux-next' && format('-{0}', github.ref) || '' }}"),
}


def workflows() -> list[Path]:
    return sorted([*WORKFLOWS.glob("*.yml"), *WORKFLOWS.glob("*.yaml")])


@functools.lru_cache(maxsize=512)
def _parse_workflow(text: str) -> dict:
    # BaseLoader keeps `on:` a string key and every scalar a string, as GitHub reads them.
    # Prefer libyaml when available, retaining the same scalar semantics.
    return yaml.load(text, Loader=getattr(yaml, "CBaseLoader", yaml.BaseLoader)) or {}


@functools.lru_cache(maxsize=512)
def _read_workflow_stat(path_str: str, mtime_ns: int, size: int) -> dict:
    return _parse_workflow(Path(path_str).read_text(encoding="utf-8"))


def _read_workflow(path: Path) -> dict:
    # Read-only cached parse keyed by file stat; callers must not mutate the returned document.
    st = path.stat()
    return _read_workflow_stat(str(path), st.st_mtime_ns, st.st_size)


def load(path: Path) -> dict:
    # This suite traverses all workflows repeatedly. Parse each unique content
    # once, but give every caller an independent document. Reading the current
    # text also keeps the cache correct if a fixture rewrites a path in place.
    return copy.deepcopy(_parse_workflow(path.read_text(encoding="utf-8")))


def runs_on_cells(job: dict, workflow: str = "", job_id: str = "") -> list[str]:
    """The job's runs-on as each matrix cell writes it (a label list or group joined by ", "). A matrix nothing
    resolves fails, unless workflow_jobs.audited_matrix names why that job is read elsewhere: it is skipped ([])."""
    cells = workflow_jobs.runs_on_cells(job)
    if cells is None:
        if workflow and job_id and workflow_jobs.audited_matrix(workflow, job_id):
            return []
        raise AssertionError(f"{workflow} {job_id}: runs-on has a matrix value nothing resolves")
    return cells


def runs_on_text(job: dict, workflow: str = "", job_id: str = "") -> str:
    """Every matrix cell of the job's runs-on, one per line (runs_on_cells)."""
    return "\n".join(runs_on_cells(job, workflow, job_id))


def group_text(concurrency: object) -> tuple[str, str] | None:
    if not concurrency:
        return None
    if isinstance(concurrency, str):
        return concurrency, "false"
    return str(concurrency.get("group") or ""), str(concurrency.get("cancel-in-progress") or "false").strip()


def evicting(name: str, concurrency: object) -> str | None:
    """Why this concurrency evicts another head's run, or None."""
    found = group_text(concurrency)
    if found is None:
        return None
    group, cancel = found
    if (name, group) in SHARED_GROUP_ALLOWED:
        return None
    if not keyed(group, HEAD_KEY):
        return f"group {group!r} is shared by every head"
    if cancel not in ("false", "") and not keyed(group, SUPERSEDE_KEY):
        return f"group {group!r} cancels in progress without a pull request or ref key"
    return None


def lands_on_large_mac(job: dict, workflow: str = "", job_id: str = "") -> bool:
    """Whether a job can run on LARGE_MAC with every picker before it silent (vars unknown or unset).

    Each matrix cell is read with its values in place. Fails closed: a matrix nothing resolves (unless audited by
    name), or a runs-on that spells LARGE_MAC but whose value the resolver cannot read (a fromJSON() or format() of
    it, an expression it cannot parse), counts as landing there.
    """
    cells = workflow_jobs.runs_on_cells(job)
    if cells is None:
        return not (workflow and job_id and workflow_jobs.audited_matrix(workflow, job_id))
    for runs_on in cells:
        if LARGE_MAC not in runs_on:
            continue
        if "${{" not in runs_on:  # a literal label (or label list) written down, or a matrix value
            return True
        # A pool read is a stall-aware pick: scripts/ci/runner_pools.py leaves the pool's first member only once it
        # starts nothing (macos_26 then takes LARGE_MAC). So a pool read lands where its first member is.
        runs_on = POOL_REFERENCE.sub(lambda read: "'%s'" % runs_on_labels.pool_members(read.group(0).rsplit(".", 1)[1])[0],
                                     runs_on)
        try:
            labels = runs_on_labels.resolve_labels(runs_on, silent=PICKER_CONTEXTS)
        except ValueError:
            return True
        unread = any(isinstance(label, runs_on_labels.Unknown) and str(label).endswith("(...)") for label in labels)
        if unread or LARGE_MAC in {str(label) for label in labels}:
            return True
    return False


# The rescue's re-run actors (owned_pool_rescue.RESCUE_ACTOR, pr_runner_pool.RESCUE_ACTORS) and the attempts
# it can reach. An alternative that names an owned role label must be false for each of them on each attempt
# after the first, so the rescue never re-queues a job on the pool it moved it from.
RESCUE_BOTS = ("github-actions[bot]", "cmux-bot[bot]")
RESCUE_ATTEMPTS = (2, 3, 4, 9, 99)
ATTEMPT_TEST = re.compile(r"github\.run_attempt\s*(==|!=|<=|>=|<|>)\s*'?(\d+)'?")
ACTOR_TEST = re.compile(r"(!?)\s*contains\(\s*fromJSON\(\s*'(\[[^']*\])'\s*\)\s*,\s*github\.triggering_actor\s*\)")
COMPARE = {"==": int.__eq__, "!=": int.__ne__, "<=": int.__le__, ">=": int.__ge__, "<": int.__lt__, ">": int.__gt__}


def gate_value(term: str, attempt: int, actor: str) -> bool | None:
    """`term` on that attempt and actor: True, False, or None when it reads anything else (a variable, an
    output), which may be either. Covers `||`, `&&`, `!`, parentheses, attempt comparisons and the actor's
    membership in a fromJSON list; a bare github.run_attempt or github.triggering_actor is a non-empty value."""
    text = unwrap(term)
    alternatives = split_top(text, "||")
    if len(alternatives) > 1:
        values = [gate_value(alternative, attempt, actor) for alternative in alternatives]
        return True if True in values else (False if all(value is False for value in values) else None)
    terms = split_top(text, "&&")
    if len(terms) > 1:
        values = [gate_value(inner, attempt, actor) for inner in terms]
        return False if False in values else (True if all(value is True for value in values) else None)
    match = ATTEMPT_TEST.fullmatch(text)
    if match:
        return COMPARE[match.group(1)](attempt, int(match.group(2)))
    match = ACTOR_TEST.fullmatch(text)
    if match:
        try:
            listed = actor in json.loads(match.group(2))
        except ValueError:
            return None
        return (not listed) if match.group(1) else listed
    if text.startswith("!") and not text.startswith("!="):
        inner = gate_value(text[1:], attempt, actor)
        return None if inner is None else not inner
    if text in ("github.run_attempt", "github.triggering_actor"):
        return True
    return None


def attempt_gate(term: str) -> bool:
    """Whether `term` is false for every rescue bot on every attempt after the first (gate_value()), so the
    alternative it guards is never the rescue's re-run route. `github.run_attempt == 1` and
    `!contains(fromJSON('["github-actions[bot]","cmux-bot[bot]"]'), github.triggering_actor)` are; an attempt
    bound such as `<= 3`, a list missing a bot, or an `||` with a variable is not."""
    return all(gate_value(term, attempt, actor) is False for attempt in RESCUE_ATTEMPTS for actor in RESCUE_BOTS)


def ungated_role_labels(expression: str, gated: bool = False) -> list[str]:
    """The owned role labels in `expression` that an alternative yields with no github.run_attempt term."""
    found = []
    for alternative in split_top(unwrap(expression), "||"):
        inner = unwrap(alternative)
        if len(split_top(inner, "||")) > 1:
            found += ungated_role_labels(inner, gated)
            continue
        terms = conjuncts(inner)
        here = gated or any(attempt_gate(term) for term in terms[:-1])
        last = unwrap(terms[-1])
        if len(split_top(last, "||")) > 1:
            found += ungated_role_labels(last, here)
        elif OWNED_ROLE_LABEL.fullmatch(last) and not here:
            found.append(last.strip("'"))
    return found


def _main_file(path: str) -> str | None:
    """PATH as cmux main has it: this tree's copy on main, else `git show origin/main:PATH`; None when unreadable."""
    import subprocess
    shown = subprocess.run(["git", "-C", str(ROOT), "show", f"origin/main:{path}"],
                           capture_output=True, text=True, check=False, stdin=subprocess.DEVNULL, timeout=30)
    return shown.stdout if shown.returncode == 0 else None


def rescued_paths() -> set[str]:
    """The workflows the owned-pool rescue acts on, plus those it leaves to a person with a recorded reason.

    The rescue runs from main's copy (a scheduled workflow runs from the default branch); feat-cmux-next carries none
    since ci-v2 R4, so this reads main's. ci-owned-pool-rescue.yml's SOURCE_WORKFLOW_PATHS names only its
    `workflow_run` sources; the sweeper also watches every workflow in owned_pool_rescue.WATCHED_WORKFLOW_PATHS, the
    list tests/test_ci_owned_pool_sources.py holds to every workflow owned_pool_sources.py finds taking an owned label,
    so a new workflow cannot slip through. UNRESCUED_WORKFLOW_PATHS entries each carry why no rescue moves them (main's
    stable-next tick restarts a stuck run, a release step a person re-runs). Skips when main is not fetched here."""
    import owned_pool_sources
    text = RESCUE.read_text(encoding="utf-8") if RESCUE.is_file() else _main_file(f".github/workflows/{RESCUE.name}")
    script = _main_file(owned_pool_sources.RESCUE_SCRIPT)
    if text is None or script is None:
        raise unittest.SkipTest(f"main's {RESCUE.name} or {owned_pool_sources.RESCUE_SCRIPT} is not readable here "
                                "(origin/main not fetched)")
    return (set(str(yaml.load(text, Loader=_SAFE_LOADER)["env"]["SOURCE_WORKFLOW_PATHS"]).split())
            | owned_pool_sources.watched_paths(script) | owned_pool_sources.unrescued_paths(script))


def unwatched(path: str, label: str, rescued: set[str]) -> list[str]:
    """Why nothing accounts for a job of PATH that stays queued on LABEL, or []."""
    return [] if path in rescued else [f"{label} is not watched by ci-owned-pool-rescue.yml (main's owned_pool_rescue.py "
                                       "WATCHED_WORKFLOW_PATHS, or UNRESCUED_WORKFLOW_PATHS with its reason)"]


def role_label_problems(path: str, text: str, rescued: set[str]) -> list[str]:
    """Why a runs-on that can take an owned GUI or session label could wait on that one pool with no way off.

    Leo, 2026-10-24: "a CI test fails on a runs-on that can resolve to a single-host label with no fallback";
    2026-10-28: "I hate pins". A gui or session label is one queue per class. #26809 (2026-10-29): eleven swift
    tests waited 45+ minutes on the std gui label while it existed but had no room. Such a runs-on needs
    - a last alternative that always names a runner off the owned pools (a Blacksmith macOS label), so the
      route has a member to fall to;
    - its workflow watched by ci-owned-pool-rescue.yml, so a job already queued there is moved after the
      queue alarm, and the alternative that names the label gated on github.run_attempt, so the rescue's
      re-run leaves that queue instead of joining it again;
    - where it reads a placement's gui_runner or session_runner, the same placement's gui_overflow too:
      the route side_lane_placement.role_room() takes when that queue is deeper than the pool.
    """
    labels = OWNED_ROLE_LABEL.findall(text)
    if not labels:
        return []
    found = []
    for expression in EXPRESSION.findall(text) or [text]:
        if not OWNED_ROLE_LABEL.search(expression):
            continue
        last = unwrap(split_top(unwrap(expression), "||")[-1])
        while len(split_top(last, "||")) > 1:
            last = unwrap(split_top(last, "||")[-1])
        if not (unconditional(last) and not last.strip("'").startswith(("glaeda-", "mac-"))):
            found.append(f"{labels[0]} has no last alternative off the owned pools")
        found += [f"{label} is taken on every attempt, so a re-run queues on it again"
                  for label in ungated_role_labels(expression)]
    found += unwatched(path, labels[0], rescued)
    for placement in dict.fromkeys(ROLE_OUTPUT.findall(text)):
        if f"needs.{placement}.outputs.gui_overflow" not in text:
            found.append(f"reads needs.{placement}'s gui route without its gui_overflow")
    return found


def only_pool_problems(path: str, text: str, label: str, live: set[str], rescued: set[str]) -> list[str]:
    """Why an ONLY_POOL_BY_DESIGN job may not wait on LABEL alone: it asks for something else too, or nothing serves it."""
    asked = [unwrap(alternative) for expression in EXPRESSION.findall(text) or [text]
             for alternative in split_top(unwrap(expression), "||")
             if conjuncts(alternative)[0] != "github.repository_owner != 'manaflow-ai'"]
    found = unwatched(path, label, rescued)
    if asked != [f"'{label}'"]:
        found.append(f"asks for {' || '.join(asked)}, not for {label} alone: drop its ONLY_POOL_BY_DESIGN entry")
    if label not in live:
        found.append(f"{label} is not in {LIVE_LABELS.name}: no live runner is behind the job's only pool")
    return found
# A pull request from a fork: its own fixed route, before any placement output is read.
FORK_CLAUSE = "head.repo.full_name != github.repository"
# A Blacksmith macOS label literal.
BLACKSMITH_MAC_LITERAL = re.compile(r"'blacksmith-[0-9]+vcpu-macos-[0-9.]+'")


def flat_alternatives(expression: str) -> list[str]:
    """The `||` alternatives of `expression` in the order they are tried, with parenthesized groups of
    alternatives flattened: `a || (b || c) || d` -> [a, b, c, d]."""
    found = []
    for part in split_top(unwrap(expression), "||"):
        part = unwrap(part)
        found += flat_alternatives(part) if len(split_top(part, "||")) > 1 else [part]
    return found


def separate_pr_cascade(alternative: str) -> bool:
    """A complete non-display PR picker route, separate from the later push GUI route.

    Require allocated overflow legs and fresh owned/retry outputs; an event-gated
    fixed label alone is still a pin, not a separate picker route.
    """
    terms = conjuncts(alternative)
    if len(terms) != 2 or terms[0] != "github.event_name == 'pull_request'":
        return False
    route = terms[1]
    if "outputs.gui_overflow" in route or not unconditional(route):
        return False
    legs = flat_alternatives(route)
    freshness = "needs.macos-placement.outputs.placed_attempt == format('{0}', github.run_attempt)"
    for output in ("blacksmith_12_jobs", "blacksmith_6_jobs", "owned_jobs"):
        matches = [leg for leg in legs if f"outputs.{output}" in leg]
        if len(matches) != 1 or freshness not in conjuncts(matches[0]):
            return False
    if not any(freshness in conjuncts(leg) and conjuncts(leg)[-1] ==
               "needs.macos-placement.outputs.retry_runner" for leg in legs):
        return False
    # Every literal before the terminal fallback must come from an allocation.
    for leg in legs[:-1]:
        if BLACKSMITH_MAC_LITERAL.search(leg) and not any(
            f"outputs.blacksmith_{size}_jobs" in leg for size in (12, 6)
        ):
            return False
    return True


def overflow_preempted(text: str) -> list[str]:
    """The alternatives that send a GUI job to a fixed Blacksmith macOS label before its placement's gui_overflow.

    side_lane_placement.py writes gui_overflow as the Blacksmith size the GUI jobs take when no owned GUI runner
    has room (next_macos_cascade.gui_overflow_label(): 12 vCPU while it moves, else 6 vCPU), on attempt 1 and
    on the rescue's re-run. An alternative before it that names a Blacksmith literal decides the size instead:
    run 41123927916 (cmux#28497, 2026-10-30) ran swift-test on 6 vCPU on both attempts through such legs
    (`runner != '' && 'blacksmith-6vcpu-macos-26'`, `github.run_attempt != 1 && 'blacksmith-6vcpu-macos-26'`).
    A fork clause or complete non-display PR picker route may come first; a literal after
    the gui_overflow read is the last resort.
    """
    found = []
    for expression in EXPRESSION.findall(text) or [text]:
        if "outputs.gui_overflow" not in expression:
            continue
        for alternative in flat_alternatives(expression):
            if "outputs.gui_overflow" in alternative:
                break
            if ((BLACKSMITH_MAC_LITERAL.search(alternative) or POOL_REFERENCE.search(alternative))
                    and FORK_CLAUSE not in alternative
                    and not separate_pr_cascade(alternative)):
                found.append(alternative)
    return found


def leaves(expression: str) -> list[str]:
    """`expression`'s `||` alternatives, with each parenthesized alternation opened up in place."""
    found = []
    for alternative in split_top(unwrap(expression), "||"):
        inner = unwrap(alternative)
        if len(split_top(inner, "||")) > 1:
            found += leaves(inner)
            continue
        terms = conjuncts(inner)
        last = unwrap(terms[-1]) if terms else inner
        if len(split_top(last, "||")) > 1:
            # `a && (b || c)`: each of b and c is taken under a's conjuncts.
            found += [" && ".join([*terms[:-1], leaf]) for leaf in leaves(last)]
        else:
            found.append(inner)
    return found


def session_label_problems(text: str) -> list[str]:
    """Why a runs-on can send a job to a session label without a placement having judged that label's queue.

    The session label's runners are often online and busy on gui jobs while it starts nothing: on 2026-10-29
    cmux#24295's daemon tests waited 90 minutes on glaeda-session-std-xcode-26.6, twice, with five session
    runners online (36 offline) and the gui label beside it starting jobs within a minute, and the janitor
    opened "Runner label starved" issues for it twice that day. The gui-or-session rule above passed those
    jobs, because it counts ci-owned-pool-rescue.yml's watch as the way off; but the rescue watches a cmux-next
    run "refusals-only" while Blacksmith has no free slot, as it had none that day, so it never moved them,
    and GitHub never moves a queued job. So a session label reaches a job only from a placement output
    (side_lane_placement.py's session_runner, session_lane_runner, free_session_runner), whose role_room()
    declines a label the janitor found unserved:
    - no runs-on names a session label literally;
    - an alternative that reads a session variable (vars.CI_SESSION_LANE_RUNNER) also requires the
      placement's session_lane_runner to be set, so the variable is taken only while role_room() held for it.
    """
    found = [f"names {label} literally" for label in dict.fromkeys(SESSION_LITERAL.findall(text))]
    for expression in EXPRESSION.findall(text) or [text]:
        for leaf in leaves(expression):
            variables = SESSION_VARIABLE.findall(leaf)
            if variables and not any(SESSION_LANE_GUARD.fullmatch(unwrap(term)) for term in conjuncts(leaf)):
                found.append(f"reads vars.{variables[0]} without the placement's session_lane_runner")
    return found


# Side-workflow Mac jobs placed through cmux-next's cascade (scripts/ci/side_lane_placement.py and
# next_macos_cascade.py): (workflow, job) -> (the placing job, the key the placement lists the job under).
# Such a job takes an idle owned Mac, else a free Blacksmith macOS slot, and never waits on one busy side
# label: on 2026-10-29 the NEXT post-publish launch smoke waited 45 minutes to 2 hours on
# glaeda-side-std-xcode-26.6 (build 4086860262501 published 12:18Z, smoked from 13:14Z).
# cmux#75263 (CI v2 step 9, hq#49042) moved the launch smoke off this placement onto the CI controller's GUI grant
# (GUI_GRANTED below), so no job is placed this way now; the rule stays, held to a fixture of the placed smoke.
CASCADE_PLACED: dict[tuple[str, str], tuple[str, str]] = {}
# Placed jobs whose Blacksmith macOS arm cmux#75070 folded out with the switch that gated it: CI_BLACKSMITH_MACOS is set
# nowhere (the Blacksmith macOS off switch, note-350), so `vars.CI_BLACKSMITH_MACOS == 'on' && (<slot reads>) || ...` read
# as `...` on every run. Their placement still lists them, so setting the switch again means putting the slot reads back,
# and a runs-on that reads a slot output again is held to the whole rule below.
BLACKSMITH_MACOS_FOLDED: dict[tuple[str, str], str] = {}
SLOT_READ = re.compile(r"\bneeds\.[\w-]+\.outputs\.blacksmith_\d+_jobs\b|\bvars\.CI_BLACKSMITH_MACOS\b")


def cascade_placed_failures(name: str, job_id: str, jobs: dict, placer: str, key: str) -> list[str]:
    """Why `job_id`'s runs-on can wait on the side label without reading its placement's Blacksmith slot."""
    failures = []
    runs_on = runs_on_text(jobs[job_id])
    place = next((step for step in jobs[placer].get("steps") or []
                  if "side_lane_placement.py" in str(step.get("run") or "")), None)
    if place is None:
        return [f"{name} {placer}: no side_lane_placement.py step"]
    env = place.get("env") or {}
    for variable in ("JOBS", "CASCADE_RUNS", "CASCADE_JOBS"):
        if key not in str(env.get(variable) or "").split():
            failures.append(f"{name} {placer}: {variable} does not list {key}")
    side = runs_on.find("CI_SIDE_LANE_RUNNER")
    folded = (name, job_id) in BLACKSMITH_MACOS_FOLDED and not SLOT_READ.search(runs_on)
    for output, label, pool in (("blacksmith_12_jobs", "blacksmith-12vcpu-macos-26", "fromJSON(vars.RUNNER_POOLS).macos_26_large"),
                                ("blacksmith_6_jobs", "blacksmith-6vcpu-macos-26", "fromJSON(vars.RUNNER_POOLS).macos_26")):
        if f"${{{{ steps.{place.get('id')}.outputs.{output} }}}}" != str((jobs[placer].get("outputs") or {}).get(output)):
            failures.append(f"{name} {placer}: output {output} is not the placement's")
        read_prefix = (f"needs.{placer}.outputs.placed_attempt == format('{{0}}', github.run_attempt) && "
                       f"contains(needs.{placer}.outputs.{output}, ' {key} ') && ")
        at = runs_on.find(read_prefix + pool)
        if at < 0:
            at = runs_on.find(read_prefix + "'" + label + "'")
        if folded:
            continue
        if at < 0 or (side >= 0 and at > side):
            failures.append(f"{name} {job_id}: runs-on does not take `{label}` for {key} ahead of the side label")
    # A re-run of the job alone keeps the placing job's outputs from the attempt before: a slot read then.
    if "github.run_attempt" not in str((jobs[placer].get("outputs") or {}).get("placed_attempt") or ""):
        failures.append(f"{name} {placer}: no placed_attempt output for the attempt that placed")
    expressions = EXPRESSION.findall(runs_on)
    if not expressions or not unconditional(split_top(unwrap(expressions[0]), "||")[-1]):
        failures.append(f"{name} {job_id}: runs-on does not end in a label or pool reference")
    return failures


# Side-workflow Mac jobs the CI v2 controller places (#75263, "the CI controller places the five GUI Mac jobs; drop
# their pickers"): (workflow, job). Such a job asks for the controller's grant labels, never one busy side label:
# on 2026-10-29 the NEXT post-publish launch smoke waited 45 minutes to 2 hours on glaeda-side-std-xcode-26.6
# (build 4086860262501 published 12:18Z, smoked from 13:14Z). The grant is read only on attempt 1 (a re-run of
# failed jobs leaves the owned pool instead of queueing on it again, main's cmux#27704), it comes before the side
# label, and the route ends in a label or pool reference.
# #81072 (8fcce191, 2026-12-11): the grant's cmux-mac,cmux-gui-ready set had no carrier for 375+ min, so the
# controller-placed GUI jobs ask RFD 0185's mac-gui, which live GUI-session runners carry.
CONTROLLER_GRANT = "'mac-gui'"
CONTROLLER_PLACED = {("nightly-next-launch-smoke.yml", "smoke")}


def controller_placed_failures(name: str, job_id: str, jobs: dict) -> list[str]:
    """Why `job_id`'s runs-on can wait on the side label, or on the controller's grant on a re-run."""
    failures = []
    runs_on = runs_on_text(jobs[job_id])
    expressions = EXPRESSION.findall(runs_on)
    if not expressions:
        return [f"{name} {job_id}: runs-on is not an expression"]
    alternatives = flat_alternatives(expressions[0])
    grant = next((i for i, alt in enumerate(alternatives) if CONTROLLER_GRANT in alt), None)
    side = next((i for i, alt in enumerate(alternatives) if "CI_SIDE_LANE_RUNNER" in alt), None)
    if grant is None:
        failures.append(f"{name} {job_id}: runs-on does not ask for the controller's grant {CONTROLLER_GRANT}")
    else:
        if "github.run_attempt == 1" not in {term.strip() for term in conjuncts(alternatives[grant])}:
            failures.append(f"{name} {job_id}: the controller's grant is taken on every attempt")
        if side is not None and side < grant:
            failures.append(f"{name} {job_id}: runs-on takes the side label ahead of the controller's grant")
    if re.search(r"needs\.[\w-]+\.outputs\.runner\b", runs_on):
        failures.append(f"{name} {job_id}: runs-on reads a picker's runner the controller replaced")
    if not unconditional(alternatives[-1]):
        failures.append(f"{name} {job_id}: runs-on does not end in a label or pool reference")
    return failures


# Side-workflow Mac jobs whose runs-on may take the owned Mac their placing job picked:
# (workflow, job) -> the placing job. A re-run of failed jobs keeps the placing job's outputs from the
# attempt that ran it, so the owned read must hold only on that attempt; a later attempt would wait on
# a Mac that may be gone or busy (main's cmux#27704).
OWNED_PICKED: dict[tuple[str, str], str] = {}

# Side-workflow Mac jobs the CI controller places (cmux#75263, hq#49042; one mac-gui label since cmux#81072): attempt 1
# of an owned-pool run asks for the GUI label, which the controller hands an idle owned GUI Mac, and never waits on the busy side label
# (the 2026-10-29 smoke above waited 45 minutes to 2 hours on it). A rerun takes the plain route, and the job reads
# no picker output or Blacksmith slot the controller no longer writes.
GUI_GRANT = "vars.CI_PR_POOL_OWNED == '1' && github.run_attempt == 1 && 'mac-gui'"
GUI_GRANTED = {("nightly-next-launch-smoke.yml", "smoke"): "pick"}


def gui_grant_failures(name: str, job_id: str, jobs: dict, placer: str) -> list[str]:
    """Why `job_id` can wait on the side label on attempt 1, or read a placement nobody writes."""
    runs_on = runs_on_text(jobs[job_id])
    failures = []
    alternatives = [unwrap(a) for e in EXPRESSION.findall(runs_on) for a in split_top(unwrap(e), "||")]
    if GUI_GRANT not in alternatives:
        failures.append(f"{name} {job_id}: runs-on does not ask for the GUI grant on attempt 1")
    else:
        grant = alternatives.index(GUI_GRANT)
        side = [i for i, a in enumerate(alternatives) if "CI_SIDE_LANE_RUNNER" in a]
        if side and min(side) < grant:
            failures.append(f"{name} {job_id}: the side label comes before the GUI grant")
    if f"needs.{placer}.outputs.runner" in runs_on or SLOT_READ.search(runs_on):
        failures.append(f"{name} {job_id}: runs-on reads a placement the controller no longer writes")
    return failures


def placed_smoke_fixture() -> dict:
    """The launch smoke as cmux placed it before cmux#75263: the rule fixtures below."""
    jobs = load(WORKFLOWS / "nightly-next-launch-smoke.yml")["jobs"]
    place = {"id": "place", "run": "python3 scripts/ci/side_lane_placement.py",
             "if": "steps.route-token.outputs.token != '' && (github.event_name != 'schedule' || steps.in-flight.outputs.in_flight == '')",
             "env": {"JOBS": "launch-smoke", "CASCADE_JOBS": "launch-smoke", "CASCADE_RUNS": " launch-smoke ", "FRESH_JOBS": "launch-smoke"}}
    outputs = {**(jobs["pick"].get("outputs") or {}), "runner": "${{ steps.place.outputs.runner }}",
               "blacksmith_12_jobs": "${{ steps.place.outputs.blacksmith_12_jobs }}",
               "blacksmith_6_jobs": "${{ steps.place.outputs.blacksmith_6_jobs }}",
               "placed_attempt": "${{ steps.place.outcome == 'success' && format('{0}', github.run_attempt) || '' }}"}
    pick = workflow_jobs.copy_job(jobs["pick"], {"steps": [*jobs["pick"]["steps"], place], "outputs": outputs})
    return {**jobs, "pick": pick}


def owned_pick_failures(name: str, job_id: str, jobs: dict, placer: str) -> list[str]:
    """The runs-on alternatives of `job_id` that read the picked owned Mac on any attempt."""
    fresh = {f"needs.{placer}.outputs.placed_attempt == format('{{0}}', github.run_attempt)", "github.run_attempt == 1"}
    failures = []
    for expression in EXPRESSION.findall(runs_on_text(jobs[job_id])):
        for alternative in split_top(unwrap(expression), "||"):
            if f"needs.{placer}.outputs.runner" in alternative and not fresh & {
                    term.strip() for term in conjuncts(alternative)}:
                failures.append(f"{name} {job_id}: {alternative.strip()}")
    return failures


BUILDER_LITERAL = re.compile(r"(?:glaeda|mac)-nightly-only-(?:m4pro-|xl-)?builder|CI_NIGHTLY_ONLY_BUILDER_RUNNER")
RC_FIRST_ATTEMPT = {"startsWith(github.ref, 'refs/heads/rc/')", "github.run_attempt == 1"}


def builder_literal_alternatives(runs_on: str) -> list[str]:
    """The runs-on alternatives naming a warm nightly builder outside cmux#80376's first-attempt rc/* XL route."""
    hits = []
    for expression in EXPRESSION.findall(runs_on):
        for alternative in split_top(unwrap(expression), "||"):
            if not BUILDER_LITERAL.search(alternative):
                continue
            terms = {term.strip() for term in conjuncts(unwrap(alternative))}
            if not ("nightly-only-xl-builder" in alternative and "m4pro-builder" not in alternative and "mac-nightly-only-builder" not in alternative
                    and "CI_NIGHTLY_ONLY_BUILDER_RUNNER" not in alternative and RC_FIRST_ATTEMPT <= terms):
                hits.append(alternative.strip())
    if BUILDER_LITERAL.search(EXPRESSION.sub("", runs_on)):
        hits.append(runs_on)
    return hits


def smoke_tooling():
    path = ROOT / "scripts" / "ci" / "nightly_next_launch_smoke.py"
    spec = importlib.util.spec_from_file_location("_runs_on_fallback_launch_smoke", path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class ControllerPlacedSideJobs(unittest.TestCase):
    def test_a_placed_side_job_takes_the_controller_grant_before_the_side_label(self) -> None:
        failures = []
        for name, job_id in sorted(CONTROLLER_PLACED):
            failures += controller_placed_failures(name, job_id, load(WORKFLOWS / name)["jobs"])
        self.assertEqual(failures, [], "a placed side job reads the controller's grant, once, before the side label")

    def test_a_placed_side_job_takes_the_cascade_before_the_side_label(self) -> None:
        failures = []
        for (name, job_id), (placer, key) in CASCADE_PLACED.items():
            failures += cascade_placed_failures(name, job_id, load(WORKFLOWS / name)["jobs"], placer, key)
        self.assertEqual(failures, [], "a placed side job reads its Blacksmith slot before the side label")

    def test_a_folded_job_reads_no_slot_or_takes_the_whole_rule(self) -> None:
        self.assertLessEqual(set(BLACKSMITH_MACOS_FOLDED), set(CASCADE_PLACED))
        jobs = placed_smoke_fixture()
        self.assertNotRegex(runs_on_text(jobs["smoke"]), SLOT_READ)
        # A slot read put back after the side label is caught again, folded entry or not.
        late = {**jobs, "smoke": workflow_jobs.copy_job(jobs["smoke"], {"runs-on": "${{ vars.CI_SIDE_LANE_RUNNER || "
                                                                        "needs.pick.outputs.placed_attempt == format('{0}', github.run_attempt) && "
                                                                        "contains(needs.pick.outputs.blacksmith_6_jobs, ' launch-smoke ') && "
                                                                        "fromJSON(vars.RUNNER_POOLS).macos_26 || fromJSON(vars.RUNNER_POOLS).macos_26 }}"})}
        self.assertTrue(cascade_placed_failures("nightly-next-launch-smoke.yml", "smoke", late, "pick", "launch-smoke"))

    def test_the_rule_catches_a_job_left_on_the_side_label(self) -> None:
        jobs = placed_smoke_fixture()
        pinned = {**jobs, "smoke": workflow_jobs.copy_job(jobs["smoke"], {"runs-on": "${{ github.run_attempt == 1 && "
                                                                          "vars.CI_SIDE_LANE_RUNNER || 'blacksmith-6vcpu-macos-26' }}"})}
        self.assertTrue(cascade_placed_failures("x.yml", "smoke", pinned, "pick", "launch-smoke"))
        unplaced = {**jobs, "pick": workflow_jobs.copy_job(jobs["pick"], {"steps": [s for s in jobs["pick"]["steps"]
                                                                                if "side_lane_placement.py" not in str(s.get("run"))]})}
        self.assertTrue(cascade_placed_failures("x.yml", "smoke", unplaced, "pick", "launch-smoke"))

    def test_the_rule_catches_a_job_left_on_the_side_label_or_regranted(self) -> None:
        jobs = load(WORKFLOWS / "nightly-next-launch-smoke.yml")["jobs"]
        for runs_on in ("${{ github.run_attempt == 1 && vars.CI_SIDE_LANE_RUNNER || 'blacksmith-6vcpu-macos-26' }}",
                        "${{ vars.CI_SIDE_LANE_RUNNER || github.run_attempt == 1 && " + CONTROLLER_GRANT
                        + " || fromJSON(vars.RUNNER_POOLS).macos_26 }}",
                        "${{ vars.CI_PR_POOL_OWNED == '1' && " + CONTROLLER_GRANT
                        + " || fromJSON(vars.RUNNER_POOLS).macos_26 }}",
                        "${{ github.run_attempt == 1 && needs.pick.outputs.runner || github.run_attempt == 1 && "
                        + CONTROLLER_GRANT + " || fromJSON(vars.RUNNER_POOLS).macos_26 }}",
                        "${{ github.run_attempt == 1 && " + CONTROLLER_GRANT + " || vars.CI_SIDE_LANE_RUNNER }}"):
            with self.subTest(runs_on=runs_on):
                stale = {**jobs, "smoke": workflow_jobs.copy_job(jobs["smoke"], {"runs-on": runs_on})}
                self.assertTrue(controller_placed_failures("x.yml", "smoke", stale))

    def test_the_cascade_takes_a_side_workflows_own_job(self) -> None:
        path = ROOT / "scripts" / "ci" / "next_macos_cascade.py"
        spec = importlib.util.spec_from_file_location("_runs_on_fallback_next_macos_cascade", path)
        module = importlib.util.module_from_spec(spec)
        import sys
        sys.modules[spec.name] = module
        spec.loader.exec_module(module)
        env = {"JOBS": "launch-smoke", "CASCADE_RUNS": " launch-smoke ", "CASCADE_JOBS": "launch-smoke"}
        self.assertEqual(module.candidates(env, ()), ["launch-smoke"])
        self.assertEqual(module.candidates({**env, "CASCADE_JOBS": ""}, ()), [])


class OwnedPickedSideJobs(unittest.TestCase):
    def test_a_picked_owned_mac_is_read_only_on_the_attempt_that_picked_it(self) -> None:
        failures = []
        for (name, job_id), placer in OWNED_PICKED.items():
            jobs = load(WORKFLOWS / name)["jobs"]
            self.assertIn(f"needs.{placer}.outputs.runner", runs_on_text(jobs[job_id]), f"{name} {job_id}")
            failures += owned_pick_failures(name, job_id, jobs, placer)
        self.assertEqual(failures, [], "an owned pick needs its picker's attempt check in the same alternative")

    def test_the_rule_catches_an_owned_read_on_any_attempt(self) -> None:
        stale = {"smoke": {"runs-on": "${{ needs.pick.outputs.placed_attempt == format('{0}', github.run_attempt) && "
                                      "contains(needs.pick.outputs.blacksmith_6_jobs, ' smoke ') && "
                                      "fromJSON(vars.RUNNER_POOLS).macos_26 || "
                                      "needs.pick.outputs.owned_jobs != '' && needs.pick.outputs.runner || "
                                      "fromJSON(vars.RUNNER_POOLS).macos_26 }}"}}
        self.assertEqual(owned_pick_failures("x.yml", "smoke", stale, "pick"),
                         ["x.yml smoke: needs.pick.outputs.owned_jobs != '' && needs.pick.outputs.runner"])


class GuiGrantedSideJobs(unittest.TestCase):
    def test_a_granted_side_job_asks_for_the_grant_before_the_side_label(self) -> None:
        failures = []
        for (name, job_id), placer in GUI_GRANTED.items():
            failures += gui_grant_failures(name, job_id, load(WORKFLOWS / name)["jobs"], placer)
        self.assertEqual(failures, [], "a granted side job takes the controller's GUI grant on attempt 1, ahead of the side label")

    def test_the_rule_catches_a_lost_grant_a_late_grant_and_a_stale_pick_read(self) -> None:
        jobs = load(WORKFLOWS / "nightly-next-launch-smoke.yml")["jobs"]
        def with_runs_on(text: str) -> dict:
            return {**jobs, "smoke": workflow_jobs.copy_job(jobs["smoke"], {"runs-on": text})}
        self.assertTrue(gui_grant_failures("x.yml", "smoke", with_runs_on("${{ vars.MACOS_RUNNER_26 || 'macos-26' }}"), "pick"))
        self.assertTrue(gui_grant_failures("x.yml", "smoke", with_runs_on(
            "${{ vars.CI_SIDE_LANE_RUNNER || " + GUI_GRANT + " || 'macos-26' }}"), "pick"))
        self.assertTrue(gui_grant_failures("x.yml", "smoke", with_runs_on(
            "${{ " + GUI_GRANT + " || needs.pick.outputs.runner || 'macos-26' }}"), "pick"))
        self.assertTrue(gui_grant_failures("x.yml", "smoke", with_runs_on(
            "${{ vars.CI_PR_POOL_OWNED == '1' && 'mac-gui' || 'macos-26' }}"), "pick"))


class OneLaunchSmokePerBuild(unittest.TestCase):
    """The post-publish launch smoke's ticks never queue a second smoke of a build (up to three per build
    on 2026-10-29, each holding a side-label slot): a scheduled tick skips a build whose smoke another run
    has queued or running."""

    def test_a_scheduled_tick_skips_a_build_another_run_is_smoking(self) -> None:
        jobs = load(WORKFLOWS / "nightly-next-launch-smoke.yml")["jobs"]
        steps = {step.get("id"): step for step in jobs["pick"]["steps"]}
        self.assertIn("nightly_next_launch_smoke.py in-flight", steps["in-flight"]["run"])
        self.assertEqual(jobs["pick"]["outputs"]["in_flight"], "${{ steps.in-flight.outputs.in_flight }}")
        self.assertIn("(github.event_name != 'schedule' || needs.pick.outputs.in_flight == '')", jobs["smoke"]["if"])
        self.assertEqual(jobs["smoke"]["name"], "smoke ${{ needs.pick.outputs.build }}")
        # A smoke that does run (a dispatch, a pull request) is still placed: the controller's grant reads no
        # event (cmux#75263), so only a skipped tick is not.
        self.assertNotIn("place", steps)
        self.assertEqual(gui_grant_failures("nightly-next-launch-smoke.yml", "smoke", jobs, "pick"), [])
        # A smoke that does run (a dispatch, a pull request) still asks for the controller's grant (#75263 dropped the
        # place step): only a skipped tick is not placed.
        self.assertEqual(controller_placed_failures("nightly-next-launch-smoke.yml", "smoke", jobs), [])

    def test_a_second_smoke_of_a_build_cannot_start(self) -> None:
        tooling = smoke_tooling()
        runs = [{"id": 4, "status": "in_progress", "event": "pull_request"},
                {"id": 2, "status": "queued", "event": "schedule"}, {"id": 1, "status": "completed", "event": "schedule"}]
        jobs = {2: [{"name": tooling.smoke_job(200), "status": "queued", "conclusion": None}],
                1: [{"name": tooling.smoke_job(100), "status": "completed", "conclusion": "success"}],
                4: [{"name": tooling.smoke_job(500), "status": "queued", "conclusion": None}]}
        self.assertEqual(tooling.in_flight(runs, jobs.__getitem__, 200, own_run=3), 2)
        self.assertEqual(tooling.in_flight(runs, jobs.__getitem__, 500, own_run=3), 4)  # a pull request's smoke too
        self.assertIsNone(tooling.in_flight(runs, jobs.__getitem__, 100, own_run=3))
        self.assertIsNone(tooling.in_flight(runs, jobs.__getitem__, 300, own_run=3))


class RunsOnFallbackTests(unittest.TestCase):
    def test_workflows_are_found(self) -> None:
        self.assertIn("cmux-next.yml", {path.name for path in workflows()})

    def test_no_job_falls_back_to_the_large_blacksmith_mac(self) -> None:
        failures, seen = [], set()
        for path in workflows():
            for job_id, job in (_read_workflow(path).get("jobs") or {}).items():
                key = f"{path.name}#{job_id}"
                hit = lands_on_large_mac(job, path.name, job_id)
                if hit and key in LARGE_MAC_LAST_RESORT:
                    seen.add(key)
                elif hit:
                    failures.append(key)
        self.assertEqual(failures, [], f"{LARGE_MAC} stalls for hours at a time: take it only from a picker that "
                                       "skips a stalled label, with an owned Mac or blacksmith-6vcpu-macos-26 last")
        self.assertEqual(set(LARGE_MAC_LAST_RESORT) - seen, set(), "an exception no job needs any more: drop it")

    def test_no_runs_on_names_one_machine(self) -> None:
        failures = []
        seen: set[str] = set()
        for path in workflows():
            for job_id, job in (_read_workflow(path).get("jobs") or {}).items():
                match = SINGLE_HOST.search(runs_on_text(job, path.name, job_id))
                if match and f"{path.name} {job_id}" in ONE_MACHINE_BY_DESIGN:
                    seen.add(f"{path.name} {job_id}")
                elif match:
                    failures.append(f"{path.name} {job_id}: {match.group(0)}")
        self.assertEqual(failures, [], "a runs-on must name a pool, never one machine")
        self.assertEqual(set(ONE_MACHINE_BY_DESIGN) - seen, set(), "an exception no job needs any more: drop it")

    def test_the_nightly_only_builder_is_reached_only_through_its_idle_pick(self) -> None:
        # One runner per dedicated Mac carries it, so a queue on it could wait a whole build. Only
        # nightly_build_runner.nightly_only_builder_route() names it, and only while one is idle now;
        # otherwise, and when unread, the build takes the plain ten-runner glaeda-nightly-only-m4pro.
        # cmux#80376: attempt 1 of a protected rc/* build with an x86_64 compile names the XL builder (the M4 Pro
        # ran out of disk on it); a rerun keeps the plain route, so a queue on it never holds a second attempt.
        failures = [f"{path.name} {job_id}" for path in workflows()
                    for job_id, job in (_read_workflow(path).get("jobs") or {}).items()
                    if builder_literal_alternatives(runs_on_text(job, path.name, job_id))]
        self.assertEqual(failures, [], "the warm nightly builder label is a pick, never a runs-on literal")

    def test_the_builder_rule_allows_only_a_first_attempt_rc_build(self) -> None:
        rc = ("github.repository == 'manaflow-ai/cmux' && startsWith(github.ref, 'refs/heads/rc/') && "
              "github.run_attempt == 1 && contains(needs.decide.outputs.compile_archs, 'x86_64') && 'glaeda-nightly-only-xl-builder'")
        self.assertEqual(builder_literal_alternatives("${{ " + rc + " || 'glaeda-nightly-only-m4pro' }}"), [])
        self.assertTrue(builder_literal_alternatives("${{ " + rc.replace("github.run_attempt == 1 && ", "") + " || 'x' }}"))
        self.assertTrue(builder_literal_alternatives("${{ " + rc.replace("startsWith(github.ref, 'refs/heads/rc/') && ", "") + " || 'x' }}"))
        self.assertTrue(builder_literal_alternatives("${{ vars.CI_NIGHTLY_ONLY_BUILDER_RUNNER || 'x' }}"))
        self.assertTrue(builder_literal_alternatives("${{ github.run_attempt == 1 && 'glaeda-nightly-only-m4pro-builder' || 'x' }}"))
        self.assertTrue(builder_literal_alternatives("glaeda-nightly-only-xl-builder"))

    def test_a_single_host_variable_always_has_a_fallback(self) -> None:
        failures = []
        for path in workflows():
            for job_id, job in (_read_workflow(path).get("jobs") or {}).items():
                for text in runs_on_cells(job, path.name, job_id):
                    for match in SINGLE_HOST_VAR.finditer(text):
                        if not POOL_FALLBACK.search(text[match.end():]):
                            failures.append(f"{path.name} {job_id}: vars.{match.group(1)} is the last alternative")
        self.assertEqual(failures, [], "a single-host runner variable needs a later `||` pool fallback")

    def test_no_nightly_job_reads_a_picked_blacksmith_label(self) -> None:
        # Until 2026-11-03 nightly.yml's signing jobs read the picker's Blacksmith macOS label, with the
        # other size as a re-run alternative (run 40489472569, 2026-10-27, waited on
        # blacksmith-6vcpu-macos-26). Nightlies never use Blacksmith (Lawrence, 2026-10-30): no job reads
        # those picks any more (tests/test_nightly_never_blacksmith.py); the owned pick rule below holds.
        jobs = _read_workflow(WORKFLOWS / "nightly.yml")["jobs"]
        picked = re.compile(r"needs\.(?:find-nightly-next-recovery|legacy-identity-target)"
                            r"\.outputs\.(?:runner|sign_runner|alternate|sign_alternate)\b")
        seen = sorted(job_id for job_id, job in jobs.items() if picked.search(runs_on_text(job, "nightly.yml", job_id)))
        self.assertEqual(seen, [], "a nightly job reads a picked Blacksmith label")

    def test_a_picked_owned_mac_is_read_only_on_the_attempt_that_picked_it(self) -> None:
        # The owned-only form of the rule above. Nightlies never use Blacksmith (Lawrence, 2026-10-30, a7b6a61175c),
        # so the signing jobs read the picker's owned Mac, not a Blacksmith label with an alternate. A re-run of failed jobs keeps the old pick, so the owned read must hold only on the attempt that
        # ran the picker; a re-run then falls through to the owned slot or pool, never to the Mac that stalled.
        jobs = _read_workflow(WORKFLOWS / "nightly.yml")["jobs"]
        owned = re.compile(r"needs\.(find-nightly-next-recovery)\.outputs\.(?:sign_owned|owned)\b")
        failures, seen = [], set()
        for job_id, job in jobs.items():
            for expression in EXPRESSION.findall(runs_on_text(job, "nightly.yml", job_id)):
                for alternative in split_top(unwrap(expression), "||"):
                    match = owned.search(alternative)
                    if not match:
                        continue
                    seen.add(job_id)
                    guards = {f"needs.{match.group(1)}.outputs.attempt == github.run_attempt", "github.run_attempt == 1"}
                    if not guards & {term.strip() for term in conjuncts(alternative)}:
                        failures.append(f"nightly.yml {job_id}: {alternative.strip()}")
        self.assertTrue(seen, seen)
        self.assertEqual(failures, [], "an owned pick needs its picker's attempt check in the same alternative")

    def test_a_reserved_slot_always_has_a_fallback(self) -> None:
        failures, seen = [], 0
        for path in workflows():
            for job_id, job in (_read_workflow(path).get("jobs") or {}).items():
                text = runs_on_text(job, path.name, job_id)
                seen += len(RESERVED_OUTPUT.findall(text))
                for expression in EXPRESSION.findall(text):
                    for name in reserved_unsafe(expression):
                        failures.append(f"{path.name} {job_id}: {name} without a set check "
                                        "and a later fallback that always names a runner")
        self.assertEqual(failures, [], "a reserved slot is a preference with a fallback, never the only route")
        self.assertGreater(seen, 0, "cmux-next's feed compiles read the freshness slot")

    def test_the_reserved_slot_rule_reads_expression_branches(self) -> None:
        r = "needs.macos-placement.outputs.fresh_runner"
        # Review of #25769: an empty slot and an unset variable yield `false`, not a runner.
        self.assertEqual(reserved_unsafe(f"{r} != '' && {r} || vars.CI_PR_POOL_OWNED == '1' && 'macos-26'"), [r])
        self.assertEqual(reserved_unsafe(f"{r} != '' && {r} || vars.MACOS_RUNNER_26"), [r])
        # A parenthesized preference with its own literal fallback is safe, at any depth.
        self.assertEqual(reserved_unsafe(f"({r} != '' && {r} || 'macos-26')"), [])
        self.assertEqual(reserved_unsafe(f"(a && {r} != '' && {r} || b && 'x') || (c || 'y')"), [])
        self.assertEqual(reserved_unsafe(f"a && {r} != '' && {r} || (b && 'x' || vars.V || 'y')"), [])
        # A guard and value inside a nested conjunction (review of #25769, round 3).
        self.assertEqual(reserved_unsafe(f"github.run_attempt == 1 && ({r} != '' && {r}) || 'macos-26'"), [])
        self.assertEqual(reserved_unsafe(f"a && (b && ({r} != '' && {r})) || 'macos-26'"), [])
        self.assertEqual(reserved_unsafe(f"a && ({r} != '' && {r} && b) || 'macos-26'"), [r])
        # No set check, or a slot that is not the alternative's value.
        self.assertEqual(reserved_unsafe(f"a && {r} || 'x'"), [r])
        self.assertEqual(reserved_unsafe(f"{r} != '' && 'other' || 'x'"), [r])
        self.assertEqual(reserved_unsafe(f"{r} != '' && {r}"), [r])
        self.assertEqual(reserved_unsafe(f"({r} != '' && {r} || b && 'x')"), [r])

    def test_the_freshness_slot_is_a_pool_label(self) -> None:
        place = next(step for step in _read_workflow(WORKFLOWS / "cmux-next.yml")["jobs"]["macos-placement"]["steps"]
                     if step.get("id") == "place")
        label = place["env"]["FRESH_LABEL"]
        self.assertRegex(label, r"'(glaeda-dev-std-xcode-[0-9.]+|mac-dev)'")
        self.assertIsNone(SINGLE_HOST.search(label))
        self.assertIsNone(SINGLE_HOST_VAR.search(label))

    def test_a_placement_never_hands_a_runs_on_the_busy_reserved_slot_while_blacksmith_moves(self) -> None:
        """The reserved-slot rule above trusts each placement to name the slot only while it can take the job.
        dev-daily-place reads the slot's label too (FRESH_LABEL) and its output goes straight into
        cmux-scheme-compile's runs-on, so a busy slot there is the only route: on 2026-11-02 from 10:12Z 15 DEV
        Release compiles queued up to 1.5 h on glaeda-dev-std-xcode-26.6 (one runner busy, the other offline) while
        Blacksmith overflow was never tried. With every owned runner busy and a Blacksmith macOS label moving, no
        such placement may answer the slot (or any owned label): the routing order's last resort comes first."""
        sys.path.insert(0, str(ROOT / "scripts" / "ci"))
        import datetime as dt
        import dev_landing_place

        sys.path.insert(0, str(ROOT / "tests"))
        from cmux_next_step_text import step_run  # #73893 moved step scripts into scripts/ci/cmux-next-steps/
        readers = [job_id for path in workflows() for job_id, job in (_read_workflow(path).get("jobs") or {}).items()
                   if any("FRESH_LABEL" in (step.get("env") or {}) and "dev_landing_place.py" in step_run(step)
                          for step in job.get("steps") or [])]
        self.assertEqual(readers, ["dev-daily-place"], "the placements that hand a runs-on the reserved slot label")
        now = dt.datetime(2026, 11, 2, 10, 12, tzinfo=dt.timezone.utc)
        moving = {"generated_at": "2026-11-02T10:10:00Z",
                  "label_started": {"blacksmith-6vcpu-macos-26": "2026-11-02T10:10:00Z"},
                  "pools": {"blacksmith-6vcpu-macos-26": {"queued": 0, "oldest_queued_minutes": 0, "running": 2},
                            "blacksmith-12vcpu-macos-26": {"queued": 0, "oldest_queued_minutes": 0, "running": 1}}}
        slot, side = "glaeda-dev-std-xcode-26.6", "glaeda-side-std-xcode-26.6"
        busy = [{"name": "m1-glaeda-2", "status": "online", "busy": True, "labels": [{"name": slot}]},
                {"name": "m2-glaeda-2", "status": "offline", "busy": False, "labels": [{"name": slot}]},
                {"name": "m3-glaeda-1", "status": "online", "busy": True, "labels": [{"name": side}]}]
        result = dev_landing_place.place(
            {"SIDE_LABEL": side, "FRESH_LABEL": slot, "SHA": "a" * 40}, lambda: busy, lambda host: [],
            overflow=lambda: dev_landing_place.blacksmith_overflow("", moving, now))
        self.assertNotIn(slot, result["runs_on"], result["reason"])
        self.assertNotIn(side, result["runs_on"], result["reason"])
        self.assertEqual(json.loads(result["runs_on"]), "blacksmith-6vcpu-macos-26")

    def test_an_owned_gui_or_session_label_always_has_a_way_off(self) -> None:
        rescued, failures, seen = rescued_paths(), [], 0
        live = set(LIVE_LABELS.read_text(encoding="utf-8").split("\n")) if LIVE_LABELS.is_file() else set()
        for path in workflows():
            for job_id, job in (_read_workflow(path).get("jobs") or {}).items():
                cells = runs_on_cells(job, path.name, job_id)
                seen += bool(OWNED_ROLE_LABEL.search("\n".join(cells)))
                only = ONLY_POOL_BY_DESIGN.get(f"{path.name} {job_id}")
                for text in cells:
                    if only:
                        failures += [f"{path.name} {job_id}: {why}" for why in only_pool_problems(
                            f".github/workflows/{path.name}", text, only[0], live, rescued)]
                        continue
                    for why in role_label_problems(f".github/workflows/{path.name}", text, rescued):
                        failures.append(f"{path.name} {job_id}: {why}")
        self.assertEqual(failures, [], "a gui or session pool is one queue: it needs a member off it")
        self.assertGreaterEqual(seen, 3, "cmux-next's swift-test, daemon-test and generated-files read the gui pool")

    def test_no_runs_on_chain_ends_on_the_reserved_side_label(self) -> None:
        failures = []
        for path in workflows():
            for job_id, job in (_read_workflow(path).get("jobs") or {}).items():
                for expression in EXPRESSION.findall(runs_on_text(job, path.name, job_id)):
                    for variable in RESERVED_RUNNER_VARIABLES:
                        if variable in expression and terminal_reserved(expression, variable):
                            failures.append(f"{path.name} {job_id}: terminal {variable} has no pool fallback")
        self.assertEqual(failures, [], "a reserved runner label must never be the final runs-on value")

    def test_cmux_next_fast_tier_uses_the_cascade_before_deferring_to_base_queue(self) -> None:
        fast = _read_workflow(WORKFLOWS / "cmux-next.yml")["jobs"]["fast-tier"]
        expression = runs_on_text(fast)
        retry = expression.index("needs.macos-placement.outputs.retry_runner")
        deferred = expression.index("needs.macos-placement.outputs.deferred_runner")
        # The legacy owned fallback, not the Blacksmith macOS off switch's side-lane read (note-350). #75070 folded
        # vars.CI_SIDE_LANE_LABELS (set nowhere) out of it, leaving the side runner alone.
        legacy = expression.index("vars.CI_PR_POOL_OWNED == '1' && vars.CI_SIDE_LANE_RUNNER")
        self.assertLess(retry, deferred)
        self.assertLess(deferred, legacy)
        self.assertIn(".github/workflows/cmux-next.yml", rescued_paths())
        self.assertNotIn("needs.macos-placement.outputs", fast["if"])

    def test_the_rescue_list_is_the_sweepers_not_only_its_workflow_run_sources(self) -> None:
        rescued = rescued_paths()
        # A side workflow only the sweeper watches (owned_pool_rescue.SIDE_WORKFLOW_PATHS on main) counts.
        self.assertIn(".github/workflows/cloud-chat-proof.yml", rescued)
        self.assertIn(".github/workflows/cmux-next.yml", rescued)
        # A workflow on neither of main's lists is still named.
        here = ".github/workflows/never-listed.yml"
        self.assertNotIn(here, rescued)
        self.assertIn("mac-gui is not watched by ci-owned-pool-rescue.yml (main's owned_pool_rescue.py "
                      "WATCHED_WORKFLOW_PATHS, or UNRESCUED_WORKFLOW_PATHS with its reason)",
                      role_label_problems(here, "${{ github.run_attempt == 1 && 'mac-gui' || 'blacksmith-6vcpu-macos-26' }}",
                                          rescued))

    def test_the_role_label_rule_catches_what_it_is_for(self) -> None:
        here = ".github/workflows/x.yml"
        gui = "'glaeda-gui-std-xcode-26.6'"
        # A bare gui label, or one whose last alternative is another owned label or a variable.
        self.assertTrue(role_label_problems(here, f"${{{{ {gui} }}}}", {here}))
        self.assertTrue(role_label_problems(here, f"${{{{ a && {gui} || 'glaeda-side-std-xcode-26.6' }}}}", {here}))
        self.assertTrue(role_label_problems(here, f"${{{{ a && {gui} || vars.MACOS_RUNNER_26 }}}}", {here}))
        # A gui label on every attempt: the rescue's re-run would queue on it again.
        self.assertTrue(role_label_problems(here, f"${{{{ a && {gui} || 'blacksmith-6vcpu-macos-26' }}}}", {here}))
        self.assertEqual(role_label_problems(
            here, f"${{{{ a && github.run_attempt == 1 && (b && {gui} || {gui}) || 'blacksmith-6vcpu-macos-26' }}}}",
            {here}), [])
        # Review of #27201: an attempt test that another `||` branch can bypass is no gate.
        self.assertTrue(role_label_problems(
            here, f"${{{{ (github.run_attempt == 1 || vars.X) && {gui} || 'blacksmith-6vcpu-macos-26' }}}}", {here}))
        for bypass in ("github.triggering_actor", "github.run_attempt", "github.run_attempt > 1",
                       "github.run_attempt != 1", "contains(fromJSON('[\"cmux-bot[bot]\"]'), github.triggering_actor)",
                       # Review of #27201 at 175560bc: a bot list that misses a rescue actor, and bounds the re-run meets.
                       "!contains(fromJSON('[\"github-actions[bot]\"]'), github.triggering_actor)",
                       "github.run_attempt == 2", "github.run_attempt <= 3", "github.run_attempt <= 99"):
            self.assertTrue(role_label_problems(
                here, f"${{{{ (github.run_attempt == 1 || {bypass}) && {gui} || 'blacksmith-6vcpu-macos-26' }}}}",
                {here}), bypass)
        self.assertEqual(role_label_problems(
            here, f"${{{{ (github.run_attempt == 1 || !contains(fromJSON('[\"github-actions[bot]\",\"cmux-bot[bot]\"]'), "
                  f"github.triggering_actor)) && {gui} || 'blacksmith-6vcpu-macos-26' }}}}", {here}), [])
        self.assertTrue(role_label_problems(
            here, f"${{{{ github.run_attempt <= 3 && {gui} || 'blacksmith-6vcpu-macos-26' }}}}", {here}))
        self.assertEqual(role_label_problems(
            here, f"${{{{ vars.X == '1' && github.run_attempt == 1 && {gui} || 'blacksmith-6vcpu-macos-26' }}}}", {here}), [])
        # A Blacksmith last member, but nothing watches the workflow's queue.
        self.assertTrue(role_label_problems(here, f"${{{{ a && {gui} || 'blacksmith-6vcpu-macos-26' }}}}", set()))
        self.assertEqual(role_label_problems(
            here, f"${{{{ github.run_attempt == 1 && ({gui}) || vars.X || 'blacksmith-6vcpu-macos-26' }}}}", {here}), [])
        # A placement's gui route without its health-checked overflow.
        placed = f"${{{{ needs.p.outputs.gui_runner || github.run_attempt == 1 && {gui} || 'blacksmith-6vcpu-macos-26' }}}}"
        self.assertTrue(role_label_problems(here, placed, {here}))
        self.assertEqual(role_label_problems(here, placed.replace(
            "|| github.run_attempt == 1", "|| needs.p.outputs.gui_overflow || github.run_attempt == 1"), {here}), [])

    def test_a_job_with_one_possible_pool_asks_for_that_live_pool_alone(self) -> None:
        here, fork = ".github/workflows/x.yml", "github.repository_owner != 'manaflow-ai' && 'macos-26'"
        alone = f"${{{{ {fork} || 'mac-gui-std' }}}}"
        self.assertEqual(only_pool_problems(here, alone, "mac-gui-std", {"mac-gui-std"}, {here}), [])
        # The pool lost its last runner: its label left the live set.
        self.assertIn("no live runner", only_pool_problems(here, alone, "mac-gui-std", {"mac-gui"}, {here})[0])
        self.assertIn("is not watched by", only_pool_problems(here, alone, "mac-gui-std", {"mac-gui-std"}, set())[0])
        # Another label, or a way off the pool: the entry no longer describes the job.
        for text in (f"${{{{ {fork} || 'mac-gui' }}}}",
                     f"${{{{ {fork} || github.run_attempt == 1 && 'mac-gui-std' || 'blacksmith-6vcpu-macos-26' }}}}"):
            self.assertIn("drop its ONLY_POOL_BY_DESIGN entry",
                          only_pool_problems(here, text, "mac-gui-std", {"mac-gui-std"}, {here})[0])
        # The exception is per job: the same runs-on anywhere else still needs a way off.
        self.assertTrue(role_label_problems(here, alone, {here}))

    def test_no_fixed_blacksmith_leg_comes_before_the_gui_overflow(self) -> None:
        failures, seen = [], 0
        for path in workflows():
            document = _read_workflow(path)
            for job_id, job in (document.get("jobs") or {}).items():
                labels = [("runs-on", text) for text in runs_on_cells(job, path.name, job_id)]
                runner_copy = workflow_jobs.effective_env(document, job).get("CMUX_NEXT_RUNNER")
                if isinstance(runner_copy, str):
                    labels.append(("CMUX_NEXT_RUNNER", runner_copy))
                # One count per field that reads it (runs-on, its CMUX_NEXT_RUNNER copy), however many cells.
                seen += len({key for key, text in labels if "outputs.gui_overflow" in text})
                for key, text in labels:
                    failures += [f"{path.name} {job_id} {key}: {alternative}" for alternative in overflow_preempted(text)]
        self.assertEqual(failures, [], "a GUI job takes the Blacksmith size its placement names (gui_overflow); a fixed "
                                       "Blacksmith leg may come only after it, as the last resort, or for a fork")
        self.assertGreaterEqual(seen, 6, "cmux-next's swift-test, daemon-test and generated-files read gui_overflow")

    def test_the_overflow_rule_catches_what_it_is_for(self) -> None:
        overflow = "needs.p.outputs.gui_overflow != '' && needs.p.outputs.gui_overflow"
        fork = "github.event.pull_request.head.repo.full_name != github.repository && 'blacksmith-6vcpu-macos-26'"
        small = "'blacksmith-6vcpu-macos-26'"
        self.assertEqual(overflow_preempted(f"${{{{ {fork} || needs.p.outputs.gui_runner || {overflow} || {small} }}}}"), [])
        # Run 41123927916's two legs, at the top level or inside a group.
        self.assertTrue(overflow_preempted(f"${{{{ (needs.p.outputs.runner != '' && {small}) || {overflow} || {small} }}}}"))
        self.assertTrue(overflow_preempted(f"${{{{ a || ({fork} || github.run_attempt != 1 && {small} || {overflow}) }}}}"))
        self.assertTrue(overflow_preempted(f"${{{{ x && 'blacksmith-12vcpu-macos-26' || {overflow} || {small} }}}}"))
        # No gui_overflow read: another rule's business.
        self.assertEqual(overflow_preempted(f"${{{{ a && {small} || 'glaeda-side-std-xcode-26.6' }}}}"), [])

    def test_a_session_label_comes_only_from_a_placement_that_judged_it(self) -> None:
        failures, placed = [], 0
        for path in workflows():
            for job_id, job in (_read_workflow(path).get("jobs") or {}).items():
                cells = runs_on_cells(job, path.name, job_id)
                placed += any("outputs.session_runner" in text for text in cells)
                failures += [f"{path.name} {job_id}: {why}" for text in cells for why in session_label_problems(text)]
        self.assertEqual(failures, [], "a session label starts nothing for hours while its runners look online")
        self.assertGreaterEqual(placed, 1, "cmux-next's daemon tests read the placement's session_runner")

    def test_the_session_label_rule_catches_what_it_is_for(self) -> None:
        session = "'glaeda-session-std-xcode-26.6'"
        gui = "'glaeda-gui-std-xcode-26.6'"
        # cmux#24295's route: the literal session label behind a variable switch, gated and with a Blacksmith end.
        self.assertTrue(session_label_problems(
            f"${{{{ github.run_attempt == 1 && (vars.CI_SESSION_LABEL == '1' && {session} || {gui}) "
            "|| 'blacksmith-6vcpu-macos-26' }}"))
        self.assertTrue(session_label_problems(f"${{{{ {session} }}}}"))
        self.assertTrue(session_label_problems("glaeda-session-light-xcode-26.6".join("''")))
        # A session variable taken without the placement's verdict, or behind another `||` branch.
        self.assertTrue(session_label_problems(
            "${{ vars.CI_SESSION_LANE_RUNNER != '' && vars.CI_SESSION_LANE_RUNNER || 'blacksmith-6vcpu-macos-26' }}"))
        self.assertTrue(session_label_problems(
            "${{ a && (needs.p.outputs.session_lane_runner != '' || b) && vars.CI_SESSION_LANE_RUNNER || 'x' }}"))
        self.assertEqual(session_label_problems(
            "${{ needs.p.outputs.session_lane_runner != '' && (b || vars.CI_SESSION_LANE_RUNNER) || 'x' }}"), [])
        # The placement's outputs, and the variable under the placement's verdict, pass.
        self.assertEqual(session_label_problems(
            "${{ needs.p.outputs.free_session_runner || needs.p.outputs.session_runner || needs.p.outputs.gui_runner "
            f"|| github.run_attempt == 1 && {gui} || 'blacksmith-6vcpu-macos-26' }}}}"), [])
        self.assertEqual(session_label_problems(
            "${{ vars.CI_SESSION_LANE_RUNNER != '' && needs.p.outputs.session_lane_runner != '' && "
            "(github.run_attempt == 1 || x) && vars.CI_SESSION_LANE_RUNNER || 'blacksmith-6vcpu-macos-26' }}"), [])

    def test_separate_pr_cascade_does_not_preempt_push_gui_overflow(self) -> None:
        jobs = _read_workflow(WORKFLOWS / "cmux-next.yml")["jobs"]
        route = runs_on_text(jobs["swift-test"])
        self.assertEqual(overflow_preempted(route), [])
        # Losing the allocation or its attempt freshness must not create an exemption.
        self.assertTrue(overflow_preempted(route.replace("outputs.owned_jobs", "outputs.missing_jobs")))
        self.assertTrue(overflow_preempted(route.replace("outputs.placed_attempt", "outputs.stale_attempt")))
        for prefix in ("github.event_name == 'pull_request' && ", ""):
            self.assertTrue(overflow_preempted(
                "${{ " + prefix + "'blacksmith-6vcpu-macos-26' || needs.p.outputs.gui_overflow }}"))

    def test_compile_and_fallback_routes_never_evict_another_head(self) -> None:
        failures = []
        for path in workflows():
            doc = _read_workflow(path)
            for job_id, job in (doc.get("jobs") or {}).items():
                if not COMPILE_OR_FALLBACK.search(f"{job_id} {job.get('name') or ''}"):
                    continue
                for where, concurrency in (("job", job.get("concurrency")), ("workflow", doc.get("concurrency"))):
                    why = evicting(path.name, concurrency)
                    if why:
                        failures.append(f"{path.name} {job_id} ({where}): {why}")
        self.assertEqual(failures, [], "a compile or fallback route must be keyed per head")

    def test_the_rules_catch_what_they_are_for(self) -> None:
        # 2026-10-26: the shadow Release compile's one dispatch group.
        self.assertIsNotNone(evicting("x.yml", {"group": "${{ github.event_name == 'workflow_dispatch' && "
                                                         "'shadow-release-compile' || 'pick' }}",
                                                "cancel-in-progress": "false"}))
        self.assertIsNotNone(evicting("x.yml", {"group": "compile-${{ github.sha }}",
                                                "cancel-in-progress": "true"}))
        self.assertIsNone(evicting("x.yml", {"group": "compile-${{ github.event.pull_request.number }}",
                                             "cancel-in-progress": "true"}))
        self.assertIsNone(evicting("x.yml", {"group": "fallback-${{ inputs.pr }}-${{ inputs.sha }}",
                                             "cancel-in-progress": "false"}))
        # A shared dispatch group can hide behind another branch's key, and keys match whole identifiers.
        self.assertIsNotNone(evicting("x.yml", {"group": "${{ github.event_name == 'workflow_dispatch' && "
                                                         "'shadow-release-compile' || github.sha }}"}))
        self.assertIsNotNone(evicting("x.yml", {"group": "c-${{ github.ref_type }}-${{ inputs.profile }}"}))
        self.assertIsNone(evicting("x.yml", {"group": "${{ inputs.fallback && format('f-{0}-{1}', inputs.pr, "
                                                      "inputs.sha) || format('s-{0}', github.run_id) }}"}))
        self.assertIsNone(evicting("x.yml", {"group": "t-${{ github.ref == 'refs/heads/main' && 'main' || "
                                                      "format('sha-{0}', github.sha) }}"}))
        # A key nested where a shared value can win, or a negated ref test, keys nothing.
        self.assertIsNotNone(evicting("x.yml", {"group": "${{ format('compile-{0}', github.event_name == "
                                                         "'workflow_dispatch' && 'shared' || github.sha) }}"}))
        self.assertIsNotNone(evicting("x.yml", {"group": "${{ !(github.ref == 'refs/heads/main') && "
                                                         "'other-branches' || github.sha }}"}))
        self.assertIsNone(evicting("x.yml", {"group": "${{ format('c-{0}-{1}', github.workflow, "
                                                      "(github.event.pull_request.number || github.sha)) }}"}))
        # An argument format() never interpolates, or a conditional one that can be false, keys nothing.
        self.assertIsNotNone(evicting("x.yml", {"group": "${{ format('compile-{0}', github.workflow, "
                                                         "github.run_id) }}", "cancel-in-progress": "true"}))
        self.assertIsNotNone(evicting("x.yml", {"group": "${{ format('compile-{0}', github.event_name == "
                                                         "'pull_request' && github.event.pull_request.number) }}"}))
        self.assertIsNotNone(evicting("x.yml", {"group": "${{ github.ref == 'refs/heads/main' && 'main' }}"}))
        # A scalar `labels` is one label, and an empty or single-host alternative is no fallback.
        self.assertIn("glaeda-runner-cmux75", runs_on_text({"runs-on": {"group": "mac",
                                                                        "labels": "glaeda-runner-cmux75"}}))
        self.assertIsNone(POOL_FALLBACK.search(" || ''"))
        self.assertIsNone(POOL_FALLBACK.search(" || vars.CI_SEED_TRUSTED_RUNNER"))
        self.assertIsNotNone(POOL_FALLBACK.search(" || 'blacksmith-6vcpu-macos-26'"))
        self.assertIsNotNone(POOL_FALLBACK.search(" || vars.MACOS_RUNNER_26 || 'x'"))
        self.assertTrue(SINGLE_HOST.search("glaeda-runner-cmux75"))
        self.assertTrue(SINGLE_HOST.search("runs-on: cmux82"))
        self.assertFalse(SINGLE_HOST.search("glaeda-side-std-xcode-26.6"))
        self.assertFalse(SINGLE_HOST.search("blacksmith-6vcpu-macos-26"))
        # The large-Mac rule: a literal last resort fails; a picker's answer, or a 6 vCPU last resort, passes.
        owner = "github.repository_owner != 'manaflow-ai' && 'macos-26' || "
        self.assertTrue(lands_on_large_mac({"runs-on": "blacksmith-12vcpu-macos-26"}))
        self.assertTrue(lands_on_large_mac({"runs-on": "${{ " + owner + "needs.p.outputs.runner || "
                                                       "'blacksmith-12vcpu-macos-26' }}"}))
        self.assertTrue(lands_on_large_mac({"runs-on": "${{ " + owner + "vars.X || 'blacksmith-12vcpu-macos-26' }}"}))
        self.assertTrue(lands_on_large_mac({"runs-on": "${{ matrix.pool }}",
                                            "strategy": {"matrix": {"pool": ["blacksmith-12vcpu-macos-26"]}}}))
        self.assertFalse(lands_on_large_mac({"runs-on": "${{ " + owner + "needs.p.outputs.runner || "
                                                        "'blacksmith-6vcpu-macos-26' }}"}))
        # A literal hidden in a function the resolver cannot read fails closed; a matrix key runs-on never reads
        # does not count.
        self.assertTrue(lands_on_large_mac({"runs-on": "${{ " + owner + "fromJSON(needs.p.outputs.runs_on || "
                                                       "'[\"blacksmith-12vcpu-macos-26\"]') }}"}))
        self.assertFalse(lands_on_large_mac({"runs-on": "${{ matrix.pool }}", "strategy": {"matrix": {
            "pool": ["blacksmith-6vcpu-macos-26"], "note": ["blacksmith-12vcpu-macos-26"]}}}))
        self.assertTrue(lands_on_large_mac({"runs-on": "${{ matrix.pool }}", "strategy": {"matrix": {
            "include": [{"pool": "blacksmith-6vcpu-macos-26"}, {"pool": "blacksmith-12vcpu-macos-26"}]}}}))
        self.assertFalse(lands_on_large_mac({"runs-on": "${{ matrix.pool }}", "strategy": {"matrix": {
            "include": [{"pool": "blacksmith-6vcpu-macos-26", "note": "blacksmith-12vcpu-macos-26"}]}}}))
        self.assertFalse(lands_on_large_mac({"runs-on": "${{ " + owner + "needs.p.outputs.large == 'true' && "
                                                        "'blacksmith-12vcpu-macos-26' || 'blacksmith-6vcpu-macos-26' }}"}))


class WorkflowParseCacheTests(unittest.TestCase):
    def test_repeated_reads_reuse_parse_and_return_independent_documents(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "workflow.yml"
            text = "on: [push, pull_request]\njobs:\n  a: &job\n    name: yes\n  b: *job\n"
            path.write_text(text, encoding="utf-8")
            _parse_workflow.cache_clear()
            self.addCleanup(_parse_workflow.cache_clear)
            expected = yaml.load(text, Loader=yaml.BaseLoader)
            first = load(path)
            self.assertEqual(first, expected)
            first["jobs"]["a"]["name"] = "changed-by-caller"
            self.assertEqual(load(path), expected)
            info = _parse_workflow.cache_info()
            self.assertEqual((info.hits, info.misses), (1, 1))
            # Same path, changed bytes (even the same length), must be reparsed.
            path.write_text(text.replace("name: yes", "name: off"), encoding="utf-8")
            self.assertEqual(load(path)["jobs"]["b"]["name"], "off")
            self.assertEqual(_parse_workflow.cache_info().misses, 2)


if __name__ == "__main__":
    unittest.main()
