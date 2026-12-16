"""A red job's log without its passing steps' lines (failed_steps_log), and the one owner of a log line's step
(step_owners): what base_red_excuse.py compares and quotes, and what cmuxterm-hq's and leo-workspace's base-red-watch
quote and name files from, so none of them reads a passing step's expected stderr as the red
(cmuxterm-hq docs/handbook/red-quoted-from-a-passing-step.md).

This file is the source; base_red_excuse.py uses it, never a copy. Standard library only, so another repository vendors
it whole: cmuxterm-hq tools/fleet-reconcilers/failed_steps_log.py and leo-workspace tools/failed_steps_log.py are byte
copies, each beside a failed_steps_log.pin naming the cmux commit it was copied at and its sha256. Each repository's
test fails when its copy's sha256 is not its pin's, and cmux's tests/test_base_red_excuse.py (VendoredCopies) fails when
a copy it can read differs from this file at its pinned commit. A change lands here, then is copied with a new pin.
"""
from __future__ import annotations

import bisect
import re
from datetime import datetime, timedelta

# Every line boundary of a log: exactly what str.splitlines() splits on (\r\n is \r then \n), the split every reader
# of lines uses (test_reds.py's log_lines, lines_of and unjudged; failed_steps_log.py's lines_of and step_owners). No
# escape spans one. test_reds.py and failed_steps_log.py each hold this block, byte for byte: readers elsewhere load
# test_reds.py alone, and failed_steps_log.py is vendored whole. tests/test_base_red_excuse.py's SingleSourceLogReader
# fails when the two differ.
LINE_BOUNDARIES = "\n\r\v\f\x1c\x1d\x1e\x85\u2028\u2029"
# A terminal escape: a CSI sequence (colour, cursor) or an OSC one (a hyperlink, a title), as base_red_excuse reads them.
# An OSC ends at its FIRST terminator (BEL or ST, `ESC \\`), another escape or a line boundary, whichever comes first:
# a body that ran to the log's last ST deleted every line between two titles, a new failure with them, and the judge
# excused it (cmux#41382's review F1); one that ran across a bare CR deleted the failure line splitlines() puts after
# it (#41390's review F1). One opened on a line and closed on a later one is cut at each line's end, its stray BEL or
# ST removed on its own, so no escape spans a line: its title text stays, never a failure line goes. A CSI's bytes
# (0x20-0x7E) hold no boundary.
ANSI = re.compile(r"\x1b(?:\[[0-?]*[ -/]*[@-~]|\][^\x07\x1b" + LINE_BOUNDARIES + r"]*(?:\x07|\x1b\\)?|\\)|\x07")
STAMP = re.compile(r"^\d{4}-\d\d-\d\dT[\d:.]+Z ?")


def lines_of(log: str) -> list[str]:
    """The text of each `job<TAB>step<TAB>stamp text` line of `gh run view --log`."""
    found = []
    for line in log.replace("\ufeff", "").splitlines():  # a log section can open with a BOM; strip() keeps it
        parts = line.split("\t", 2)
        # `gh run view --log` prefixes each line with job and step columns.
        # The job-log API does not; preserve tabs in raw command output.
        text = parts[2] if len(parts) == 3 and STAMP.match(parts[2]) else line
        found.append(ANSI.sub("", STAMP.sub("", text)).strip())
    return found


# The line the runner opens each step's section of a job log with, after "Set up job" (the log's first lines): `Run
# <script's first line>` for a run: step, `Run owner/action@ref` for a uses: step (and a job hook's `Run '/setup.sh'`),
# `Post job cleanup.` for a post step. "Complete job" opens with no such line.
STEP_START = re.compile(r"^(?:##\[group\]Run |Post job cleanup\.$)")
# What the runner prints, outside any step's group, right before the header of a step that uses an action it had not
# downloaded at "Set up job" (a local composite's own `uses:`; cmux-next swift test, feat-cmux-next run 43082766736, job
# 130740086032: `Prepare all required actions`, `Getting action download info` and `Download action repository
# 'WarpBuilds/cache@...' (SHA:...)` at 19:01:08-10, then `##[group]Run ./.github/actions/cache-restore`). They are
# stamped in that step's times, never the step before's. A run of them right before a STEP_START line belongs to the
# step that line opens (_lead), on both readings: _aligned_starts times them with that segment, and step_owners puts
# them in that step's section, so they are never a passing step's past its end or an earlier failed step's (#41545's
# review F1: the timing moved, the ownership did not). Only these exact lines, only a run that ends at a STEP_START
# line, never before the first header ("Set up job" downloads its own), and in step_owners only lines stamped in the
# opened step's own times.
RUNNER_PREAMBLE = re.compile(r"^(?:Prepare all required actions|Getting action download info"
                             r"|Download action repository '[^']+' \(SHA:[0-9a-f]{40}\)"
                             r"|Download immutable action package '[^']+')$")


