#!/usr/bin/env python3
"""Unset repository variables must select the cheap path, not the expensive one.

Fork pull requests receive no repository variables, so every `vars.X` a
workflow reads can arrive empty. #13717 found CI silently running the full
macOS suite and missing every cache restore because three expressions had no
literal fallback. That fix edited the sites it found; nothing stopped the next
copy of the same expression from landing without one, and several did.

Two rules, both checked against the workflows themselves rather than a list of
known-good sites:

1. A `runs-on:` that reads a repository variable needs a literal runner label
   to fall back to. An empty `runs-on:` cannot schedule at all. A job whose
   `if:` requires `vars.X != ''` for every variable its runs-on reads is
   skipped when one is unset, so it never schedules on an empty runs-on.
2. A variable that selects how much work to do, or where a cache lives, needs
   the repository's own value written next to it as a literal. The table below
   is the one hand-maintained part, and it names three variables, not the
   dozens of sites that read them.
3. A variable compared with the string '0' must be read through
   `format('{0}', vars.X)` (or given a literal with `||`). An unset variable is
   null, and Actions compares null with '0' as numbers, 0 == 0, so a bare
   `vars.X != '0'` is false when nobody set X: the switch documented as "on
   unless set to 0" is off. #55354's PR scoping (vars.CI_FAST_TIER_PR_SCOPE) was
   off on every pull request this way, with no repository variable set.
"""

from __future__ import annotations

import re
import sys
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
WORKFLOWS = ROOT / ".github" / "workflows"
sys.path.insert(0, str(ROOT / "tests"))
from runs_on_labels import unwrap_fork_pool_reads  # noqa: E402

# variable -> the literal the repository sets, which an unset read must use.
# Each is cheap: the compile-only suite over the full macOS suite, and the
# cache the repository actually populates over no cache at all.
CHEAP_DEFAULTS = {
    "CI_PULL_REQUEST_SUITE": "compile-only",
    "CI_CACHE_BACKEND": "r2",
    "CI_CACHE_R2_PUBLIC_URL": "https://ci-cache.cmux.com",
}

VARS_REFERENCE = re.compile(r"vars\.([A-Z0-9_]+)")
RUNS_ON = re.compile(r"^\s*runs-on:\s*(.+?)\s*$")
POOL_TERMINAL_FALLBACK = re.compile(
    r"\|\|\s*fromJSON\(vars\.RUNNER_POOLS\)\.[A-Za-z0-9_]+\s*\}\}"
)

# The repository-side switch for metered macOS capacity. Unset is the cheap
# reading, so a fork pull request and a repository with no admin action both
# land on the free Blacksmith fallback.
PAID_OVERFLOW_GATE = "CI_PAID_MACOS_OVERFLOW"

# Runner variables whose purpose is the paid overflow path, and the free label
# each must fall back to (the "Intended steady state" in docs/ci-runners.md).
# Each selects a lane that runs on every push to main or in the merge queue,
# where nobody is watching a check name closely enough to notice the pool
# changed under it. The fallback is pinned because a gate with the wrong
# literal moves the lane silently: the nightly builder once fell back to 6vcpu,
# half its intended 12.
#
# This is not a list of every runner variable, and adding one here is not a
# free safety improvement. The gate asks "may we spend money", so a variable
# that selects a free pool does not belong: gating it would mean repointing
# that pool -- at owned Mac hardware, say -- required turning the paid-overflow
# flag on. MACOS_RUNNER_26 is deliberately absent for that reason. What guards
# a variable outside this table is the value policy in runner_label_policy.py.
PAID_CAPABLE_RUNNER_VARS = {
    "MACOS_RUNNER_15": "blacksmith-6vcpu-macos-15",
    "MACOS_RUNNER_DISPLAY": "blacksmith-6vcpu-macos-15",
    "MACOS_RUNNER_DUAL_XCODE": "blacksmith-6vcpu-macos-15",
    "MACOS_RUNNER_26_LARGE": "blacksmith-12vcpu-macos-26",
}

