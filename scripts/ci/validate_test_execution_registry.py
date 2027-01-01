#!/usr/bin/env python3
"""Validate that every Python regression has a declared, live execution path.

Enforcement is scoped to the pull request that causes the problem.

A test that does not run -- a file with no registry entry, an entry on a
runner lane no workflow invokes, or (with --pr-lanes) a test no pull request
runs -- only ever warns, even in the pull request that added it. Leo, 2026-11-05:
"There is no way that, like, the notion of not adding tests should block CI."
The warning says whether this change added the file and prints the [[test]]
block to paste.

The linux-guard lane is the exception, because it is not a judgment: it means
"a workflow step runs this file", so the workflows are its one source of truth
and the registry's lane is derived from them (derived_lanes). Leo, 2026-11-16:
"fewer sources of truth for individual things". An entry that disagrees with the
workflows (#30360 registered linux-guard and added no step; base went red) fails
the change that makes them disagree, and `--write` fixes it without asking for
any test to run: a test no step runs becomes manual, with how to run it.

What the runner cannot read -- malformed entries, unknown fields, entries
pointing at files that no longer exist -- is judged against the base: with
--base-sha, a finding the base's tree already has warns (a direct push to the
base made it, and no later pull request can fix it), and only a finding this
change adds fails. A test this change renames counts as one it adds.

Each warning about a test file names the commit that added the file, when the
checkout's history has it. `--warn-only` (a push to the branch) turns every
finding into a warning, so base-red-watch reads it from the run's annotations
and the push stays green.

`--write` registers every unregistered test whose lane can be derived (a
workflow already runs the file), moves each entry whose linux-guard lane the
workflows contradict, and leaves the rest for a person to place. The pre-commit
hook runs it for the tests a commit adds and the tests whose workflow lines it
adds or removes, so adding or removing the step is the only edit.

`--pr-lanes BRANCH` also warns on a test no pull request into BRANCH runs
(scripts/ci/pr_test_lanes.py reads the workflows as that event runs them),
unless tests/pr-lane-exemptions.json lists it with a reason. A broken
exemption list fails, with --base-sha only when this change broke it.
cmux-next guards / tooling-tests runs it for feat-cmux-next. It needs PyYAML, so the
pre-commit hook's copy never takes this path.

Duplicate registrations sit between the two. Two pull requests that each
register the same test merge cleanly into a duplicate nobody wrote, so a
duplicate already present on the base branch warns and one this branch
introduces fails.
"""

from __future__ import annotations

import argparse
import ast
import bisect
import json
import os
import re
import shlex
import selectors
import signal
import subprocess
import sys
import tarfile
import tempfile
import time
from collections import Counter
from contextlib import closing
from pathlib import Path

# Tests load this file through importlib, which does not add its directory
# to sys.path the way running it as a script does.
sys.path.insert(0, str(Path(__file__).resolve().parent))

from test_execution_registry import (  # noqa: E402
    FRAGMENTS, LEGACY, Fragments, entry_name, grown_fragment_entries, layout_findings, load_tree, load_tree_at,
    extract_tree_at, registry_sources,
)
import workload_entrypoints  # noqa: E402

try:
    from yaml import YAMLError as BaseYAMLError
except ImportError:  # no YAML parser here: a workflow is never parsed, so none can fail to
    BaseYAMLError = ValueError

# A base whose workflow does not parse (feat-cmux-next dd8b867f7: a colon-space in nightly.yml's
# plain scalar) cannot be judged, so its findings warn; the pull request that fixes it is never
# turned red by the base it fixes.
BASE_UNREADABLE = (OSError, ValueError, ImportError, tarfile.TarError, subprocess.CalledProcessError, BaseYAMLError)


ROOT = Path(__file__).resolve().parents[2]
WORKFLOWS = ROOT / ".github" / "workflows"
CI_GUARDS = WORKFLOWS / "ci-guards.yml"
# One invocation may run several lanes (`--lane a --lane b`), in any flag order.
RUNNER_RE = re.compile(r"scripts/ci/run_python_test_lane\.py(?P<args>[^\n]*)")
RUNNER_LANE_RE = re.compile(r"--lane[=\s]+([A-Za-z0-9_.-]+)")
TEST_PATH_RE = re.compile(r"^tests/test_[A-Za-z0-9_.-]+\.py$")
ALLOWED_FIELDS = {"path", "lane", "requirements", "reason", "serial"}
INVENTORY_LANES = {"legacy", "manual"}
SUPPORTED_REQUIREMENTS = {"fish"}
# A workflow that names a test file in a `run:` step executes it directly,
# which is exactly what the linux-guard lane means.
DIRECT_RUN_LANE = "linux-guard"
# The workflows are the one source of truth for that lane; the registry entry is derived from
# them (derived_lanes). --write gives a test no workflow runs `manual` with this reason, and moves
# an entry with exactly this reason back to linux-guard once a workflow runs the file again. A
# person's own manual reason is never touched.
DERIVED_MANUAL_REASON = "No workflow step runs it (lane derived by --write). Run it yourself: python3 {path}"
DERIVE_COMMAND = "python3 scripts/ci/validate_test_execution_registry.py --write"
# A workflow step that runs the shared contributor preflight executes every test
# its recipe (the CHECKS argv lists in scripts/verify-local.py) names, so those
# tests are live on linux-guard without the workflow naming them itself.
SHARED_RECIPE = "scripts/verify-local.py"
RECIPE_RUN_RE = re.compile(r"\bpython3?\s+scripts/verify-local\.py\b(?P<args>[^\n]*)")
RECIPE_TEST_RE = re.compile(r"tests/test_[A-Za-z0-9_.-]+\.py")
RECIPE_STEP_NAME_RE = re.compile(r"\s*(-\s+)?name:")
# Options that keep the default selection or narrow it only through `--only`.
RECIPE_VALUE_OPTIONS = {"--only", "--timeout", "--receipt", "--jobs"}
# The reviewed list of tests no pull request lane runs on purpose (--pr-lanes).
PR_LANE_EXEMPTIONS = Path("tests") / "pr-lane-exemptions.json"
# The pull request lane finding for a test nothing runs; pr_lane_findings warns on it.
UNRUN_ON_PULL_REQUESTS = "no job a pull request into"
# What validate_pr_lanes reads, extracted from the base to judge it there too.
PR_LANE_BASE_PATHS = (".github", "tests", "scripts/ci", "scripts/verify-local.py")