def _lead(texts: list[str], lines: list[str], header: int, floor: int, window=None) -> int:
    """The first line of the section the STEP_START line HEADER opens: HEADER, less the run of RUNNER_PREAMBLE lines
    right before it, none at or before FLOOR (the previous header). With WINDOW, a step's [started_at, completed_at +
    1s), a line stamped outside it ends the run: the opened step did not print it."""
    n = header
    while n > floor and RUNNER_PREAMBLE.match(texts[n - 1]):
        if window is not None:
            at = _line_time(lines[n - 1])
            if at is None or not window[0] <= at < window[1]:
                break
        n -= 1
    return n


# The line a self-hosted runner prints, outside any step's group, right before a job hook's own header (`Run
# '/setup.sh'`, `Run '/job_completed.sh'`): the CI runners' "Set up runner" and "Complete runner" steps.
# GitHub's own log view puts it in the hook's step, but it sits before that step's header, so _aligned_starts read it
# as the end of the step before. On feat-cmux-next run 43196103785 (job 131107474882, "cmux-next checks"), the
# checkout's post step ended at 10:04:41 and the notice was stamped 10:04:42.0000405, so no choice of headers fit, the
# base log went unplaced and every PR's red of that job was refused with "does not map one to one onto its steps".
# The runner's own fixed text, never a test, an error or a header: _aligned_starts does not time a section by it.
# Only these exact lines; any other line out of its step's times still places nothing.
HOOK_STEPS = ("Set up runner", "Complete runner")
HOOK_HEADER = re.compile(r"^##\[group\]Run '/[^'\n]+'$")
RUNNER_HOOK_NOTICE = re.compile(r"^A job (?:started|completed) hook has been configured by the self-hosted runner "
                                r"administrator$")
# A container job's (`container:` or `services:`) runner steps, "Initialize containers" and "Stop containers", print
# no `Run` header: the first opens with `##[group]Checking docker version`, the second with one `Stop and remove
# container: NAME` line per container. With STEP_START alone such a log had two printing steps more than headers, so
# every reading placed nothing and every red of every container job was refused as "does not map one to one onto its
# steps", the base's own too. 2026-12-10: cmuxterm-hq's polling-guard (container python:3.12-bookworm), PR job
# 149018586212 failed the same five steps as main run 48508223128 and stayed own_red. Each is that step's header
# alone (container_step_fits) and is placed like a job hook: by its own window and its fixed shape; only the first
# line of a run of `Stop and remove container:` lines opens a section (a job with services stops several).
CONTAINER_STEPS = {"Initialize containers": "Checking docker version", "Stop containers": "Stop and remove container: "}
CONTAINER_HEADER = re.compile(r"^(?:##\[group\]Checking docker version|Stop and remove container: \S.*)$")
# A job run through a custom container implementation (ACTIONS_RUNNER_CONTAINER_HOOKS: the ctl pool's runner-hook.sh)
# prints the hook's own `Run '/path/hook.sh'` header once per container call: "Initialize containers" (prepare_job)
# and "Stop containers" (cleanup_job) open with it alone, and every other step prints its own header and then the
# hook's (run_script_step, the step's commands run in the job's container). Read as a STEP_START line each, such a log
# had about twice as many headers as printing steps, so every reading placed nothing. hq#53134 at 0c09e4e0 (run
# 48787926062, job 149993014533, 2026-12-11): polling-guard failed one step, "Every remote action pinned to a commit
# SHA" (the base's unpinned `actions/checkout@v4`), whose section ends with the hook's "Executing the custom container
# implementation failed" after the step's exit line; base_red_excuse.py refused it own_red with "its log does not map
# one to one onto its steps". The hook is the job's: the header that opens "Initialize containers", within its times
# (container_hook). In step_starts one hook header right after a step's own header is that step's call (no section of
# its own); any other is a container step's header, and only "Initialize containers" or "Stop containers" fits it
# (container_step_fits), so a silent step's call still places nothing. Detector:
# cmux/scripts/ci/test_step_owners_container_hook.py.