# Pool reads are the declared fallback for the same free Blacksmith sizes.
# They intentionally have no scalar label to fall back to: the pool
# reconciler may move the live member without a workflow edit.
PAID_CAPABLE_POOL_DEFAULTS = {
    "MACOS_RUNNER_15": "fromJSON(vars.RUNNER_POOLS).macos_15",
    "MACOS_RUNNER_DISPLAY": "fromJSON(vars.RUNNER_POOLS).macos_15",
    "MACOS_RUNNER_DUAL_XCODE": "fromJSON(vars.RUNNER_POOLS).macos_15",
    "MACOS_RUNNER_26_LARGE": "fromJSON(vars.RUNNER_POOLS).macos_26_large",
}

# Free fallbacks a settled move added after the table above, each with the change that made it. Every one is
# free capacity: an owned or Blacksmith pool, or a GitHub-hosted image (free for a public repository).
SETTLED_FREE_FALLBACKS = {
    # #67486 moved the macOS 15 readers of compile admission and the remote daemon tests to the macOS 26 pool.
    "MACOS_RUNNER_15": ("fromJSON(vars.RUNNER_POOLS).macos_26",),
    # #68244 retired the Blacksmith literals; #69303 gave the root and fresh-host jobs the hosted one-job image
    # (`ephemeral-required`). The Swift package tests need a macOS 15 image (SDK 15 Ghostty helper).
    "MACOS_RUNNER_DUAL_XCODE": ("macos-15",),
}

# #70115 (docs/ci/cmux-next-workflow-notes.md#note-350): with vars.CI_BLACKSMITH_MACOS not `on`, a Blacksmith
# macOS read gives way to the owned side lane, written `(vars.CI_BLACKSMITH_MACOS != 'on' && <side lane> ||
# <read>)`. Unset, the side lane wins; `on`, the read does. Both are free, so the read is the fallback judged.
OFF_SWITCH_WRAP = re.compile(
    r"\(vars\.CI_BLACKSMITH_MACOS != 'on' && "
    r"(?:\(vars\.CI_SIDE_LANE_LABELS != '' && fromJSON\(vars\.CI_SIDE_LANE_LABELS\) \|\| vars\.CI_SIDE_LANE_RUNNER\)"
    r"|vars\.CI_SIDE_LANE_RUNNER) \|\| "
    r"(fromJSON\(vars\.RUNNER_POOLS\)\.[A-Za-z0-9_]+)\)"
)

# The gate as it must appear immediately before the read. The lookbehind keeps
# `inputs.CI_PAID_MACOS_OVERFLOW == '1' && ` from passing for the repository's
# own flag.
PAID_OVERFLOW_GATE_PREFIX = re.compile(
    rf"(?<![\w.])vars\.{PAID_OVERFLOW_GATE} == '1' && $"
)

# (workflow, env key) -> why this read of a paid-capable variable is not a
# runner selection and must NOT carry the gate.
#
# The gate answers "should this job run on metered capacity". A read that
# reports the variable's value is asking a different question, and gating it
# inverts the answer: with the gate unset, `vars.GATE == '1' && vars.NAME`
# evaluates to false, so the reporter would see an empty string and conclude
# the configuration is clean no matter what the variable actually holds. The
# one place that can see runner values would go blind exactly when it matters.
GATE_EXEMPT_REPORTING_READS = {
    ("ci-health-report.yml", "CMUX_CI_RUNNER_VARIABLES"):
        "reports each runner variable's value; gating would report empty",
    ("ci-cloud-overflow-probe.yml", "CMUX_CI_RUNNER_VARIABLES"):
        "the overflow switch records each value to put back; gating would record empty",
}


def reporting_env_key(lines: list[str], number: int) -> str | None:
    """The env key whose block scalar contains line `number`, if any.

    Reads inside a `KEY: |` block are values being collected, not an
    expression selecting a runner.
    """
    indent = len(lines[number - 1]) - len(lines[number - 1].lstrip())
    for previous in range(number - 2, -1, -1):
        text = lines[previous]
        if not text.strip() or text.lstrip().startswith("#"):
            continue
        current = len(text) - len(text.lstrip())
        if current >= indent:
            continue
        matched = re.match(r"\s*([A-Za-z_][A-Za-z0-9_]*):\s*[|>]", text)
        return matched.group(1) if matched else None
    return None