STEP_TABLE = "ci/steps.toml"


def runner_lanes_from_workflow_text(text: str) -> set[str]:
    lanes: set[str] = set()
    for line in text.splitlines():
        executable = line.split("#", 1)[0]
        for match in RUNNER_RE.finditer(executable):
            lanes.update(RUNNER_LANE_RE.findall(match.group("args")))
    return lanes


def workflow_files(workflows: Path = WORKFLOWS) -> list[Path]:
    return sorted(workflows.glob("*.y*ml"))


# A registry path is made of these characters only, so a run of them starting at "tests/" in a text
# holds every registry path that occurs there as one of its prefixes.
_PATH_TOKEN_RE = re.compile(r"tests/[A-Za-z0-9_./-]*")
_PATH_TOKEN_STARTS_RE = re.compile(r"(?=(tests/[A-Za-z0-9_./-]*))")


class PathIndex:
    """`path in text`, answered from one pass over `text` instead of one scan per path.

    The workflows are 10 MB of text over hundreds of files, and the validator asks whether each of
    thousands of paths occurs in them; a substring scan per question made that most of its run.
    The answer is the same as `path in text`: a path outside the index's alphabet is scanned for.
    """

    def __init__(self, text: str) -> None:
        self.text = text
        self._tokens: list[str] | None = None

    def __contains__(self, path: object) -> bool:
        if not isinstance(path, str) or not _PATH_TOKEN_RE.fullmatch(path):
            return path in self.text  # type: ignore[operator]
        if self._tokens is None:
            tokens: set[str] = set()
            text = self.text
            match_token = _PATH_TOKEN_RE.match
            pos = text.find("tests/")
            while pos != -1:
                m = match_token(text, pos)
                if m is not None:
                    tokens.add(m.group(0))
                pos = text.find("tests/", pos + 1)
            self._tokens = sorted(tokens)
        at = bisect.bisect_left(self._tokens, path)
        return at < len(self._tokens) and self._tokens[at].startswith(path)


class WorkflowTexts:
    """Every workflow file and step-table file under `workflows`, each read once.

    One validation asks the workflows about every test. Reading them per question re-read 430
    files (10 MB) once per unregistered test, ~178k reads, and agent preflight's 30 s bound on the
    validator ran out (cmux runs 49674393630, 49674408464, 2026-12-15).
    """

    def __init__(self, workflows: Path = WORKFLOWS) -> None:
        self.workflows = workflows
        self.files = [(workflow.name, workflow.read_text(encoding="utf-8")) for workflow in workflow_files(workflows)]
        table = workflows.parents[1] / STEP_TABLE
        self.steps: list[str] = []
        if table.is_file():
            self.steps.append(table.read_text(encoding="utf-8"))
            entries = table.parent / "steps.d"  # one file per step (scripts/ci/ci_steps.py ENTRIES)
            self.steps.extend(f.read_text(encoding="utf-8") for f in sorted(entries.glob("*.toml")))
        self._file_indexes = [(name, PathIndex(text)) for name, text in self.files]
        self._step_indexes = [PathIndex(text) for text in self.steps]
        self._test_file_indexes = [
            (name, idx) for (name, text), (_, idx) in zip(self.files, self._file_indexes) if "tests/" in text
        ]
        self._all_files_index = PathIndex("\n".join(text for _, text in self.files if "tests/" in text))
        self._all_steps_index = PathIndex("\n".join(text for text in self.steps if "tests/" in text))

    def running(self, path: str) -> str | None:
        if isinstance(path, str) and _PATH_TOKEN_RE.fullmatch(path):
            if path in self._all_files_index:
                for name, index in self._test_file_indexes:
                    if path in index:
                        return name
            if path in self._all_steps_index:
                return "pr-pipeline.yml"
            return None
        for name, index in self._file_indexes:
            if path in index:
                return name
        if any(path in index for index in self._step_indexes):
            return "pr-pipeline.yml"
        return None


def all_workflow_text(workflows: Path = WORKFLOWS, texts: WorkflowTexts | None = None) -> str:
    """Every workflow's text, for asking whether a path is executed anywhere.

    A Linux guard does not have to live in ci-guards.yml to be live. The
    routed CI lanes run guards too -- the Testbox checks now live in
    ci-guards.yml's `ci` group, and ci-artifact-transport.yml owns its own -- so checking
    ci-guards.yml alone rejects a test that demonstrably executes on every
    pull request.
    """
    loaded = texts if texts is not None else WorkflowTexts(workflows)
    # The step table's steps run in pr-pipeline.yml through `ci/run` (ci/steps.toml): its text is workflow text.
    texts_list = [text for _, text in loaded.files] + loaded.steps
    text = "\n".join(texts_list)
    # A step that runs a workload profile runs that profile's entrypoint and
    # everything the entrypoint names. An unresolvable profile adds nothing,
    # so the tests it would run read as unrun rather than passing unseen.
    try:
        profiles = workload_entrypoints.entrypoints(text, workflows.parents[1])
    except (OSError, UnicodeError, ValueError, KeyError):
        profiles = []
    return "\n".join([text, *recipe_tests(texts_list, workflows), *(script for _, script in profiles)])


def recipe_tests(workflow_texts: list[str], workflows: Path = WORKFLOWS) -> list[str]:
    """Tests the recipe checks run by each executable `python3 scripts/verify-local.py`.

    Only uncommented invocations outside a step `name:` count. An invocation
    with `--only` runs just the named checks. Any other option (`--affected`,
    `--list`, `--swift-changed`, an abbreviation argparse would accept) may run
    fewer checks or none, so it credits nothing.
    """
    selections: list[set[str] | None] = []
    for text in workflow_texts:
        for line in text.splitlines():
            command = line.split("#", 1)[0]
            match = RECIPE_RUN_RE.search(command)
            if not match or RECIPE_STEP_NAME_RE.match(command):
                continue
            try:
                args = shlex.split(match.group("args"))
            except ValueError:
                continue
            selection = recipe_selection(args)
            if selection is not False:
                selections.append(selection)
    recipe = workflows.parents[1] / SHARED_RECIPE
    if not selections or not recipe.is_file():
        return []
    try:
        checks = recipe_checks(recipe.read_text(encoding="utf-8"))
    except (SyntaxError, ValueError):
        return []
    return [
        test
        for name, argv in checks
        if any(selected is None or name in selected for selected in selections)
        for arg in argv
        for test in RECIPE_TEST_RE.findall(arg)
    ]