def container_hook(steps: list[dict], lines: list[str], texts: list[str], windows: list) -> str | None:
    """The job's container hook header: the header that opens "Initialize containers" (the log's first, or its second
    when the job's "Set up runner" hook opens the first) when it is a `Run '/...'` header stamped within that step's
    times; None for a job with no such step, a docker one (its `Checking docker version` header), or another header."""
    names = [str(step.get("name") or "") for step in steps]
    k = next((k for k, name in enumerate(names) if name == "Initialize containers"), None)
    if k is None or windows[k] is None or any(CONTAINER_HEADER.match(text) for text in texts):
        return None
    heads = [n for n, text in enumerate(texts) if STEP_START.match(text)][:2]
    if "Set up runner" in names[:k]:
        heads = heads[1:]
    n = heads[0] if heads else None
    if n is None or not HOOK_HEADER.match(texts[n]):
        return None
    at = _line_time(lines[n])
    return texts[n] if at is not None and windows[k][0] <= at < windows[k][1] else None


def step_starts(texts: list[str], hook: str | None = None) -> list[int]:
    """The index of each line of TEXTS (lines_of) that opens a step's section: a STEP_START line, or a container
    step's header (CONTAINER_HEADER), the first of a run of `Stop and remove container:` lines alone. A container
    HOOK header (container_hook) right after another step's header, its first since, is that step's call: no start."""
    found: list[int] = []
    called = False
    for n, text in enumerate(texts):
        if hook is not None and text == hook and found and texts[found[-1]] != hook and not called:
            called = True
        elif STEP_START.match(text):
            found.append(n)
            called = False
        elif CONTAINER_HEADER.match(text):
            if not (found and text.startswith("Stop and remove container: ")
                    and texts[found[-1]].startswith("Stop and remove container: ")):
                found.append(n)
                called = False
    return found


def container_step_fits(name: str, text: str, hook: str | None = None) -> bool | None:
    """None when neither step NAME is a container step nor the header TEXT a container header; else whether they are
    each other's: a container step opens with its own header and no other step does. The job's container HOOK header
    (container_hook) is "Initialize containers"' and "Stop containers"' header and no other step's."""
    if hook is not None and text == hook:
        return name in CONTAINER_STEPS
    want = CONTAINER_STEPS.get(name)
    if want is None and not CONTAINER_HEADER.match(text):
        return None
    return want is not None and text.removeprefix("##[group]").startswith(want)


def _stamp_time(value) -> datetime | None:
    try:
        parsed = datetime.fromisoformat(str(value).strip().replace("Z", "+00:00"))
    except (AttributeError, TypeError, ValueError):
        return None
    return parsed if parsed.tzinfo else None


FAILED, ERRORED, PASSED, AMBIGUOUS = "failed", "errored", "passed", "ambiguous"
# A live runner annotation: `##[error]` at the start of a line, outside the group in which the runner echoes the
# step's script (the group its `##[group]Run ...` header opens, proven by step_owners; every other line is live). A
# continue-on-error step that failed is a success to the jobs API, but its section still has its `##[error]` lines and
# the runner's exit line, so it is ERRORED: shown, never base evidence. Text that only reads like one (`expected:
# Process completed with exit code 1.` from a passing negative case) is not (#40542's fourth Codex BLOCK, F1).
SECTION_RED = re.compile(r"^##\[error\]")
# The live line the runner ends a failed `run:` step with: a passing step's section never holds one (_aligned_starts).
RUNNER_EXIT_RED = re.compile(r"^##\[error\]Process completed with exit code \d+\.$")
# Past this many lines a log is not placed: every line is AMBIGUOUS (kept for a comment, never evidence for an excuse).
STEP_OWNERS_MAX_LINES = 2_000_000


class StepNamesUnknown:
    """STEP_NAMES_UNKNOWN: what a caller of step_owners passes as STEP_NAMES when it cannot read which of the job's
    steps its workflow names (workflow_step_names could not prove it). A choice made at the call site: step_owners and
    every reader of it take STEP_NAMES as a required keyword, so no caller forgets the workflow (#40542's Codex F1 at
    221c7e4d: next_batch's expand_job never read it, and a named "Run package tests (...)" step's red, the same on
    the base, was keyed as new)."""
    __slots__ = ()

    def __repr__(self) -> str:
        return "STEP_NAMES_UNKNOWN"


STEP_NAMES_UNKNOWN = StepNamesUnknown()