def workflow_files() -> list[Path]:
    return sorted(WORKFLOWS.glob("*.y*ml"))


def follows_with_literal_default(text: str, end: int) -> bool:
    """True when `... || 'literal'` immediately follows the variable read."""
    return re.match(r"\s*\|\|\s*'[^']+'", text[end:]) is not None


def is_comparison(text: str, end: int) -> bool:
    """True for `vars.X == '...'`, where an empty value already compares false.

    A comparison is the cheap reading on its own: unset means the expensive
    branch is not selected, which is exactly the behavior this file wants.
    """
    return re.match(r"\s*\)?\s*(==|!=)", text[end:]) is not None


def default_chain_reaches_literal(text: str, end: int) -> bool:
    """True when a chain ends in a literal, a literal label list or a declared runner pool.

    A literal list (`fromJSON('["cmux-mac","xcode-27.2"]')`) is a constant non-empty runs-on, as a quoted label
    is, and so is a list read that falls back to one inside fromJSON (`fromJSON(needs.X.outputs.fallback != '' &&
    needs.X.outputs.fallback || '["cmux-mac","xcode-27.2"]')`, ios-internal-nightly's archive fallback).
    """
    rest = text[end:]
    while True:
        chained = re.match(r"\s*\|\|\s*vars\.[A-Z0-9_]+", rest)
        if chained is None:
            return re.match(
                r"\s*\|\|\s*(?:'[^']+'|fromJSON\('\[\s*\"[^']+\]'\)|fromJSON\(vars\.RUNNER_POOLS\)\.[A-Za-z0-9_]+"
                r"|fromJSON\([^()]*?\|\|\s*'\[\s*\"[^']+\]'\))",
                rest,
            ) is not None
        rest = rest[chained.end():]


JOB_KEY = re.compile(r"^  [A-Za-z0-9_-]+:\s*(?:#.*)?$")


def job_if(lines: list[str], index: int) -> str:
    """The job-level `if:` (with its continuation lines) of the job holding lines[index]."""
    start = index
    while start > 0 and not JOB_KEY.match(lines[start]):
        start -= 1
    end = index + 1
    while end < len(lines) and not JOB_KEY.match(lines[end]):
        end += 1
    for at in range(start + 1, end):
        if lines[at].startswith("    if:"):
            parts = [lines[at][len("    if:"):]]
            at += 1
            while at < end and (not lines[at].strip() or lines[at].startswith("      ")):
                parts.append(lines[at])
                at += 1
            return " ".join(part.strip() for part in parts)
    return ""


def top_level_conjuncts(condition: str) -> list[str]:
    """`a && (b || c) && d` -> ['a', '(b || c)', 'd'], ignoring quoted text."""
    condition = condition.strip()
    if condition.startswith(">-"):
        condition = condition[2:].strip()
    elif condition[:1] in (">", "|"):
        return []  # a kept trailing newline makes the whole value a non-empty string
    if condition.startswith("${{") and condition.endswith("}}"):
        condition = condition[3:-2]
    if "${{" in condition or "}}" in condition:
        return []  # text around a template: GitHub reads a string, always true
    parts, depth, quoted, current = [], 0, False, ""
    index = 0
    while index < len(condition):
        char = condition[index]
        if char == "'":
            quoted = not quoted
        elif not quoted and char == "(":
            depth += 1
        elif not quoted and char == ")":
            depth -= 1
        elif not quoted and depth == 0 and condition.startswith("&&", index):
            parts.append(current.strip())
            current = ""
            index += 2
            continue
        elif not quoted and depth == 0 and condition.startswith("||", index):
            return []  # a top-level `||` makes no conjunct required
        current += char
        index += 1
    parts.append(current.strip())
    # `a && (b && (c || d))` requires b and (c || d) too: a conjunct that is one parenthesized
    # conjunction contributes its own conjuncts (#48747's tip test-compile gate is written so).
    flat = []
    for part in parts:
        flat.append(part)
        if part.startswith("(") and part.endswith(")") and wrapped_whole(part):
            inner = top_level_conjuncts(part[1:-1])
            if len(inner) > 1:
                flat.extend(inner)
    return flat