def recipe_selection(args: list[str]) -> set[str] | None | bool:
    """Checks an invocation runs: None for all, a set for `--only`, False if unknown."""
    only: set[str] = set()
    index = 0
    while index < len(args):
        arg = args[index]
        flag, has_value, value = arg.partition("=")
        if flag == "--all" and not has_value:
            pass
        elif flag in RECIPE_VALUE_OPTIONS:
            if not has_value:
                index += 1
                if index >= len(args):
                    return False
                value = args[index]
            if flag == "--only":
                only.add(value)
        else:
            # Shell plumbing after the command (`&&`, `|`, a redirect) ends it.
            if arg in {"&&", "||", "|", ";"} or arg.startswith((">", "2>")):
                break
            return False
        index += 1
    return only or None

def recipe_checks(source: str) -> list[tuple[str, list[str]]]:
    """(name, argv) for each entry of the recipe's literal CHECKS tuple."""
    for node in ast.parse(source).body:
        if (
            isinstance(node, ast.Assign)
            and any(isinstance(target, ast.Name) and target.id == "CHECKS" for target in node.targets)
        ):
            return [(entry[0], list(entry[-1])) for entry in ast.literal_eval(node.value)]
    return []


def runner_lanes(workflows: Path = WORKFLOWS, texts: WorkflowTexts | None = None) -> set[str]:
    lanes: set[str] = set()
    for _, text in (texts if texts is not None else WorkflowTexts(workflows)).files:
        lanes.update(runner_lanes_from_workflow_text(text))
    return lanes


def workflow_running(path: str, workflows: Path = WORKFLOWS, texts: WorkflowTexts | None = None) -> str | None:
    """The first workflow whose text already runs `path`, if any."""
    return (texts if texts is not None else WorkflowTexts(workflows)).running(path)


def registration_hint(path: str, workflows: Path = WORKFLOWS, live_lanes: set[str] | None = None,
                      texts: WorkflowTexts | None = None) -> str:
    """The exact TOML block to paste, with a lane filled in where we can derive one."""
    workflow = workflow_running(path, workflows, texts)
    if workflow is not None:
        lane = DIRECT_RUN_LANE
        rationale = f"Lane derived from .github/workflows/{workflow}, which already runs {path}."
    else:
        lane = "<lane>"
        lanes = sorted(live_lanes or runner_lanes(workflows, texts))
        choices = ", ".join(lanes) if lanes else "(no runner lane is wired up)"
        rationale = (
            f"No workflow runs {path} directly, so pick the lane that should own it.\n"
            f"      Runner lanes: {choices}.\n"
            f'      Use lane = "{DIRECT_RUN_LANE}" once a ci-guards.yml step runs the file,\n'
            f'      or lane = "manual" with a reason = "..." when it cannot run in CI.'
        )
    return (
        "\n      Run python3 scripts/ci/validate_test_execution_registry.py --write, or paste into\n"
        f"      {registry_file_hint(path, workflows.parents[1])}:\n\n"
        "          [[test]]\n"
        f'          path = "{path}"\n'
        f'          lane = "{lane}"\n\n'
        f"      {rationale}"
    )


def registry_file_hint(path: str, root: Path = ROOT) -> str:
    """The registry file a test's entry goes in: a file of its own, or the old single file."""
    if not (root / FRAGMENTS).is_dir():
        return LEGACY
    return f"{FRAGMENTS}/{entry_name(path)}"


def merge_base(base_sha: str, root: Path = ROOT) -> str | None:
    """The merge base of `base_sha` and HEAD, or None on a shallow clone."""
    try:
        result = subprocess.run(
            ["git", "merge-base", base_sha, "HEAD"],
            cwd=root,
            text=True,
            capture_output=True,
            check=True,
        )
    except (OSError, subprocess.CalledProcessError):
        return None
    return result.stdout.strip() or None


def comparison_point(base_sha: str, root: Path = ROOT) -> str:
    """Where to diff this branch from.

    `git merge-base <base_sha> HEAD` is the `<base_sha>...HEAD` base. When the
    clone is too shallow for a merge base -- CI fetches the base commit at
    depth 1 -- fall back to the base commit itself, which still names only
    files this branch has and the base branch does not.
    """
    return merge_base(base_sha, root) or base_sha


def register_derivable(root: Path = ROOT, only: set[str] | None = None) -> list[str]:
    """Append an entry for each unregistered test a workflow already runs; return their paths.
    With `only`, consider just those repository-relative paths: the pre-commit hook passes the
    commit's own tests, so it never writes the base's unregistered ones into a pull request."""
    workflows = root / ".github" / "workflows"
    registered = {entry.get("path") for entry in load_tree(root)}
    discovered = sorted(
        path.relative_to(root).as_posix() for path in (root / "tests").glob("test_*.py") if path.is_file()
    )
    texts = WorkflowTexts(workflows)
    added = [path for path in discovered
             if path not in registered and (only is None or path in only) and workflow_running(path, workflows, texts)]
    if added and (root / FRAGMENTS).is_dir():
        # Each new entry goes in a file of its own (RFD 0212), never an area fragment.
        fragments = Fragments(root)
        for path in added:
            fragments.put(path, f'[[test]]\npath = "{path}"\nlane = "{DIRECT_RUN_LANE}"')
        fragments.write()
    elif added:
        manifest = root / LEGACY
        text = manifest.read_text(encoding="utf-8")
        blocks = "".join(f'\n[[test]]\npath = "{path}"\nlane = "{DIRECT_RUN_LANE}"\n' for path in added)
        manifest.write_text(text.rstrip("\n") + "\n" + blocks, encoding="utf-8")
    return added


def derived_reason(path: str) -> str:
    return DERIVED_MANUAL_REASON.format(path=path)


def derived_lanes(entries: list[dict[str, object]], live_text: str) -> dict[str, str]:
    """{path: the lane the workflows give it} for each entry whose stored lane disagrees with them.

    `live_text` is all_workflow_text(): what the workflows run, directly or through the shared
    recipe and workload profiles. #30360 registered a test as linux-guard and added no step that
    runs it; the hand-kept lane and the workflows disagreed, and nothing caught it until base was red.
    """
    drift: dict[str, str] = {}
    live = PathIndex(live_text)
    for entry in entries:
        path, lane = entry.get("path"), entry.get("lane")
        if not isinstance(path, str):
            continue
        runs = path in live
        if lane == DIRECT_RUN_LANE and not runs:
            drift[path] = "manual"
        elif lane == "manual" and entry.get("reason") == derived_reason(path) and runs:
            drift[path] = DIRECT_RUN_LANE
    return drift