def step_owners(job: dict, log: str, *, step_names) -> list[tuple[str, int | None, str]]:
    """Each line of LOG as (line, the index of the step of JOB that printed it or None, its status) when the log maps
    one to one onto the steps that ran (the jobs API's steps[], by number, without skipped ones), AMBIGUOUS for every
    line when it does not. The one owner of a line's step: failed_steps_log, signature, step_lines and every caller of
    theirs read lines through it. A comment shows every line but PASSED ones; an excuse refuses a log with any
    AMBIGUOUS line (judge, package_tests, quarantined_only) and takes a base's FAILED lines alone as evidence.

    The runner opens every step's section with one STEP_START line ("Set up job", whose lines come first, and
    "Complete job", which shares the last section, print none). A one-to-one mapping is never inferred from counts or
    times alone: six reviews of cmux#40542, hq#8936 and LW#4177 found logs where they balance out (a composite action's
    inner `Run` line or a step's own `::group::Run` line standing in for a silent step's missing one, and a
    continue-on-error composite's diagnostic then dropped as a passing step's). The log is placed only when there is
    exactly one STEP_START line per step and each one is that step's own header, by both of:
    - its stamp falls within that step's [started_at, completed_at + 1s) and no other step's that can print one (the
      metadata keeps whole seconds; "Set up job" and "Complete job" are the runner's and print none), so only that
      step can have printed it;
    - its text fits the step's name: an unnamed `run:` or `uses:` step's name is its header (`Run
      actions/checkout@v6` opens with `##[group]Run actions/checkout@v6`), a post step (`Post ...`) opens with
      `Post job cleanup.` and no other step does, and a named step's header (`Run <its script's first line>`) cannot
      be read off its name. A name alone never proves a header is a step's: the workflow's author picks it, so a
      silent step named like a composite's inner `Run` line would take that line (#40542's third Codex BLOCK).
      Whether a step is unnamed is the workflow's to say, never its name's: STEP_NAMES (workflow_step_names, from the
      workflow at the job's head) says True for a step with a `name:` (only its stamp places it, so "Run package
      tests (...)" may open with `Run set -euo pipefail`, #40542's sixth Codex BLOCK) and False for one with none
      (its header must be its name). A step it does not name is unproven: a name that starts with "Run " is then
      taken for an unnamed step's, whose header must be it.
    STEP_NAMES is workflow_step_names' answer, {step number: whether its workflow step has a `name:`}, or
    STEP_NAMES_UNKNOWN; anything else is a TypeError.
    Any composite action, silent step, extra header, mismatch or step with no times places nothing by that reading
    (_one_to_one_starts). When STEP_NAMES carries the workflow's headers (StepNames), a log it does not place is read
    a second way (_aligned_starts): every workflow step prints its own known header first, so a composite's inner
    `Run` lines and steps sharing a second are placed when exactly one choice of own headers fits the headers and every
    line's time; any other choice that fits places nothing. A placed section
    is FAILED when the jobs API says its step did not succeed, ERRORED when its step succeeded but it has a live
    SECTION_RED line outside its script's echo, else PASSED. The last section is "Complete job"'s too: when that failed
    and the step before it succeeded, which of the two its lines belong to is not proven, so they are AMBIGUOUS
    (#40542's fourth Codex BLOCK, F2)."""
    if step_names is not STEP_NAMES_UNKNOWN and not isinstance(step_names, dict):
        raise TypeError(f"step_names must be workflow_step_names' answer or STEP_NAMES_UNKNOWN, not {step_names!r}")
    lines = log.splitlines()
    unknown = [(line, None, AMBIGUOUS) for line in lines]
    steps = [step for step in job.get("steps") or [] if step.get("conclusion") != "skipped"]
    if all(isinstance(step.get("number"), int) for step in steps):
        steps.sort(key=lambda step: step["number"])
    if len(steps) < 2 or len(lines) > STEP_OWNERS_MAX_LINES:
        return unknown
    texts = lines_of(log)
    windows = []
    for step in steps:
        start, end = _stamp_time(step.get("started_at")), _stamp_time(step.get("completed_at"))
        windows.append((start, end + timedelta(seconds=1)) if start is not None and end is not None and end >= start
                       else None)
    if None in windows:
        return unknown
    starts = _one_to_one_starts(steps, lines, texts, windows, step_names)
    if starts is None:
        starts = _aligned_starts(steps, lines, texts, windows, step_names)
    if starts is None:
        starts = _ordered_starts(steps, lines, texts, windows, step_names)
    if not starts:  # None, or [] (a job of only "Set up job" and "Complete job": no header to place a section by)
        return unknown
    # Each section opens at its header's lead (_lead): the runner's download lines before a header are the opened step's,
    # in its times, on both readings. The first header leads nothing ("Set up job" prints its own downloads).
    leads = [starts[0]] + [_lead(texts, lines, n, starts[i - 1] + 1, windows[i + 1])
                           for i, n in enumerate(starts) if i]
    bounds = [0, *leads, len(lines)]
    heads = [0, *starts]  # where each section's own text starts: its header (a lead line is never SECTION_RED)
    found = []
    for k in range(len(bounds) - 1):
        section = range(bounds[k], bounds[k + 1])
        if steps[k].get("conclusion") != "success":
            status = FAILED
        elif k == len(bounds) - 2 and steps[-1].get("conclusion") != "success":
            status = AMBIGUOUS
        else:
            status = ERRORED if _live_red(texts, heads[k], bounds[k + 1], opened=k > 0) else PASSED
        found += [(lines[n], k, status) for n in section]
    return found