def wrapped_whole(text: str) -> bool:
    """`(a) && (b)` starts and ends with a parenthesis but is not one parenthesized group."""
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
    return True


def gated_on_every_read(condition: str, reads: list[re.Match], expression: str = "") -> bool:
    conjuncts = top_level_conjuncts(condition)
    if all(f"vars.{read.group(1)} != ''" in conjuncts for read in reads):
        return True
    # `runs-on: ${{ vars.A || vars.B }}` is non-empty when either is set, so a
    # job gated on `(vars.A != '' || vars.B != '')` never schedules on an empty
    # runs-on either. Only a pure `||` chain of the same variables qualifies.
    names = {read.group(1) for read in reads}
    chain = re.fullmatch(r"\$\{\{\s*(vars\.[A-Z0-9_]+(?:\s*\|\|\s*vars\.[A-Z0-9_]+)*)\s*\}\}", expression.strip())
    if chain is None:
        return False
    for conjunct in conjuncts:
        inner = conjunct.strip()
        if inner.startswith("(") and inner.endswith(")"):
            inner = inner[1:-1]
        terms = [term.strip() for term in inner.split("||")]
        gated = set()
        for term in terms:
            matched = re.fullmatch(r"vars\.([A-Z0-9_]+) != ''", term)
            if matched is None:
                gated = set()
                break
            gated.add(matched.group(1))
        if gated and gated == names:
            return True
    return False


# The one routing source (scripts/ci/runner_pools.py on main): RUNNER_POOLS has no literal fallback on purpose.
# Leo, 2026-10-28: "I hate pins." An unset RUNNER_POOLS makes fromJSON() fail the run at once (a red run,
# not a job queued on a label nobody serves). A fork pull request, which gets no repository variables,
# never reaches the read: the fork pull request branch in front of it names its own label. Same rule as main's.
FORK_PULL_REQUEST_BRANCH = re.compile(
    r"github\.event_name == 'pull_request' && github\.event\.pull_request\.head\.repo\.full_name"
    r" != github\.repository(?: && !contains\(fromJSON\([\w.]+\), github\.event\.pull_request\.head\.repo\.full_name\))?"
    r" && '[^']+' \|\| "
)


# The owned-mini member a Blacksmith backlog switches on (2026-11-01): unset, the chain goes on to the
# RUNNER_POOLS read right after it, so it needs no literal of its own.
POOL_MEMBER_BEFORE_POOL = re.compile(r"CI_LINUX_GATE_OWNED_RUNNER \|\| fromJSON\(vars\.RUNNER_POOLS\)\.")


def pool_read_after_fork_branch(expression: str, read: re.Match) -> bool:
    """`fromJSON(vars.RUNNER_POOLS).<pool>` with the fork pull request branch before it, or the owned-mini
    member read directly before that pool read."""
    if read.group(1) == "CI_LINUX_GATE_OWNED_RUNNER" and POOL_MEMBER_BEFORE_POOL.match(expression, read.start(1)):
        return FORK_PULL_REQUEST_BRANCH.search(expression[: read.start()]) is not None
    if read.group(1) != "RUNNER_POOLS" or not expression[: read.start()].endswith("fromJSON("):
        return False
    return FORK_PULL_REQUEST_BRANCH.search(expression[: read.start()]) is not None


# `(<fork pull request> && '<label>' || fromJSON(vars.RUNNER_POOLS).<pool>)`: the label, for a fork's run.
FORK_WRAP = re.compile(
    r"\(github\.event_name == 'pull_request' && github\.event\.pull_request\.head\.repo\.full_name"
    r" != github\.repository && ('[^']+') \|\| fromJSON\(vars\.RUNNER_POOLS\)\.[a-z0-9_]+\)")