def unrun_linux_guard(path: str) -> str:
    return (f"{path}: linux-guard lane is not run by any workflow. The lane is derived from the workflows: "
            f"run {DERIVE_COMMAND} (it makes the entry manual with how to run it), or add the step that runs it")


def stale_derived_manual(path: str) -> str:
    return (f"{path}: a workflow runs it now, but its entry is still the manual one --write derived. "
            f"Run {DERIVE_COMMAND}")


def relane_block(block: str, lane: str, reason: str | None) -> str:
    """One [[test]] block with its lane replaced and its reason set (manual) or dropped."""
    lines = [line for line in block.splitlines() if not re.match(r"\s*reason\s*=", line)]
    out: list[str] = []
    for line in lines:
        if re.match(r"\s*lane\s*=", line):
            out.append(f'lane = "{lane}"')
            if reason is not None:
                out.append(f"reason = {json.dumps(reason)}")
        else:
            out.append(line)
    return "\n".join(out)


def rederive_lanes(root: Path = ROOT, only: set[str] | None = None) -> list[tuple[str, str]]:
    """Rewrite each registry entry whose lane disagrees with the workflows; return (path, new lane).

    With `only`, just those paths (the pre-commit hook passes the tests its commit adds or whose
    workflow lines it adds or removes). Every registry file is edited in place, block by block, so
    comments, field order and the layout stay as they were.
    """
    from test_execution_registry import block_path, split_blocks  # noqa: PLC0415

    drift = derived_lanes(load_tree(root), all_workflow_text(root / ".github" / "workflows"))
    if only is not None:
        drift = {path: lane for path, lane in drift.items() if path in only}
    if not drift:
        return []
    changed: list[tuple[str, str]] = []
    for name, text in registry_sources(root):
        _, blocks, _ = split_blocks(text)
        new_text = text
        for block in blocks:
            path = block_path(block)
            if path not in drift:
                continue
            lane = drift[path]
            new_block = relane_block(block, lane, derived_reason(path) if lane == "manual" else None)
            new_text = new_text.replace(block, new_block, 1)
            changed.append((path, lane))
        if new_text != text:
            (root / name).write_text(new_text, encoding="utf-8")
    return changed


def newly_added_tests(base_sha: str, root: Path = ROOT) -> set[str]:
    """Test files this branch adds or renames, relative to the merge base with `base_sha`."""
    output = subprocess.check_output(
        [
            "git",
            "diff",
            "--name-only",
            "--diff-filter=AR",
            "-M",
            comparison_point(base_sha, root),
            "HEAD",
            "--",
            "tests",
        ],
        cwd=root,
        text=True,
    )
    return {line.strip() for line in output.splitlines() if TEST_PATH_RE.fullmatch(line.strip())}


def duplicated_paths(entries: list[dict[str, object]]) -> set[str]:
    counts = Counter(
        str(entry["path"]) for entry in entries if isinstance(entry.get("path"), str)
    )
    return {path for path, count in counts.items() if count != 1}


def base_duplicated_paths(base_sha: str, root: Path = ROOT) -> set[str]:
    """Paths already registered twice on the base branch.

    Two pull requests that each register the same test merge cleanly and land a
    duplicate nobody wrote, so a duplicate this branch did not create is not
    this branch's failure. `tests/test_sync_test_wiring.py` reached main this
    way through #13738 and #13739.
    """
    return duplicated_paths(load_tree_at(root, comparison_point(base_sha, root)))