def _live_red(texts: list[str], low: int, high: int, *, opened: bool, red: re.Pattern = SECTION_RED) -> bool:
    """Whether the section TEXTS[LOW:HIGH] (OPENED: by its step's own header) has a live SECTION_RED line. Every line
    is live but the runner's echo of the step's script and env: the group its own `##[group]Run ...` header opens, up
    to its `##[endgroup]` with no other group opened before it. A post step's `Post job cleanup.`, a group that is not
    the header's, or a header group with no end skips nothing (#40542's fifth Codex BLOCK: a post step's own
    `##[group]` hid its `##[error]` line)."""
    live = low
    if opened and texts[low].startswith("##[group]Run "):
        for n in range(low + 1, high):
            if texts[n].startswith("##[group]"):
                break
            if texts[n] == "##[endgroup]":
                live = n + 1
                break
    return any(red.match(texts[n]) for n in range(live, high))


def _line_time(line: str) -> datetime | None:
    """The runner's stamp on a raw log LINE (either log format), None when it has none."""
    parts = line.replace("\ufeff", "").split("\t", 2)
    stamp = STAMP.match(parts[2] if len(parts) == 3 and STAMP.match(parts[2]) else parts[0])
    return _stamp_time(stamp.group()) if stamp else None


def _one_to_one_starts(steps: list[dict], lines: list[str], texts: list[str], windows: list, step_names
                       ) -> list[int] | None:
    """step_owners' first reading (its docstring): the STEP_START line of each of STEPS[1:-1] when there is exactly
    one per step, each in its own step's times alone and fitting its name; else None."""
    proven = {} if step_names is STEP_NAMES_UNKNOWN else step_names
    hook = container_hook(steps, lines, texts, windows)
    starts = step_starts(texts, hook)
    if not starts or len(starts) != len(steps) - 2:  # no printing step (2 steps, 0 headers) proves nothing: not []
        return None
    # The runner's job hooks ("Set up runner", "Complete runner") open with `Run '/path/hook.sh'` and share a second
    # with the step next to them (cmux-infra#417, #537, #566, 2026-12-06: fork-guard.sh at 11:55:13.38 in "Set up
    # runner"'s and the checkout's seconds, job-completed.sh at 11:58:12.21 in the post step's and "Complete runner"'s):
    # their windows never count toward another step's "exactly one window holds this stamp", and a hook is placed by
    # its own window and its fixed header shape alone. Any other step still needs its stamp in exactly one window.
    # A container step (CONTAINER_STEPS) is placed the same way, by its own window and its fixed header.
    def is_hook(k: int) -> bool:
        name = str(steps[k].get("name") or "")
        return ((name in HOOK_STEPS and bool(HOOK_HEADER.match(texts[starts[k - 1]])))
                or container_step_fits(name, texts[starts[k - 1]], hook) is True)
    counted = [k for k in range(1, len(steps) - 1) if not is_hook(k)]
    opened, closed = sorted(windows[k][0] for k in counted), sorted(windows[k][1] for k in counted)
    for k, n in enumerate(starts, 1):
        name = str(steps[k].get("name") or "")  # step-name: validate
        header = texts[n].removeprefix("##[group]")
        # Whether the workflow gives this step a `name:`, as workflow_step_names proved it (absent: not proven).
        named = proven.get(steps[k].get("number"))
        container = container_step_fits(name, texts[n], hook)
        if container is not None:
            if not container:
                return None
        elif header == "Post job cleanup." or name.startswith("Post "):
            if not (header == "Post job cleanup." and name.startswith("Post ")):
                return None
        elif (named is False or (named is not True and name.startswith("Run "))) and header != name:
            return None
        at = _line_time(lines[n])
        if at is None or not windows[k][0] <= at < windows[k][1]:
            return None
        # The windows holding AT: those opened at or before it less those closed at or before it.
        if not is_hook(k) and bisect.bisect_right(opened, at) - bisect.bisect_right(closed, at) != 1:
            return None
    return starts