# The side lane's capability array read (tests/test_ci_side_lane_capability_labels.py). With its array unset it is
# vars.CI_SIDE_LANE_RUNNER, so for an unset variable it falls back exactly as that one read does.
SIDE_LANE_LABELS_READ = ("(vars.CI_SIDE_LANE_LABELS != '' && fromJSON(vars.CI_SIDE_LANE_LABELS) || "
                         "vars.CI_SIDE_LANE_RUNNER)")


def fork_view(text: str) -> str:
    return FORK_WRAP.sub(r"\1", text.replace(SIDE_LANE_LABELS_READ, "vars.CI_SIDE_LANE_RUNNER"))


def check_runs_on(path: Path, errors: list[str]) -> None:
    lines = path.read_text(encoding="utf-8").splitlines()
    for number, line in enumerate(lines, start=1):
        matched = RUNS_ON.match(line)
        if matched is None:
            continue
        # A fork pull request takes each fork-wrapped pool read's label (runs_on_labels.FORK_WRAPPED_POOL_READ).
        expression = fork_view(matched.group(1))
        line = fork_view(line)
        # A terminal declared-pool read is the route's fallback. It replaces
        # the old scalar literal even when intermediate selectors (overflow,
        # retry and admission variables) sit between the first read and the
        # final pool member.
        if POOL_TERMINAL_FALLBACK.search(expression):
            continue
        # RUNNER_POOLS is the declarative route source. Its member read is a
        # valid terminal fallback; unlike scalar vars it must not be replaced
        # with a literal label.
        # A compared read (`vars.X == 'on' && ...`) is a switch: its value is a boolean, never the label,
        # so an unset one cannot empty the runs-on (billing's Blacksmith retry, the channel heal's skip).
        reads = [read for read in VARS_REFERENCE.finditer(expression)
                 if read.group(1) != "RUNNER_POOLS"
                 and not re.match(r"\s*(?:==|!=)", expression[read.end():])]
        if not reads:
            continue
        if all(pool_read_after_fork_branch(expression, read) for read in reads):
            continue
        if any(default_chain_reaches_literal(expression, read.end()) for read in reads):
            continue
        if gated_on_every_read(job_if(lines, number - 1), reads, expression):
            continue
        # A last top-level `|| 'label'` is the fallback of the whole expression
        # (build-nightly-app: trusted tuple || hosted 'macos-26').
        if re.search(r"\|\|\s*'[^']+'\s*\}\}\s*(#.*)?$", line):
            continue
        # A last top-level `|| fromJSON('["label", ...]')` is a literal label set, the same fallback
        # (ios-internal-nightly's archive: cmux-mac AND xcode-27.2 when no picker output applies).
        if re.search(r"\|\|\s*fromJSON\('\[\s*\"[^\"']+\"(?:\s*,\s*\"[^\"']+\")*\s*\]'\)\s*\}\}\s*(#.*)?$", line):
            continue
        errors.append(
            f"{path.name}:{number}: runs-on reads "
            f"{', '.join(read.group(0) for read in reads)} with no literal runner "
            f"label to fall back to; a fork pull request gets an empty runs-on"
        )


def check_cheap_defaults(path: Path, errors: list[str]) -> None:
    text = path.read_text(encoding="utf-8")
    offset = 0
    for number, line in enumerate(text.splitlines(), start=1):
        if not line.lstrip().startswith("#"):
            for read in VARS_REFERENCE.finditer(line):
                name = read.group(1)
                expected = CHEAP_DEFAULTS.get(name)
                if expected is None:
                    continue
                if is_comparison(line, read.end()):
                    continue
                if follows_with_literal_default(line, read.end()):
                    actual = re.match(r"\s*\|\|\s*'([^']+)'", line[read.end():]).group(1)
                    if actual != expected:
                        errors.append(
                            f"{path.name}:{number}: vars.{name} falls back to "
                            f"{actual!r}, but the repository sets {expected!r}"
                        )
                    continue
                errors.append(
                    f"{path.name}:{number}: vars.{name} has no literal default; "
                    f"a fork pull request reads it as empty. Write "
                    f"`vars.{name} || '{expected}'`"
                )
        offset += len(line) + 1