def validate(
    root: Path = ROOT,
    base_sha: str = "",
    added: set[str] | None = None,
    base_duplicates: set[str] | None = None,
    *,
    _skip_warnings: bool = False,
) -> tuple[list[str], list[str], Counter[str]]:
    """Return (hard errors, warnings, lane counts) for the registry under `root`."""
    workflows = root / ".github" / "workflows"

    # A misplaced or unsorted entry fails the change that makes it; registry_findings turns one the base
    # already has into a warning. Where an entry sits never changes what runs, but a warning let cmux#78525
    # land a second, misplaced copy of a cmux.toml entry in ci.toml, and the registry's own test then went
    # red only on pull requests that edited that test (cmux#76071).
    errors: list[str] = layout_findings(root)
    warnings: list[str] = []

    entries = load_tree(root)

    discovered = {
        path.relative_to(root).as_posix()
        for path in (root / "tests").glob("test_*.py")
        if path.is_file()
    }

    paths: list[str] = []
    by_path: dict[str, dict[str, object]] = {}
    for index, entry in enumerate(entries, start=1):
        unknown = sorted(set(entry) - ALLOWED_FIELDS)
        if unknown:
            errors.append(f"entry {index}: unknown fields: {', '.join(unknown)}")

        path = entry.get("path")
        lane = entry.get("lane")
        if not isinstance(path, str) or not TEST_PATH_RE.fullmatch(path):
            errors.append(f"entry {index}: invalid test path {path!r}")
            continue
        if not isinstance(lane, str) or not lane:
            errors.append(f"{path}: lane must be a non-empty string")
            continue

        requirements = entry.get("requirements", [])
        if not isinstance(requirements, list) or not all(isinstance(value, str) for value in requirements):
            errors.append(f"{path}: requirements must be a list of strings")
        else:
            unknown_requirements = sorted(set(requirements) - SUPPORTED_REQUIREMENTS)
            if unknown_requirements:
                errors.append(f"{path}: unsupported requirements: {', '.join(unknown_requirements)}")

        if "serial" in entry and not isinstance(entry["serial"], bool):
            errors.append(f"{path}: serial must be true or false")
        if lane == "manual" and not isinstance(entry.get("reason"), str):
            errors.append(f"{path}: manual tests require a reason")
        if lane != "manual" and "reason" in entry:
            errors.append(f"{path}: reason is only valid for manual tests")

        paths.append(path)
        by_path[path] = entry

    if base_sha and (root / FRAGMENTS).is_dir():
        try:
            grown = grown_fragment_entries(root, comparison_point(base_sha, root))
        except (OSError, ValueError, subprocess.CalledProcessError) as error:
            warnings.append(f"could not read the base registry at {base_sha}: {error}")
            grown = set()
        for path in sorted(grown):
            errors.append(
                f"{path}: added to an area fragment of {FRAGMENTS}/; a new entry goes in its own file, "
                f"{FRAGMENTS}/{entry_name(path)}, so two pull requests never append to one file (RFD 0212). "
                f"Fix: python3 scripts/ci/test_execution_registry.py fix --base {base_sha}")

    if base_duplicates is None and base_sha:
        try:
            base_duplicates = base_duplicated_paths(base_sha, root)
        except (OSError, ValueError, subprocess.CalledProcessError) as error:
            warnings.append(f"could not read the base registry at {base_sha}: {error}")
    already_duplicated = base_duplicates or set()

    for path in sorted(path for path, count in Counter(paths).items() if count != 1):
        if path in already_duplicated:
            warnings.append(
                f"{path}: registered more than once. The duplicate is already on the base "
                "branch, so this is a warning and does not fail the build. Delete one of "
                "its [[test]] blocks in the registry (tests/test-execution.d/)."
            )
        else:
            errors.append(f"{path}: registered more than once")

    # A stale entry can only be produced by the pull request that deletes or
    # renames the test, so it stays a hard failure.
    for path in sorted(set(paths) - discovered):
        errors.append(f"{path}: registry entry points to a missing test")

    texts = WorkflowTexts(workflows)

    if not _skip_warnings:
        live_runner_lanes = runner_lanes(workflows, texts)

        if added is None and base_sha:
            try:
                added = newly_added_tests(base_sha, root)
            except (OSError, subprocess.CalledProcessError) as error:
                warnings.append(f"could not compare new tests against {base_sha}: {error}")

        # A test that does not run warns whoever added it: a missing entry or a
        # dead lane leaves one test unrun, which is not worth a red build.
        for path in sorted(discovered - set(paths)):
            hint = registration_hint(path, workflows, live_runner_lanes, texts)
            if added is not None and path in added:
                warnings.append(
                    f"{path}: added by this pull request with no execution registry entry. "
                    f"This is a warning and does not fail the build.{hint}"
                )
            else:
                warnings.append(
                    f"{path}: test exists but has no execution registry entry. "
                    "It was not added by this pull request, so this is a warning "
                    f"and does not fail the build.{hint}"
                )

    # A linux-guard lane, or a manual one --write derived, that disagrees with the workflows is drift
    # between two copies of one fact, so it fails (judged against the base: only the change that
    # makes the copies disagree fails). --write fixes it, and it never asks for a test to run: a test
    # no step runs becomes manual with how to run it.
    guard_text = all_workflow_text(workflows, texts)
    for path, lane in sorted(derived_lanes(list(by_path.values()), guard_text).items()):
        errors.append(unrun_linux_guard(path) if lane == "manual" else stale_derived_manual(path))
    if not _skip_warnings:
        for path, entry in sorted(by_path.items()):
            lane = entry.get("lane")
            if lane in INVENTORY_LANES or lane == DIRECT_RUN_LANE:
                continue
            if lane not in live_runner_lanes:
                warnings.append(f"{path}: lane {lane!r} has no workflow invocation")

    if added is not None:
        for path in sorted(added):
            entry = by_path.get(path)
            if entry and entry.get("lane") == "legacy":
                errors.append(f"{path}: newly added tests may not enter the legacy migration lane")

    lane_counts = Counter(str(entry["lane"]) for entry in entries if "lane" in entry)
    return errors, warnings, lane_counts


def pr_lane_exemptions(root: Path) -> tuple[dict[str, str], list[str]]:
    """{test: reason} from the reviewed exemption list, and the list's own errors."""
    path = root / PR_LANE_EXEMPTIONS
    if not path.is_file():
        return {}, []
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, ValueError) as error:
        return {}, [f"{PR_LANE_EXEMPTIONS}: {error}"]
    exempt: dict[str, str] = {}
    errors: list[str] = []
    groups = data.get("exemptions") if isinstance(data, dict) else None
    if not isinstance(groups, list):
        return {}, [f"{PR_LANE_EXEMPTIONS}: expected an \"exemptions\" list"]
    for index, group in enumerate(groups, start=1):
        reason = group.get("reason") if isinstance(group, dict) else None
        tests = group.get("tests") if isinstance(group, dict) else None
        if not isinstance(reason, str) or not reason.strip():
            errors.append(f"{PR_LANE_EXEMPTIONS}: exemption {index} needs a reason")
            continue
        if not isinstance(tests, list) or not all(isinstance(test, str) for test in tests):
            errors.append(f"{PR_LANE_EXEMPTIONS}: exemption {index} needs a list of tests")
            continue
        for test in tests:
            if test in exempt:
                errors.append(f"{PR_LANE_EXEMPTIONS}: {test} is listed more than once")
            exempt[test] = reason
    return exempt, errors


def pr_lane_tests(root: Path, branch: str) -> tuple[str, set[str]]:
    """The text a pull request into `branch` executes, and the runner lanes it invokes."""
    import pr_test_lanes  # noqa: PLC0415 - needs PyYAML; the pre-commit hook copy never loads it

    texts = pr_test_lanes.pull_request_texts(root, branch)
    workflows = root / ".github" / "workflows"
    reached = list(texts) + recipe_tests(texts, workflows)
    for text in texts:
        try:
            reached += [script for _, script in workload_entrypoints.entrypoints(text, root)]
        except (OSError, UnicodeError, ValueError, KeyError):
            pass
    lanes: set[str] = set()
    for text in texts:
        lanes.update(runner_lanes_from_workflow_text(text))
    return "\n".join(reached), lanes