# Past this many STEP_START lines a log is not aligned (_aligned_starts): each is tried against each step's times.
ALIGN_MAX_STARTS = 20_000


def _header_fits(head: str, text: str, exact: bool) -> bool:
    """Whether the log's step header HEAD is the workflow's header TEXT (EXACT) or starts with it. The runner prints
    a header with every secret's value masked as `***`, and a value can be a run of the script's own text:
    cmux-infra#966's 'tests' (job 146258575090) printed `Run url=$(curl -fsSL -H "Authorization: ***" ...` for the
    workflow's `"Authorization: Bearer $GH_TOKEN"`, no header fit, and its base reds were refused ("does not map one
    to one onto its steps"). Each `***` of HEAD stands for one or more characters of TEXT, in order; a plain string
    walk, no regex."""
    if head == text or (not exact and head.startswith(text)):
        return True
    if not exact or "***" not in head:
        return False
    parts = head.split("***")
    if not text.startswith(parts[0]):
        return False
    at = len(parts[0])
    for part in parts[1:-1]:
        found = text.find(part, at + 1)
        if found < 0:
            return False
        at = found + len(part)
    return len(text) - len(parts[-1]) > at and text.endswith(parts[-1])


def _aligned_starts(steps: list[dict], lines: list[str], texts: list[str], windows: list, step_names
                    ) -> list[int] | None:
    """step_owners' second reading, for a log whose STEP_START lines are not one per step (a composite action's
    inner `Run` lines; cmux#41001's "cmux-next daemon tests", job 130369194352: 38 for 31 steps) or whose steps share
    a second (hq#9191's "Skill policy tests", job 130394322965: five steps in 07:47:29), when its workflow is proven
    (workflow_step_names' answer carries HEADERS, the header the runner opens each step with: `Run <its uses>`, `Run
    <its script's first line>`, `Post job cleanup.` for a post step). Each step's own header is the first STEP_START
    line of its section, where the runner always prints it; a step's other STEP_START lines (a composite's inner
    steps, a script's own `::group::Run`) are its section's too. The log is placed only when exactly one choice of
    own headers, in step order, has every one fitting its step's known header and every stamped line of each section,
    the header's and every line after it up to the next step's, within that step's times [started_at, completed_at +
    1s) (the last section: through "Complete job"'s), and the first STEP_START line the first step's own. Any other
    choice that fits as well (a same-second step's header that could be a composite's inner line), a header the
    workflow does not give, or a step with no times places nothing (None): the whole-log comparison then reads it."""
    headers = getattr(step_names, "headers", None)
    if not isinstance(headers, dict):
        return None
    printing = steps[1:-1]
    hook = container_hook(steps, lines, texts, windows)
    starts = step_starts(texts, hook)
    if not printing or not starts or len(starts) < len(printing) or len(starts) > ALIGN_MAX_STARTS:
        return None
    expected = []
    for step in printing:
        want = headers.get(step.get("number"))
        if want is None and str(step.get("name") or "") in HOOK_STEPS:
            # The runner's job hooks are no workflow step, so the workflow gives them no header: theirs is always
            # `Run '/path/hook.sh'`. Not cross-checked against the jobs API.
            want = ("Run '/", False, False)
        elif want is None and str(step.get("name") or "") in CONTAINER_STEPS:
            # A container job's runner steps: no workflow step either, their fixed header (CONTAINER_STEPS).
            want = ((hook.removeprefix("##[group]"), True, False) if hook is not None
                    else (CONTAINER_STEPS[str(step.get("name"))], False, False))
        if not (isinstance(want, tuple) and len(want) == 3 and isinstance(want[0], str) and want[0]):
            return None
        expected.append(want)
    # Each segment: a STEP_START line and the lines after it up to the next one, as the earliest and latest stamp. The
    # runner's action download lines right before a STEP_START line (RUNNER_PREAMBLE) are timed with the segment they
    # open, not the one before it; they stay that one's lines (no test, error or `##[group]` is ever one of them).
    # "Set up job" prints its own downloads before the first header: that one leads nothing.
    leads = [n if not k else _lead(texts, lines, n, starts[k - 1] + 1) for k, n in enumerate(starts)]
    bounds = [*leads[1:], len(lines)]
    low: list[datetime | None] = []
    high: list[datetime | None] = []
    for s in range(len(starts)):
        found = [at for n in range(starts[s], bounds[s])
                 if (at := _line_time(lines[n])) is not None and not RUNNER_HOOK_NOTICE.match(texts[n])]
        found += [at for n in range(leads[s], starts[s]) if (at := _line_time(lines[n])) is not None]
        low.append(min(found) if found else None)
        high.append(max(found) if found else None)
    if low[0] is None:
        return None
    spans = [windows[k] for k in range(1, len(steps) - 1)]
    spans[-1] = (spans[-1][0], max(spans[-1][1], windows[-1][1]))  # "Complete job" prints into the last section

    count = len(starts)
    heads = [texts[n].removeprefix("##[group]") for n in starts]

    def fitting(i: int) -> list[bool]:
        text, exact, _ = expected[i]
        return [_header_fits(head, text, exact) for head in heads]

    def reach(i: int) -> list[int]:
        """For each segment s, the first segment u >= s outside step I's times (COUNT when none): step I's own
        header at s lets the next step's be at any t with s < t <= reach[s]."""
        start, end = spans[i]
        found = [count] * (count + 1)
        for u in range(count - 1, -1, -1):
            inside = low[u] is None or (start <= low[u] and high[u] < end)
            found[u] = found[u + 1] if inside else u
        return found

    # ways[s]: how many choices (0, 1, or 2 for "more than one") place steps 0..i with step i's own header at segment
    # s; back[i][s] the segment of step i-1's in the one choice. Each step is one pass over the headers (a difference
    # array over the next step's segments, of counts and of segment-weighted counts, so a count of 1 names its one
    # predecessor): O(steps x headers), never a rescan per candidate (#41220's review F1: 10,000 same-second headers
    # over 3 steps took 17.6 s).
    first = fitting(0)
    ways = {0: 1} if first[0] else {}
    back: list[dict[int, int]] = [{}]
    for i in range(len(printing) - 1):
        far = reach(i)
        added = [0] * (count + 1)
        weighed = [0] * (count + 1)
        for s, n in ways.items():
            top = min(far[s], count - 1)
            if top >= s + 1:
                added[s + 1] += n
                added[top + 1] -= n
                weighed[s + 1] += n * s
                weighed[top + 1] -= n * s
        fit = fitting(i + 1)
        nxt: dict[int, int] = {}
        came: dict[int, int] = {}
        total = weight = 0
        for t in range(count):
            total += added[t]
            weight += weighed[t]
            if total and fit[t]:
                nxt[t] = min(2, total)
                if total == 1:
                    came[t] = weight
        ways, back = nxt, [*back, came]
        if not ways:
            return None
    last = len(printing) - 1
    far = reach(last)
    ends = {s: n for s, n in ways.items() if far[s] == count}
    if sum(ends.values()) != 1:
        return None
    s = next(iter(ends))
    own = [s]
    for i in range(last, 0, -1):
        s = back[i][s]
        own.append(s)
    chosen = [starts[s] for s in reversed(own)]
    # The one choice must also agree with what the jobs API says of each workflow step that cannot fail quietly (no
    # `continue-on-error`): failed, its section has a live `##[error]` line (the runner's exit line, an action's
    # failure); passed, it has no live runner exit line (RUNNER_EXIT_RED; below). A step that printed no header of
    # its own (a "silent" step, which the runner never makes of a step it ran) would take a composite's same-second inner line for its own and with it the
    # composite's failure: the composite's section then has no `##[error]` line, and nothing is placed
    # (LocalCompositeCannotPose).
    # A passing step may print `##[error]` lines of its own: a suite whose code under test writes Actions annotations
    # to stdout (hq's fleet-reconcilers-tests.yml 'freestyle-lane-vms suite' prints `##[error]<lane>: refused: ...`
    # from passing tests). Its section only disagrees with a pass when it holds the line the runner ends a
    # failed step with (RUNNER_EXIT_RED), which no passing step ever gets. 2026-11-28: every such line made the one
    # fitting choice disagree, so main run 46106377067's 'tests' (job 140859953348) was unplaced and hq#35967's and
    # hq#35280's reds of the same base failure were refused: "its red base verdict's log does not map one to one".
    edges = [*chosen, len(lines)]
    for i, step in enumerate(printing):
        if not expected[i][2] or step.get("conclusion") not in ("success", "failure"):
            continue
        if step.get("conclusion") == "failure":
            if not _live_red(texts, edges[i], edges[i + 1], opened=True):
                return None
        elif _live_red(texts, edges[i], edges[i + 1], opened=True, red=RUNNER_EXIT_RED):
            return None
    return chosen