def check_paid_overflow_gate(path: Path, errors: list[str]) -> None:
    """Reading a paid-capable runner variable requires the repository's own flag.

    Rule 1 covers the variable being *unset*. This covers it being *set*, which
    is the case the repository actually got wrong: between 2026-09-19 and
    2026-09-23 every variable in the table above, plus the release lane's former variable, pointed at WarpBuild, so main and the merge
    queue ran on metered capacity while pull requests ran free on Blacksmith.
    Nothing in the repository could see it, because a variable's value is not
    reviewable and every other guard here reads workflow text.

    The gate restores the polarity the rest of this file assumes: stopping spend
    is a pull request anyone with push access can merge, and starting it needs
    both an admin-set runner variable and CI_PAID_MACOS_OVERFLOW=1. Unset, the
    literal Blacksmith fallback wins, which is the cheap path.
    """
    lines = path.read_text(encoding="utf-8").splitlines()
    for number, line in enumerate(lines, start=1):
        if line.lstrip().startswith("#"):
            continue
        # The fallback a run that is not a fork's takes: each fork-wrapped pool read is its read.
        line = unwrap_fork_pool_reads(line)
        line = OFF_SWITCH_WRAP.sub(r"\1", line)
        for name, free_label in PAID_CAPABLE_RUNNER_VARS.items():
            for read in re.finditer(rf"vars\.{name}\b", line):
                if not PAID_OVERFLOW_GATE_PREFIX.search(line[: read.start()]):
                    key = reporting_env_key(lines, number)
                    if key is not None and (path.name, key) in GATE_EXEMPT_REPORTING_READS:
                        continue
                    errors.append(
                        f"{path.name}:{number}: vars.{name} is read without the "
                        f"paid overflow gate. It can hold a metered WarpBuild "
                        f"label, so write `vars.{PAID_OVERFLOW_GATE} == '1' && "
                        f"vars.{name} || '{free_label}'`"
                    )
                    continue
                fallback = re.match(r"\s*\|\|\s*(?:'([^']+)'|(fromJSON\(vars\.RUNNER_POOLS\)\.[A-Za-z0-9_]+))",
                                    line[read.end():])
                expected_pool = PAID_CAPABLE_POOL_DEFAULTS[name]
                actual = (fallback.group(1) or fallback.group(2)) if fallback else "nothing"
                accepted = (free_label, expected_pool, *SETTLED_FREE_FALLBACKS.get(name, ()))
                if fallback is None or actual not in accepted:
                    errors.append(
                        f"{path.name}:{number}: gated vars.{name} falls back to "
                        f"{actual!r}, but its free steady state is one of {', '.join(accepted)}"
                    )


def self_test_gate_matcher(errors: list[str]) -> None:
    """The reporting exemption must not become a hole in the gate.

    An exemption that quietly widened would disable the check for the exact
    variables it exists to protect, and nothing else here would notice: the
    guard would keep printing PASS. These probes pin both directions.
    """
    import tempfile

    free = PAID_CAPABLE_RUNNER_VARS["MACOS_RUNNER_15"]
    probes = (
        ("other.yml",
         f"runs-on: ${{{{ vars.MACOS_RUNNER_15 || '{free}' }}}}", 1,
         "an ungated runs-on"),
        ("other.yml",
         f"runs-on: ${{{{ vars.{PAID_OVERFLOW_GATE} == '1' && vars.MACOS_RUNNER_15"
         f" || '{free}' }}}}",
         0, "a gated runs-on"),
        ("other.yml",
         f"runs-on: ${{{{ vars.{PAID_OVERFLOW_GATE} == '1' && vars.MACOS_RUNNER_15 || "
         "(vars.CI_BLACKSMITH_MACOS != 'on' && vars.CI_SIDE_LANE_RUNNER || fromJSON(vars.RUNNER_POOLS).macos_26) }}",
         0, "a gated runs-on whose pool fallback is behind the Blacksmith off switch"),
        ("other.yml",
         f"runs-on: ${{{{ vars.{PAID_OVERFLOW_GATE} == '1' && vars.MACOS_RUNNER_15 || "
         "(vars.CI_BLACKSMITH_MACOS != 'on' && vars.CI_SIDE_LANE_RUNNER || vars.MACOS_RUNNER_26_LARGE) }}",
         2, "an off-switch wrap whose read is another paid-capable variable, ungated"),
        ("other.yml",
         f"runs-on: ${{{{ vars.{PAID_OVERFLOW_GATE} == '1' && vars.MACOS_RUNNER_15 || 'macos-15' }}}}",
         1, "a hosted fallback no settled move gave this variable"),
        ("other.yml",
         "    env:\n      SOME_OTHER_KEY: |\n        A=${{ vars.MACOS_RUNNER_15 }}",
         1, "an ungated read under a non-exempt env key"),
        ("ci-health-report.yml",
         "    env:\n      CMUX_CI_RUNNER_VARIABLES: |\n        A=${{ vars.MACOS_RUNNER_15 }}",
         0, "the exempt reporting block"),
    )
    with tempfile.TemporaryDirectory() as directory:
        for filename, body, expected, description in probes:
            probe = Path(directory) / filename
            probe.write_text(body + "\n", encoding="utf-8")
            found: list[str] = []
            check_paid_overflow_gate(probe, found)
            if len(found) != expected:
                errors.append(
                    f"paid-overflow gate self-test: {description} produced "
                    f"{len(found)} error(s), expected {expected}"
                )