def validate_pr_lanes(root: Path, branch: str) -> list[str]:
    """Errors for tests no pull request into `branch` runs.

    The linux-guard check above accepts a test any workflow names, including a
    main-push job, a schedule or a `paths:` filter. a2d6b35 broke
    tests/test_webviews_tests_per_file.py, which only web-validation.yml's
    main-push job and the nightly car guards ran, and every feat-cmux-next pull
    request stayed green (#23430). A test passes here when a job a pull request
    into `branch` can run executes it (scripts/ci/pr_test_lanes.py), when its
    registry lane is a runner lane such a job invokes, when it is a manual test
    (the registry holds its reason), or when tests/pr-lane-exemptions.json
    lists it with a reason.
    """
    exempt, errors = pr_lane_exemptions(root)
    text, lanes = pr_lane_tests(root, branch)
    lane_of = {str(entry.get("path")): entry.get("lane") for entry in load_tree(root)}
    discovered = sorted(
        path.relative_to(root).as_posix() for path in (root / "tests").glob("test_*.py") if path.is_file()
    )
    for path in sorted(set(exempt) - set(discovered)):
        errors.append(f"{PR_LANE_EXEMPTIONS}: {path} does not exist; remove it from the list")
    live = PathIndex(text)
    for path in discovered:
        lane = lane_of.get(path)
        runs = path in live or (isinstance(lane, str) and lane in lanes)
        if runs and path in exempt:
            errors.append(
                f"{path}: a pull request into {branch} runs it now; remove it from {PR_LANE_EXEMPTIONS}"
            )
        elif not runs and path not in exempt and lane != "manual":
            errors.append(
                f"{path}: {UNRUN_ON_PULL_REQUESTS} {branch} runs executes it, so a change that breaks it "
                "lands green. Run it from a step of a job that runs on those pull requests (routed by the "
                "paths of the code it tests), or list it in "
                f"{PR_LANE_EXEMPTIONS} with the reason it cannot run there."
            )
    return errors


_SLIM_BASE_PATHS = (
    ".github/workflows",
    ".github/actions",
    "tests/test-execution.d",
    "tests/test-execution.toml",
    "tests/pr-lane-exemptions.json",
    "scripts/verify-local.py",
    "scripts/ci/cmux-workload-profiles.json",
    "scripts/ci/workloads",
)
# When main() runs both registry_findings and pr_lane_findings against the same base commit,
# reuse one extracted base tree instead of extracting and deleting thousands of files twice.
_SHARED_BASE_TREES: dict[tuple[str, str], Path | None] | None = None
_SHARED_BASE_DIRS: list[tempfile.TemporaryDirectory] | None = None


def _populate_slim_base_tree(root: Path, point: str, base: Path) -> bool:
    """Extract only the files validate() and validate_pr_lanes() actually read from `point` into `base`.

    Preserves extract_tree_at() (single prefetch + batch cat-file for blobless clones) while creating
    empty placeholders for tests/test_*.py instead of fetching and writing megabytes of test sources.
    """
    listed = subprocess.run(
        ["git", "ls-tree", "-r", "-z", "--format=%(objectmode) %(path)", point, "--", *PR_LANE_BASE_PATHS],
        cwd=root,
        capture_output=True,
    )
    if listed.returncode != 0 or not listed.stdout:
        return False
    has_tests = False
    present_slim: set[str] = set()
    test_regular_files: list[str] = []
    all_regular: set[str] = set()
    for record in listed.stdout.split(b"\0"):
        if not record:
            continue
        mode_bytes, sep, path_bytes = record.partition(b" ")
        if not sep:
            continue
        rel = path_bytes.decode("utf-8", "surrogateescape")
        if rel == "tests" or rel.startswith("tests/"):
            has_tests = True
        if mode_bytes not in (b"100644", b"100755"):
            continue
        all_regular.add(rel)
        if rel.startswith("tests/test_") and rel.endswith(".py") and "/" not in rel[6:]:
            test_regular_files.append(rel)
        for prefix in _SLIM_BASE_PATHS:
            if rel == prefix or rel.startswith(prefix + "/"):
                present_slim.add(prefix)
                break
    if not has_tests:
        return False
    extract_paths = [path for path in _SLIM_BASE_PATHS if path in present_slim]
    if extract_paths:
        extract_tree_at(root, point, extract_paths, base)
    if test_regular_files:
        (base / "tests").mkdir(parents=True, exist_ok=True)
        for rel in test_regular_files:
            with open(base / rel, "wb"):
                pass
    # If workload profiles reference entrypoints outside scripts/ci/workloads/, extract them too.
    profiles_file = base / workload_entrypoints.PROFILES
    if profiles_file.is_file():
        try:
            profiles_data = json.loads(profiles_file.read_text(encoding="utf-8"))
            extra_eps: list[str] = []
            for profile in profiles_data.get("profiles", []):
                ep = profile.get("entrypoint") if isinstance(profile, dict) else None
                if isinstance(ep, str) and ep in all_regular and not (base / ep).exists():
                    extra_eps.append(ep)
            if extra_eps:
                extract_tree_at(root, point, extra_eps, base)
        except (OSError, ValueError, KeyError, TypeError):
            pass
    try:
        registry_sources(base)
    except OSError:
        return False
    return True


def base_tree_findings(root: Path, base_sha: str, judge) -> set[str]:
    """`judge(tree)` on the base's tree (this checkout's code, the base's workflows and tests)."""
    point = comparison_point(base_sha, root)
    if _SHARED_BASE_TREES is not None and _SHARED_BASE_DIRS is not None:
        cache_key = (str(root), point)
        if cache_key not in _SHARED_BASE_TREES:
            tmpdir = tempfile.TemporaryDirectory(prefix="registry-base-")
            _SHARED_BASE_DIRS.append(tmpdir)
            base = Path(tmpdir.name)
            _SHARED_BASE_TREES[cache_key] = base if _populate_slim_base_tree(root, point, base) else None
        cached_base = _SHARED_BASE_TREES[cache_key]
        return set(judge(cached_base)) if cached_base is not None else set()
    with tempfile.TemporaryDirectory(prefix="registry-base-") as directory:
        base = Path(directory)
        if not _populate_slim_base_tree(root, point, base):
            return set()
        return set(judge(base))


def base_pr_lane_errors(root: Path, branch: str, base_sha: str) -> set[str]:
    """validate_pr_lanes on the base's tree."""
    return base_tree_findings(root, base_sha, lambda base: validate_pr_lanes(base, branch))


def registry_findings(root: Path, base_sha: str = "") -> tuple[list[str], list[str], Counter[str]]:
    """(errors, warnings, lane counts) of the registry, judged against the base.

    A finding the base's tree already has warns; only one this change adds fails. An unregistered
    test is judged by `validate` itself (added or renamed here, or not), so the base's own copy of
    the check runs with nothing added.
    """
    errors, warnings, lane_counts = validate(root, base_sha)
    if not base_sha or not errors:
        return errors, warnings, lane_counts
    try:
        on_base = base_tree_findings(
            root, base_sha, lambda base: validate(base, added=set(), base_duplicates=set(), _skip_warnings=True)[0])
    except BASE_UNREADABLE as error:
        note = (f"could not judge the registry at the base {base_sha}: {error}; "
                "every finding below is a warning")
        return [], [note, *warnings, *errors], lane_counts
    return (
        [error for error in errors if error not in on_base],
        [*warnings, *(f"{error} (already so on the base, so this warns)" for error in errors if error in on_base)],
        lane_counts,
    )