def _ordered_starts(steps: list[dict], lines: list[str], texts: list[str], windows: list, step_names
                    ) -> list[int] | None:
    """step_owners' third reading, by step number: the K-th STEP_START line is the K-th printing step's header, for a
    log with exactly one STEP_START line per printing step whose steps share seconds and whose workflow headers are
    not read (STEP_NAMES_UNKNOWN, or a StepNames with no header for a step). 2026-12-09: cmux#76119's 'pr pipeline /
    linux' (run 48215893003, job 148005309368) printed 13 headers for its 13 printing steps, but six steps ran in
    02:51:59 and seven in 02:52:05-06, so no stamp was in one step's window alone (_one_to_one_starts) and, its
    workflow unread, nothing was aligned: the log was refused ("does not map one to one onto its steps") and every
    red of that job with it. The runner prints its steps in number order, each opening with its own header, so with
    the counts equal the in-order choice is the only one in which every step has a header. It is placed only when
    every check holds, else None (unplaced, as before):
    - every header's stamp is within its own step's times, and the stamps never go back;
    - each header fits its step as _one_to_one_starts reads it: `Post job cleanup.` for a `Post ...` step and no other,
      a job hook's `Run '/...'` for "Set up runner"/"Complete runner" and for no other step, a step STEP_NAMES proves
      unnamed (False) its name as its header. A step it does not prove is not held to its name: this job's step 8 is
      named "Run the routed linux steps (ci/steps.toml)" and opens with `Run scope=()`, and _one_to_one_starts took
      that "Run " name for an unnamed step's, so the log failed on its name alone. Here its place in the order, its
      stamp and the jobs API's verdict place it;
    - the sections agree with the jobs API (as _aligned_starts checks its one choice): a failed step's section has a
      live `##[error]` line, a passing one has no runner exit line (RUNNER_EXIT_RED). A composite's inner `Run` line
      standing in for a silent step's would hand the composite's failure to the wrong step and fail this."""
    proven = {} if step_names is STEP_NAMES_UNKNOWN else step_names
    printing = steps[1:-1]
    hook = container_hook(steps, lines, texts, windows)
    starts = step_starts(texts, hook)
    if not printing or len(starts) != len(printing):
        return None
    last = None
    for k, n in enumerate(starts, 1):
        name = str(steps[k].get("name") or "")  # step-name: validate
        header = texts[n].removeprefix("##[group]")
        named = proven.get(steps[k].get("number"))
        container = container_step_fits(name, texts[n], hook)
        if container is not None:
            if not container:
                return None
        elif header == "Post job cleanup." or name.startswith("Post "):
            if not (header == "Post job cleanup." and name.startswith("Post ")):
                return None
        elif name in HOOK_STEPS:
            if not HOOK_HEADER.match(texts[n]):
                return None
        elif HOOK_HEADER.match(texts[n]):
            return None
        elif named is False and header != name:
            return None
        at = _line_time(lines[n])
        if at is None or not windows[k][0] <= at < windows[k][1] or (last is not None and at < last):
            return None
        last = at
    edges = [*starts, len(lines)]
    for i, step in enumerate(printing):
        if step.get("conclusion") == "failure":
            if not _live_red(texts, edges[i], edges[i + 1], opened=True):
                return None
        elif step.get("conclusion") == "success":
            if _live_red(texts, edges[i], edges[i + 1], opened=True, red=RUNNER_EXIT_RED):
                return None
        else:
            return None
    return starts


def failed_steps_log(job: dict, log: str, *, step_names) -> str:
    """LOG without the lines of JOB's passing steps: its FAILED, ERRORED and AMBIGUOUS lines (step_owners). A job
    runs many steps, and a passing one may print error-looking stderr on purpose: test_ghostty_licenses.py's negative
    cases print "pinned license manifest digest changed" and pass. 2026-11-10: cmux#40369's static checks failed only
    in "Every page's strings generate with no missing translation" (feat-cmux-next runs 42820823641, 42820590433),
    and the excuse quoted that digest line, sending an agent after the wrong cause. A line whose step cannot be told
    is kept: what is shown of a red never hides its evidence."""
    return "\n".join(line for line, _, status in step_owners(job, log, step_names=step_names) if status != PASSED)