def self_test_runs_on_gate(errors: list[str]) -> None:
    """A job-level `vars.X != ''` conjunct for every read (or one disjunction over a pure `||` chain) excuses a bare runs-on."""
    import tempfile

    def job(condition: str, runs_on: str = "${{ vars.A_RUNNER }}") -> str:
        return f"jobs:\n  one:\n    if: {condition}\n    runs-on: {runs_on}\n    steps: []\n"

    probes = (
        (job("github.repository_owner == 'manaflow-ai' && vars.A_RUNNER != ''"), 0, "a gated job"),
        (job(">-\n      ${{ github.repository_owner == 'manaflow-ai' &&\n          vars.A_RUNNER != '' }}"), 0,
         "a gated job with a folded if"),
        (job("github.repository_owner == 'manaflow-ai'"), 1, "an ungated job"),
        (job("vars.A_RUNNER != '' || github.event_name == 'push'"), 1, "a gate inside a top-level `||`"),
        (job("(vars.A_RUNNER != '' || vars.B != '') && github.ref == 'x'"), 1, "a gate inside parentheses"),
        (job("vars.B_RUNNER != ''"), 1, "a gate on another variable"),
        (job("vars.A_RUNNER != ''", "${{ vars.A_RUNNER || vars.B_RUNNER }}"), 1, "one of two reads gated"),
        (job("x == 'y' && (vars.A_RUNNER != '' || vars.B_RUNNER != '')", "${{ vars.A_RUNNER || vars.B_RUNNER }}"), 0,
         "a `||` chain gated on either of its variables"),
        (job("x == 'y' && (vars.A_RUNNER != '' || vars.C_RUNNER != '')", "${{ vars.A_RUNNER || vars.B_RUNNER }}"), 1,
         "a `||` chain gated on another variable"),
        (job("(vars.A_RUNNER != '' || vars.B_RUNNER != '')", "${{ vars.A_RUNNER && vars.B_RUNNER }}"), 1,
         "an `&&` read gated on either variable"),
        ("jobs:\n  one:\n    if: vars.A_RUNNER != ''\n    steps: []\n  two:\n    runs-on: ${{ vars.A_RUNNER }}\n",
         1, "another job's gate"),
        ("jobs:\n  one:\n    if: vars.A_RUNNER != ''\n    steps: []\n  two: # note\n    runs-on: ${{ vars.A_RUNNER }}\n",
         1, "another job's gate above a commented job header"),
        (job("${{ github.ref == 'x' }} && vars.A_RUNNER != ''"), 1, "text outside the template"),
        (job(">\n      ${{ github.ref == 'x' &&\n          vars.A_RUNNER != '' }}"), 1, "a folded `>` if, which keeps its newline"),
    )
    with tempfile.TemporaryDirectory() as directory:
        for body, expected, description in probes:
            probe = Path(directory) / "probe.yml"
            probe.write_text(body, encoding="utf-8")
            found: list[str] = []
            check_runs_on(probe, found)
            if len(found) != expected:
                errors.append(
                    f"runs-on gate self-test: {description} produced {len(found)} error(s), expected {expected}"
                )