# Attribution is optional presentation after validation, including in pre-commit. Give the
# entire history lookup one budget, even when a partial clone's Git never produces a byte.
ATTRIBUTION_TIMEOUT_SECONDS = 2.0
_ATTRIBUTION_TOKEN_BYTES = 65536


def attribution_chunks(command: list[str], root: Path, deadline: float):
    """Read optional Git output within one deadline; own and reap its entire helper group."""
    if time.monotonic() >= deadline:
        return
    try:
        history = subprocess.Popen(command, cwd=root, stdout=subprocess.PIPE,
                                   stderr=subprocess.DEVNULL, stdin=subprocess.DEVNULL,
                                   start_new_session=True,
                                   env={**os.environ, "GIT_NO_LAZY_FETCH": "1", "GIT_TERMINAL_PROMPT": "0"})
    except OSError:
        return
    try:
        assert history.stdout is not None
        with selectors.DefaultSelector() as selector:
            selector.register(history.stdout, selectors.EVENT_READ)
            while True:
                remaining = deadline - time.monotonic()
                if remaining <= 0 or not selector.select(remaining):
                    break
                chunk = os.read(history.stdout.fileno(), _ATTRIBUTION_TOKEN_BYTES)
                if not chunk:
                    break
                yield chunk
    except OSError:
        pass  # Validation findings remain valid when optional history cannot be read.
    finally:
        # Closing the pipe alone leaves a stalled git running. Kill before wait/reap so
        # the PID cannot be reused, and include helpers that inherited Git's output pipe.
        try:
            os.killpg(history.pid, signal.SIGKILL)
        except (ProcessLookupError, PermissionError):
            pass
        history.wait()
        if history.stdout is not None:
            history.stdout.close()


def shallow_boundary(root: Path, *, deadline: float | None = None) -> set[str]:
    """The commits a shallow clone cut its history at: each looks as if it added every file."""
    if deadline is None:
        deadline = time.monotonic() + ATTRIBUTION_TIMEOUT_SECONDS
    output = b""
    with closing(attribution_chunks(["git", "rev-parse", "--git-path", "shallow"], root, deadline)) as chunks:
        for chunk in chunks:
            output += chunk
            if len(output) > _ATTRIBUTION_TOKEN_BYTES:
                return set()
    try:
        name = output.decode("utf-8").strip()
        return set((root / name).read_text(encoding="utf-8").split())
    except (OSError, UnicodeError):
        return set()


def added_by_each(paths: set[str], root: Path, boundary: set[str], *,
                  deadline: float | None = None) -> dict[str, str]:
    """Stream the newest addition of each path, stopping at completion or the shared deadline.

    Never collect the full log before parsing: the requested paths can all be found in its
    first commit. Keep complete results on timeout, and bound memory even for a huge subject.
    """
    if not paths:
        return {}
    if deadline is None:
        deadline = time.monotonic() + ATTRIBUTION_TIMEOUT_SECONDS
    found: dict[str, str] = {}
    command = ["git", "log", "--diff-filter=A", "--no-renames", "--name-only", "-z",
               "--format=%x01%H%x09%s", "HEAD", "--", *sorted(paths)]
    pending = b""
    dropping = False
    sha = subject = ""
    with closing(attribution_chunks(command, root, deadline)) as chunks:
        for chunk in chunks:
            tokens = (pending + chunk).split(b"\0")
            pending = tokens.pop()
            for token in tokens:
                if dropping:
                    dropping = False
                    continue
                if len(token) > _ATTRIBUTION_TOKEN_BYTES:
                    sha = subject = ""
                    continue
                text = token.decode("utf-8", errors="replace").strip("\n")
                if text.startswith("\x01"):
                    sha, _, subject = text[1:].partition("\t")
                elif sha and text in paths and text not in found:
                    found[text] = "" if sha in boundary else f"{sha[:12]} ({subject})"
                if len(found) == len(paths):
                    break
            if len(pending) > _ATTRIBUTION_TOKEN_BYTES:
                pending = b""
                dropping = True
                sha = subject = ""
            if len(found) == len(paths):
                break
    return {path: commit for path, commit in found.items() if commit}


def attribute(warnings: list[str], root: Path) -> list[str]:
    """Each warning about a test file, with the commit that added the file in its first line."""
    split = [warning.partition("\n") for warning in warnings]
    paths = {headline.split(":", 1)[0] for headline, _, _ in split}
    paths = {path for path in paths if TEST_PATH_RE.fullmatch(path)}
    deadline = time.monotonic() + ATTRIBUTION_TIMEOUT_SECONDS
    commits = (added_by_each(paths, root, shallow_boundary(root, deadline=deadline), deadline=deadline)
               if paths else {})
    out = []
    for warning, (headline, newline, rest) in zip(warnings, split):
        commit = commits.get(headline.split(":", 1)[0])
        out.append(f"{headline} Added by {commit}.{newline}{rest}" if commit else warning)
    return out


def pr_lane_findings(root: Path, branch: str, base_sha: str = "") -> tuple[list[str], list[str]]:
    """(errors, warnings) of the pull request lane check, judged against the base.

    A test no pull request runs always warns: it is unrun, not broken. The exemption list's own
    findings are judged against the base: feat-cmux-next takes direct-pushed main syncs and
    safe-push commits that skip pull request checks, so an exemption such a push made stale is in
    the base's findings too and warns. Only one this change adds fails. With no base they fail.
    """
    findings = validate_pr_lanes(root, branch)
    unrun = [finding for finding in findings if UNRUN_ON_PULL_REQUESTS in finding.split("\n", 1)[0]]
    errors = [finding for finding in findings if finding not in unrun]
    if not base_sha or not errors:
        return errors, unrun
    try:
        on_base = base_pr_lane_errors(root, branch, base_sha)
    except BASE_UNREADABLE as error:
        note = (f"could not judge the pull request lanes at the base {base_sha}: {error}; "
                "every finding below is a warning")
        return [], [*unrun, note, *errors]
    return (
        [error for error in errors if error not in on_base],
        [*unrun, *(f"{error} (already so on the base, so this warns)" for error in errors if error in on_base)],
    )