def self_test_pool_reads(errors: list[str]) -> None:
    fork = ("github.event_name == 'pull_request' && github.event.pull_request.head.repo.full_name != "
            "github.repository && 'blacksmith-4vcpu-ubuntu-2404' || ")
    good = "${{ github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || " + fork + "fromJSON(vars.RUNNER_POOLS).linux }}"
    bad = "${{ github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || fromJSON(vars.RUNNER_POOLS).linux }}"
    for text, expected in ((good, True), (bad, False)):
        reads = list(VARS_REFERENCE.finditer(text))
        if all(pool_read_after_fork_branch(text, read) for read in reads) != expected:
            errors.append(f"self-test: pool read {'accepted' if not expected else 'refused'} wrongly: {text}")


# `vars.X != '0'` / `vars.X == '0'` with no format() around the read (rule 3).
BARE_ZERO_COMPARE = re.compile(r"(?<![(,]\s)(?<![(,])vars\.([A-Z0-9_]+)\s*[!=]=\s*'0'")

# Sites that read a bare `vars.X != '0'` on feat-cmux-next when rule 3 landed.
# Each is off today while unset (rule 3); turning one on is its owner's call,
# so they are named here rather than flipped. Drop a name once its sites read
# `format('{0}', vars.X)`. Do not add names: fix the new site instead.
UNSET_READS_AS_ZERO_KNOWN = {
    "CI_FAST_TIER_CARGO_BOT_READ",
    "CI_REACT_SHARD_RECEIPT",
    "CI_IOS_FAST_VERDICT",
    "CMUX_NEXT_LANGUAGE_PACKS",
    "CMUX_NEXT_TOOL_PACKS",
    "FIXIT_HANDOFF",
    "IOS_BASE_BISECT",
}


def check_unset_zero_reads(path: Path, errors: list[str]) -> None:
    for number, line in enumerate(path.read_text().splitlines(), 1):
        if line.lstrip().startswith("#"):
            continue
        for match in BARE_ZERO_COMPARE.finditer(line):
            if match.group(1) not in UNSET_READS_AS_ZERO_KNOWN:
                errors.append(
                    f"{path.relative_to(ROOT)}:{number}: vars.{match.group(1)} compared with '0' reads an "
                    f"unset variable as '0' (null and '0' both coerce to 0); write "
                    f"format('{{0}}', vars.{match.group(1)})"
                )


def self_test_unset_zero_reads(errors: list[str]) -> None:
    for text, expected in (
        ("vars.CI_X != '0'", True),
        ("vars.CI_X == '0'", True),
        ("format('{0}', vars.CI_X) != '0'", False),
        ("(vars.CI_X || '1') != '0'", False),
    ):
        if bool(BARE_ZERO_COMPARE.search(text)) != expected:
            errors.append(f"self-test: unset-as-zero read {'missed' if expected else 'flagged'}: {text}")


def main() -> int:
    errors: list[str] = []
    files = workflow_files()
    if not files:
        print(f"no workflows found under {WORKFLOWS}", file=sys.stderr)
        return 1
    self_test_gate_matcher(errors)
    self_test_runs_on_gate(errors)
    self_test_pool_reads(errors)
    self_test_unset_zero_reads(errors)
    for path in files:
        check_runs_on(path, errors)
        check_cheap_defaults(path, errors)
        check_paid_overflow_gate(path, errors)
        check_unset_zero_reads(path, errors)

    if errors:
        print("Repository variables that an unset value makes expensive:", file=sys.stderr)
        for error in errors:
            print(f"  - {error}", file=sys.stderr)
        return 1

    print(
        f"PASS: repo variable defaults ({len(files)} workflows, "
        f"{len(CHEAP_DEFAULTS)} cheap-default variables)"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