def report_warnings(warnings: list[str]) -> None:
    """Print warnings, annotate them in Actions, and note them in the step summary."""
    if not warnings:
        return

    for warning in warnings:
        print(f"warning: {warning}")

    if os.environ.get("GITHUB_ACTIONS") == "true":
        for warning in warnings:
            headline = warning.split("\n", 1)[0]
            path = headline.split(":", 1)[0]
            if TEST_PATH_RE.fullmatch(path):
                print(f"::warning file={path}::{headline}")
            else:
                print(f"::warning::{headline}")

    summary_path = os.environ.get("GITHUB_STEP_SUMMARY")
    if not summary_path:
        return
    lines = ["### Python test execution registry warnings", ""]
    lines.extend(f"- {warning.splitlines()[0]}" for warning in warnings)
    lines.extend(
        [
            "",
            "These do not fail this run: a test that does not run only warns, and the rest were "
            "already so on the base, or this is a push (--warn-only). "
            "Register unregistered tests in `tests/test-execution.d/` (--write); route or exempt "
            "(`tests/pr-lane-exemptions.json`) tests no pull request runs.",
            "",
        ]
    )
    try:
        with open(summary_path, "a", encoding="utf-8") as handle:
            handle.write("\n".join(lines) + "\n")
    except OSError:
        pass


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--base-sha", default="")
    parser.add_argument(
        "--repo-root",
        type=Path,
        default=ROOT,
        help="repository root to validate (defaults to the helper's checkout)",
    )
    parser.add_argument("--write", action="store_true",
                        help="register unregistered tests a workflow already runs, then validate")
    parser.add_argument("--only", action="append", default=None, metavar="PATH",
                        help="with --write, register only these tests (repeatable)")
    parser.add_argument("--pr-lanes", metavar="BRANCH", default="",
                        help="also warn on a test no pull request into BRANCH runs (needs PyYAML)")
    parser.add_argument("--warn-only", action="store_true",
                        help="report every finding as a warning and exit 0 (a push to the branch)")
    args = parser.parse_args(argv)
    root = args.repo_root.resolve()

    prism_sock = ""
    prism_tree_key = None
    prism_commit_key = None
    prism_cache = None
    if not args.write:
        try:
            import test_execution_registry as _ter_mod  # noqa: PLC0415
            import test_execution_registry_prism_cache as prism_cache  # noqa: PLC0415

            prism_sock = prism_cache.resolve_prism_socket()
            if prism_sock:
                script_paths = [
                    Path(__file__).resolve(),
                    Path(_ter_mod.__file__).resolve(),
                    Path(workload_entrypoints.__file__).resolve(),
                ]
                prism_tree_key, prism_commit_key = prism_cache.compute_ac_keys(
                    root=root,
                    base_sha=args.base_sha,
                    pr_lanes=args.pr_lanes,
                    warn_only=args.warn_only,
                    script_paths=script_paths,
                )
                cached = None
                if prism_tree_key is not None:
                    cached = prism_cache.ac_get_verdict(prism_sock, prism_tree_key[0], prism_tree_key[1])
                if cached is None and prism_commit_key is not None:
                    cached = prism_cache.ac_get_verdict(prism_sock, prism_commit_key[0], prism_commit_key[1])
                if cached is not None:
                    report_warnings(cached["warnings"])
                    summary = ", ".join(f"{lane}={count}" for lane, count in sorted(cached["lane_counts"].items()))
                    print(f"Python test execution registry valid: {cached['discovered']} tests ({summary})")
                    return 0
        except Exception:
            prism_sock = ""
            prism_tree_key = None
            prism_commit_key = None

    if args.write:
        try:
            only = set(args.only) if args.only is not None else None
            for path in register_derivable(root, only):
                print(f"registered {path} on lane {DIRECT_RUN_LANE}")
            for path, lane in rederive_lanes(root, only):
                print(f"moved {path} to lane {lane}: the workflows say so")
        except (OSError, ValueError) as error:
            print(error, file=sys.stderr)
            return 1

    global _SHARED_BASE_TREES, _SHARED_BASE_DIRS
    share_base = bool(args.base_sha and args.pr_lanes)
    prev_trees, prev_dirs = _SHARED_BASE_TREES, _SHARED_BASE_DIRS
    shared_dirs: list[tempfile.TemporaryDirectory] = []
    if share_base:
        _SHARED_BASE_TREES = {}
        _SHARED_BASE_DIRS = shared_dirs
    try:
        try:
            errors, warnings, lane_counts = registry_findings(root, args.base_sha)
        except (OSError, ValueError) as error:
            print(error, file=sys.stderr)
            return 1

        if args.pr_lanes:
            try:
                lane_errors, lane_warnings = pr_lane_findings(root, args.pr_lanes, args.base_sha)
                errors += lane_errors
                warnings += lane_warnings
            except (OSError, ValueError, ImportError) as error:
                errors.append(f"could not read the pull request lanes into {args.pr_lanes}: {error}")
    finally:
        if share_base:
            _SHARED_BASE_TREES = prev_trees
            _SHARED_BASE_DIRS = prev_dirs
            for tmpdir in shared_dirs:
                tmpdir.cleanup()

    if args.warn_only:
        warnings, errors = [*warnings, *errors], []
    attributed = attribute(warnings, root)
    report_warnings(attributed)

    if errors:
        print("Python test execution registry validation failed:", file=sys.stderr)
        for error in errors:
            print(f"  - {error}", file=sys.stderr)
        return 1

    summary = ", ".join(f"{lane}={count}" for lane, count in sorted(lane_counts.items()))
    discovered = sum(1 for path in (root / "tests").glob("test_*.py") if path.is_file())
    if prism_cache is not None and prism_sock:
        try:
            target_key = prism_tree_key if not attributed else prism_commit_key
            if target_key is not None:
                prism_cache.ac_put_verdict(
                    prism_sock,
                    target_key[0],
                    target_key[1],
                    warnings=attributed,
                    discovered=discovered,
                    lane_counts=lane_counts,
                )
        except Exception:
            pass
    print(f"Python test execution registry valid: {discovered} tests ({summary})")
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
