#!/usr/bin/env python3
"""A job on a self-hosted selector downloads into a directory nothing earlier left behind.

The self-hosted Linux selectors (vars.LINUX_RUNNER, the RUNNER_POOLS pools, self-hosted) hand a job a
persistent worker: its workspace survives from one job to the next. A job that downloads an artifact into a
relative directory (`path: dist`) and never checks out first finds whatever an earlier job left there, so an
exact-files check fails on a stale file, or a publish step ships it. Only these places are fresh:

- the runner's temp directory (`${{ runner.temp }}/...`, emptied by the runner before each job);
- a directory a step created for the job (`${{ steps.<id>.outputs.<name> }}`);
- a workspace directory an earlier `actions/checkout` of the job cleaned (its default clean removes untracked
  files under its `path`, the workspace when it has none), unless `clean: false`. Only a checkout that runs
  whenever the download does counts: one with no `if:`, the download's own `if:`, or one the download's `if:`
  requires as a top-level `&&` operand; and no `continue-on-error`, unless a retry checkout of the same path
  follows under `if: steps.<id>.outcome == 'failure'` (a chain of retries: the last one, under `&&` of every
  earlier try's failure, may not continue on error; the chain runs under the first try's `if:`), or the download
  requires that checkout's `steps.<id>.outcome == 'success'`, directly or through the `if:` of an earlier step whose
  success it requires. A checkout into `path: tooling` cleans `tooling`, not `dist`;
- a workspace directory the host-mirror checkout (`./.github/actions/mirror-checkout`, with an `id`) cleaned: it
  empties its path and sets `served` to true, so it counts under `steps.<id>.outputs.served == 'true'`, and with
  its caller's actions/checkout on `served != 'true'` the pair runs whenever;
- the workspace the pool mirror checkout step (reset, `clean -ffdx`, else empty the workspace) cleaned, with the
  actions/checkout under the complementary `if:` (`A && B` and `!A || !B`): one of the two always ran.

Every download-artifact step of a job on a self-hosted selector must write to one of them. Hosted and Blacksmith
runners are one-shot VMs and are not held to this.

The other side of that move (#40846 F2): a container action (`uses: docker://...`, a local action whose action.yml
says `runs.using: docker`, or a remote one in KNOWN_CONTAINER_ACTIONS) mounts the workspace but not the runner's
temp directory, so no container action reads a runner.temp path in its `with:` or `env:`. Stage what it reads in a
workspace directory the job empties first. Run: python3 tests/test_ci_self_hosted_downloads_are_fresh.py
"""
from __future__ import annotations

import re
import sys
import unittest
from pathlib import Path
from typing import Any, Mapping
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "tests"))
import workflow_jobs  # noqa: E402
sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts" / "ci"))
import gh_expressions  # noqa: E402  (finds each ${{ }}: a regex cuts at a }} in a string)

WORKFLOWS = ROOT / ".github/workflows"
SELF_HOSTED = re.compile(r"vars\.|RUNNER_POOLS|self-hosted", re.IGNORECASE)
FRESH_PATH = re.compile(r"^\$\{\{\s*(runner\.temp|steps\.[A-Za-z0-9_-]+\.outputs\.[A-Za-z0-9_-]+)\s*\}\}")


def on_self_hosted_selector(job: Mapping[str, Any]) -> bool:
    """Whether any matrix cell of the job's runs-on (workflow_jobs.runs_on_cells) names a self-hosted selector. A
    matrix nothing resolves counts as self-hosted (#40784 F2: `${{ matrix.runner }}` named no selector)."""
    cells = workflow_jobs.runs_on_cells(job)
    return cells is None or any(SELF_HOSTED.search(cell) for cell in cells)


def _without_workspace(path: str) -> str:
    """`path` without a leading whole `${{ github.workspace }}` and the `/` after it (the tokenizer finds the span)."""
    try:
        first = gh_expressions.STRIPPED.search(path)
    except gh_expressions.Unterminated:
        return path
    if first is None or first.start() != 0 or first.group(1) != "github.workspace":
        return path
    rest = path[first.end():]
    return rest[1:] if rest.startswith("/") else rest if rest == "" else path


def workspace_relative(path: str) -> str | None:
    """`path` as a directory under the workspace ("" for the workspace itself); None when it is elsewhere or holds
    an expression this cannot place."""
    path = _without_workspace(path.strip())
    if path.startswith("/") or "${{" in path or "$" in path:
        return None
    parts = [part for part in path.split("/") if part not in ("", ".")]
    if ".." in parts:
        return None
    return "/".join(parts)


EXPRESSION = gh_expressions.EXPRESSION


def condition(step: Mapping[str, Any]) -> str:
    text = " ".join(str(step.get("if", "")).split())
    match = EXPRESSION.fullmatch(text)
    return " ".join(match.group(1).split()) if match else text


def conjuncts(expression: str) -> list[str]:
    """The top-level `&&` operands of an expression, each without its enclosing parentheses; [expression] when
    it has none (a top-level `||` makes it one operand)."""
    parts, depth, quote, start, i = [], 0, False, 0, 0
    while i < len(expression):
        c = expression[i]
        if c == "'":
            quote = not quote
        elif not quote and c == "(":
            depth += 1
        elif not quote and c == ")":
            depth -= 1
        elif not quote and depth == 0 and expression.startswith("||", i):
            return [strip_parens(expression)]
        elif not quote and depth == 0 and expression.startswith("&&", i):
            parts.append(expression[start:i])
            start = i + 2
            i += 1
        i += 1
    parts.append(expression[start:])
    return [strip_parens(part) for part in parts]


def strip_parens(expression: str) -> str:
    expression = expression.strip()
    while expression.startswith("(") and expression.endswith(")"):
        depth = 0
        for i, c in enumerate(expression):
            depth += c == "("
            depth -= c == ")"
            if depth == 0 and i < len(expression) - 1:
                return expression  # `(a) && (b)`: the outer parentheses are not one group
        expression = expression[1:-1].strip()
    return expression


def disjuncts(expression: str) -> list[str]:
    """The top-level `||` operands of an expression, each without its enclosing parentheses; [expression] when
    it has none (a top-level `&&` makes it one operand)."""
    parts, depth, quote, start, i = [], 0, False, 0, 0
    expression = strip_parens(expression)
    while i < len(expression):
        c = expression[i]
        if c == "'":
            quote = not quote
        elif not quote and c == "(":
            depth += 1
        elif not quote and c == ")":
            depth -= 1
        elif not quote and depth == 0 and expression.startswith("&&", i):
            return [expression]
        elif not quote and depth == 0 and expression.startswith("||", i):
            parts.append(expression[start:i])
            start = i + 2
            i += 1
        i += 1
    parts.append(expression[start:])
    return [strip_parens(part) for part in parts]


def negates(first: str, second: str) -> bool:
    """`!X` and `X`, or `X == 'v'` and `X != 'v'` (one operand each, no `&&` or `||` inside), or `!(X)` and `X` for
    any X (the `!` negates the whole parenthesized group, so `!a && b` is not `!(a && b)`)."""
    first, second = strip_parens(first), strip_parens(second)
    for a, b in ((first, second), (second, first)):
        group = a[1:].strip() if a.startswith("!") and not a.startswith("!=") else ""
        if group.startswith("(") and strip_parens(group) != group and strip_parens(group) == b:
            return True
    for a, b in ((first, second), (second, first)):
        if a.startswith("!") and not a.startswith("!=") and strip_parens(a[1:]) == b and len(disjuncts(b)) == 1 \
                and len(conjuncts(b)) == 1:
            return True
    for a, b in ((first, second), (second, first)):
        if " == " in a and a.count(" == ") == 1 and "!=" not in a and a.replace(" == ", " != ") == b:
            return True
    return False


def complementary(first: str, second: str) -> bool:
    """One of two steps under these conditions always runs: `!A || !B` and `A && B` (De Morgan, each operand negated
    by `!` or by `==`/`!=`), or `A` and `!A`. The pool-mirror pair writes its checkout this way (the pool VM's mirror
    step on a pool pull request, actions/checkout everywhere else)."""
    if not first or not second:
        return False
    if negates(first, second):
        return True
    for a, b in ((first, second), (second, first)):
        ors, ands = disjuncts(a), conjuncts(b)
        if len(ors) != len(ands):
            continue
        left = list(ands)
        for operand in ors:
            match = next((other for other in left if negates(operand, other)), None)
            if match is None:
                break
            left.remove(match)
        else:
            return True
    return False


# The pool mirror checkout (a `run:` step on the pool VMs) empties the whole workspace before it writes the commit:
# on a reused .git `git reset --hard` and `git clean -ffdx`, and when either fails, or on a fresh .git, it removes
# every entry. A run step counts as that checkout only with all three and in the workspace itself.
POOL_MIRROR_CLEANS = ('cd "$GITHUB_WORKSPACE"', "git reset -q --hard || ! git clean -ffdxq; then reuse=fresh",
                      "find . -mindepth 1 -maxdepth 1 -exec rm -rf {} +")


def pool_mirror_checkout(step: Mapping[str, Any]) -> bool:
    run = str(step.get("run", ""))
    return (all(part in run for part in POOL_MIRROR_CLEANS)
            and str(step.get("working-directory", "")).strip() in ("", "${{ github.workspace }}"))


MIRROR_CHECKOUT = "./.github/actions/mirror-checkout"


def mirror_checkout(uses: str) -> bool:
    """The host-mirror checkout action: on served=true its path holds the commit and nothing else (it clears the path,
    then extracts or moves the checkout in); otherwise its caller's actions/checkout on `served != 'true'` runs."""
    return uses.strip() == MIRROR_CHECKOUT


STEP_SUCCEEDED = re.compile(r"steps\.([A-Za-z0-9_-]+)\.(?:outcome|conclusion) == 'success'")


def required(download_if: str, step_ifs: Mapping[str, str] | None = None) -> set[str]:
    """The top-level `&&` operands `download_if` requires, with those of every earlier step it requires to have
    succeeded: `steps.<id>.outcome == 'success'` means that step ran, so its own `if:` held."""
    found: set[str] = set()
    pending = [strip_parens(part) for part in conjuncts(download_if)] if download_if else []
    while pending:
        part = pending.pop()
        if part in found:
            continue
        found.add(part)
        succeeded = STEP_SUCCEEDED.fullmatch(part)
        if succeeded and step_ifs and step_ifs.get(succeeded.group(1)):
            pending.extend(strip_parens(each) for each in conjuncts(step_ifs[succeeded.group(1)]))
    return found


def runs_whenever(checkout_if: str, download_if: str, step_ifs: Mapping[str, str] | None = None) -> bool:
    """A checkout under `checkout_if` ran whenever a download under `download_if` runs: it has no condition, the
    same one, or one the download's condition requires as a top-level `&&` operand, directly or through the `if:`
    of an earlier step it requires to have succeeded."""
    return not checkout_if or checkout_if == download_if or strip_parens(checkout_if) in required(download_if, step_ifs)


def covered_by_either(covering: list[str], download_if: str, step_ifs: Mapping[str, str] | None = None) -> bool:
    """The download's condition requires an `||` of conditions each of which is a checkout's own (`steps.a.outcome
    == 'success' || steps.b.outcome == 'success'` over two tries): whichever held, that checkout cleaned."""
    own = {strip_parens(each) for each in covering if each}
    return any(len(parts) > 1 and all(strip_parens(part) in own for part in parts)
               for parts in (disjuncts(each) for each in required(download_if, step_ifs)))


def split_pair(first: str, second: str, download_if: str, step_ifs: Mapping[str, str] | None = None) -> bool:
    """Two steps under `S && A` and `S && B`, with A and B complementary, cover every run where S held: one of
    them ran whenever a download that requires each operand of S runs (S empty: the plain complementary pair)."""
    if complementary(first, second):
        return True
    if not first or not second:
        return False
    a, b = conjuncts(first), conjuncts(second)
    shared = [part for part in a if part in b]
    rest_a = [part for part in a if part not in shared]
    rest_b = [part for part in b if part not in shared]
    needed = required(download_if, step_ifs)
    return len(rest_a) == 1 and len(rest_b) == 1 and complementary(rest_a[0], rest_b[0]) \
        and all(part in needed for part in shared)


def cleans(options: Mapping[str, Any]) -> bool:
    """A checkout that removes the untracked files under its path: `clean` absent or literally true (an
    expression may be false)."""
    clean = options.get("clean", True)
    return clean is True or str(clean).strip().lower() == "true"


REMOVES = re.compile(r"(?:rm -rf|git clean -ffdxq --) ((?:[A-Za-z0-9._-]+(?:/[A-Za-z0-9._-]+)*(?: |$))+)")


def removed(step: Mapping[str, Any]) -> list[str]:
    """The workspace directories a run step empties: its whole script is one `rm -rf DIR...` (gone, so the
    download makes it new) or `git clean -ffdxq -- DIR...` (every untracked and ignored file under it removed),
    it may not fail and go on, and it runs in the workspace."""
    if step.get("continue-on-error") or str(step.get("working-directory", "")).strip() not in ("", "${{ github.workspace }}"):
        return []
    match = REMOVES.fullmatch(str(step.get("run", "")).strip())
    if not match:
        return []
    return [path for path in (workspace_relative(each) for each in match.group(1).split()) if path]


BRANCHED_PATH = re.compile(r"\$\{\{ (.+) && '([^']+)' \|\| '([^']*)' \}\}(/.*)?")


def path_branches(path: str) -> list[tuple[str, str]]:
    """`${{ C && 'a' || 'b' }}/rest` is a/rest where C holds and b/rest where it does not ('a' non-empty, so the
    `||` never falls through); any other path is one branch with no condition of its own."""
    match = BRANCHED_PATH.fullmatch(path)
    if not match:
        return [(path, "")]
    test, yes, no, rest = match.group(1).strip(), match.group(2), match.group(3), match.group(4) or ""
    negated = test[1:] if test.startswith("!") and not test.startswith("!=") and len(conjuncts(test)) == 1 \
        and len(disjuncts(test)) == 1 else f"!({test})"
    return [(yes + rest, test), (no + rest, negated)]


def _and(first: str, second: str) -> str:
    """`first && second`, each kept one operand when it has a top-level `||`."""
    wrap = lambda part: part if len(disjuncts(part)) == 1 else f"({part})"
    return " && ".join(wrap(part) for part in (first, second) if part)


def fresh_under(cleaned: list[tuple[str, str]], target: str | None, when: str,
                step_ifs: Mapping[str, str] | None = None) -> bool:
    """A download into `target` under `when` writes into a directory an earlier cleaner of it ran for."""
    if target is None:
        return False
    covering = [ran_if for directory, ran_if in cleaned
                if not directory or target == directory or target.startswith(directory + "/")]
    return any(runs_whenever(ran_if, when, step_ifs) for ran_if in covering) or covered_by_either(
        covering, when, step_ifs) or any(
        split_pair(a, b, when, step_ifs) for i, a in enumerate(covering) for b in covering[i + 1:])


def stale_downloads(job: Mapping[str, Any]) -> list[str]:
    """The download-artifact steps of one job whose output directory can hold an earlier job's files."""
    found = []
    cleaned: list[tuple[str, str]] = []  # (directory under the workspace, the `if:` its checkout ran under)
    # id of a cleaning checkout with continue-on-error -> (its directory, the `if:` the chain it starts ran under)
    may_fail: dict[str, tuple[str, str]] = {}
    step_ifs: dict[str, str] = {}  # id -> its `if:`, for the steps a later `if:` requires to have succeeded
    for step in job.get("steps") or []:
        if not isinstance(step, dict):
            continue
        if step.get("id"):
            step_ifs[str(step["id"])] = condition(step)
        uses = str(step.get("uses", ""))
        options = step.get("with") if isinstance(step.get("with"), dict) else {}
        if uses.startswith("actions/checkout"):
            directory = workspace_relative(str(options.get("path", "")))
            if directory is None or not cleans(options):
                continue
            when = condition(step)
            # A retry of checkouts that may fail (`if: steps.<id>.outcome == 'failure'`, `&&` over each earlier try
            # of the chain): it runs when they all failed, so the chain ran under the first try's `if:`.
            tries = [re.fullmatch(r"steps\.([A-Za-z0-9_-]+)\.outcome == 'failure'", part) for part in conjuncts(when)] \
                if when else []
            chain = {may_fail.get(m.group(1)) for m in tries} if tries and all(tries) else set()
            if len(chain) == 1 and None not in chain and next(iter(chain))[0] == directory:
                when = next(iter(chain))[1]
            if step.get("continue-on-error"):  # it may fail and leave the directory as it was
                if step.get("id"):
                    may_fail[str(step["id"])] = (directory, when)
                    # Its outcome is 'success' only when it ran and cleaned the directory.
                    cleaned.append((directory, f"steps.{step['id']}.outcome == 'success'"))
            else:
                # One of the chain's tries cleaned the directory, or the job failed here.
                cleaned.append((directory, when))
        elif mirror_checkout(uses):
            # The host-mirror checkout empties its path before it writes the commit, and says so with served=true;
            # it runs under its own `if:`, so served is 'true' only when it ran and cleaned.
            directory = workspace_relative(str(options.get("path", "")))
            if directory is not None and step.get("id"):
                cleaned.append((directory, f"steps.{step['id']}.outputs.served == 'true'"))
        elif pool_mirror_checkout(step):
            if not step.get("continue-on-error"):
                cleaned.append(("", condition(step)))
            elif step.get("id"):  # it may fail and go on: only its success says it emptied the workspace
                cleaned.append(("", f"steps.{step['id']}.outcome == 'success'"))
        elif removed(step):
            cleaned.extend((directory, condition(step)) for directory in removed(step))
        elif uses.startswith("actions/download-artifact"):
            path = str(options.get("path", "")).strip()
            if FRESH_PATH.match(path):
                continue
            if all(fresh_under(cleaned, workspace_relative(each), _and(condition(step), branch), step_ifs)
                   for each, branch in path_branches(path)):
                continue
            found.append(f"{step.get('name') or uses}: path {path or '(the workspace)'!r}")
    return found


def problems(documents: Mapping[str, Mapping[str, Any]]) -> list[str]:
    found = []
    for workflow, document in documents.items():
        for name, job in workflow_jobs.jobs(document).items():
            if on_self_hosted_selector(job):
                found += [f"{workflow} {name}: {why}" for why in stale_downloads(job)]
    return found


# Remote actions that run in a container, which this test cannot read. Add one when a workflow starts using it.
# pypa/gh-action-pypi-publish is a composite action whose one real step is a generated Docker action.
KNOWN_CONTAINER_ACTIONS = frozenset({"pypa/gh-action-pypi-publish"})
RUNNER_TEMP = re.compile(r"runner\.temp|RUNNER_TEMP")
ACTIONS = ROOT / ".github/actions"


def local_action_runs_in_a_container(uses: str) -> bool:
    directory = (ROOT / uses).resolve()
    for name in ("action.yml", "action.yaml"):
        manifest = directory / name
        if manifest.is_file():
            runs = (workflow_jobs.document(manifest) or {}).get("runs") or {}
            return str(runs.get("using", "")).strip().lower() == "docker"
    return False


def container_action(uses: str) -> bool:
    uses = uses.strip()
    if uses.startswith("docker://"):
        return True
    if uses.startswith("./"):
        return local_action_runs_in_a_container(uses)
    return uses.split("@", 1)[0].lower() in KNOWN_CONTAINER_ACTIONS


def strings(value: Any) -> list[str]:
    if isinstance(value, Mapping):
        return [text for item in value.values() for text in strings(item)]
    if isinstance(value, list):
        return [text for item in value for text in strings(item)]
    return [str(value)]


def container_temp_reads(steps: Any) -> list[str]:
    """The container-action steps whose `with:` or `env:` names a runner.temp path."""
    found = []
    for step in steps or []:
        if not isinstance(step, dict) or not container_action(str(step.get("uses", ""))):
            continue
        for field in ("with", "env"):
            for text in strings(step.get(field) or {}):
                if RUNNER_TEMP.search(text):
                    found.append(f"{step.get('name') or step.get('uses')}: {field} reads {text.strip()!r}")
    return found


def container_problems(documents: Mapping[str, Mapping[str, Any]],
                       actions: Mapping[str, Mapping[str, Any]] | None = None) -> list[str]:
    found = []
    for workflow, document in documents.items():
        for name, job in workflow_jobs.jobs(document).items():
            found += [f"{workflow} {name}: {why}" for why in container_temp_reads(job.get("steps"))]
    for action, document in (actions or {}).items():
        found += [f"{action}: {why}" for why in container_temp_reads((document.get("runs") or {}).get("steps"))]
    return found


def load_actions() -> dict[str, dict]:
    return {str(path.relative_to(ROOT)): workflow_jobs.document(path)
            for path in sorted([*ACTIONS.glob("*/action.yml"), *ACTIONS.glob("*/action.yaml")])}


def load_all() -> dict[str, dict]:
    return {path.name: workflow_jobs.document(path) for path in sorted(WORKFLOWS.glob("*.y*ml"))}


def fixture(runs_on: str, steps: list[dict]) -> dict:
    return {"jobs": {"j": {"runs-on": runs_on, "steps": steps}}}


POOL = "${{ vars.LINUX_RUNNER || fromJSON(vars.RUNNER_POOLS).linux_4 }}"
DOWNLOAD = "actions/download-artifact@v4"
CHECKOUT = "actions/checkout@v6"


class SelfHostedDownloads(unittest.TestCase):
    def test_the_checked_in_workflows_download_into_fresh_directories(self) -> None:
        found = problems(load_all())
        self.assertEqual(found, [], "a self-hosted job downloads into a directory an earlier job may have used; "
                         "use ${{ runner.temp }}/<name> (see this file's docstring):\n  " + "\n  ".join(found))

    def test_a_relative_download_on_a_pool_runner_is_named(self) -> None:
        for path in ("dist", "./dist", "${{ github.workspace }}/dist", ""):
            with self.subTest(path=path):
                document = fixture(POOL, [{"uses": DOWNLOAD, "with": {"name": "a", "path": path}}])
                self.assertEqual(len(problems({"w.yml": document})), 1)

    def test_a_download_under_the_runner_temp_or_a_step_made_directory_passes(self) -> None:
        for path in ("${{ runner.temp }}/linux-build", "${{ steps.fresh.outputs.dir }}"):
            with self.subTest(path=path):
                document = fixture(POOL, [{"uses": DOWNLOAD, "with": {"name": "a", "path": path}}])
                self.assertEqual(problems({"w.yml": document}), [])

    def test_a_checkout_before_the_download_cleans_the_workspace(self) -> None:
        steps = [{"uses": CHECKOUT}, {"uses": DOWNLOAD, "with": {"name": "a", "path": "dist"}}]
        self.assertEqual(problems({"w.yml": fixture(POOL, steps)}), [])
        after = [steps[1], steps[0]]
        self.assertEqual(len(problems({"w.yml": fixture(POOL, after)})), 1)
        kept = [{"uses": CHECKOUT, "with": {"clean": False}}, steps[1]]
        self.assertEqual(len(problems({"w.yml": fixture(POOL, kept)})), 1)

    def test_the_complementary_pool_mirror_pair_cleans_the_workspace(self) -> None:
        # RFD 0284's "Lay ci-stable scripts/ci" downloads after the pool-mirror pair: actions/checkout off the pool VMs,
        # the mirror step (reset, clean -ffdx, else empty the workspace) on them. One of the two always ran.
        pool = "github.event_name == 'pull_request' && startsWith(runner.name, 'cmux-runner-pool-')"
        other = "github.event_name != 'pull_request' || !startsWith(runner.name, 'cmux-runner-pool-')"
        mirror_run = ('cd "$GITHUB_WORKSPACE"\nreuse=reused\n  if ! git reset -q --hard || ! git clean -ffdxq; then '
                      'reuse=fresh; fi\nif [[ $reuse == fresh ]]; then\n  find . -mindepth 1 -maxdepth 1 -exec rm -rf {} +\nfi')
        checkout = {"uses": CHECKOUT, "if": "${{ " + other + " }}"}
        mirror = {"name": "Pool mirror: Checkout", "if": "${{ " + pool + " }}", "run": mirror_run}
        lay = {"uses": DOWNLOAD, "if": "github.event_name == 'pull_request' && inputs.sha == ''",
               "with": {"pattern": "ci-infra-overlay-*", "path": "scripts/ci"}}
        self.assertEqual(problems({"w.yml": fixture(POOL, [checkout, mirror, lay])}), [])
        # Either half alone leaves the other case's scripts/ci as an earlier job left it.
        self.assertEqual(len(problems({"w.yml": fixture(POOL, [checkout, lay])})), 1)
        self.assertEqual(len(problems({"w.yml": fixture(POOL, [mirror, lay])})), 1)
        # Conditions that are not each other's negation leave a case neither covers.
        partial = dict(mirror, **{"if": "${{ " + pool + " && env.POOL_MIRROR == '1' }}"})
        self.assertEqual(len(problems({"w.yml": fixture(POOL, [checkout, partial, lay])})), 1)
        # A mirror step that does not empty the workspace, or that may fail and go on, cleans nothing.
        unclean = dict(mirror, run=mirror_run.replace("git clean -ffdxq", "git status"))
        self.assertEqual(len(problems({"w.yml": fixture(POOL, [checkout, unclean, lay])})), 1)
        tolerant = dict(mirror, **{"continue-on-error": True})
        self.assertEqual(len(problems({"w.yml": fixture(POOL, [checkout, tolerant, lay])})), 1)
        # A checkout with clean: false is no half of the pair.
        kept = dict(checkout, **{"with": {"clean": False}})
        self.assertEqual(len(problems({"w.yml": fixture(POOL, [kept, mirror, lay])})), 1)

    def test_complementary_reads_de_morgan_pairs_only(self) -> None:
        self.assertTrue(complementary("a == 'x' && !b", "a != 'x' || b"))
        self.assertTrue(complementary("!a", "a"))
        self.assertFalse(complementary("a == 'x' && b", "a != 'x'"))
        self.assertFalse(complementary("a == 'x' || b", "a != 'x' || !b"))
        self.assertFalse(complementary("", "a"))
        self.assertTrue(complementary("!(a && b == 'x')", "a && b == 'x'"))
        self.assertFalse(complementary("!a && b", "a && b"))
        self.assertFalse(complementary("!(a) && (b)", "a && b"))

    def test_a_pair_split_on_one_condition_under_a_shared_one_cleans_when_the_download_requires_it(self) -> None:
        # The size-budget shape: actions/checkout and the pool mirror both under the plan's tool output, split on
        # the pool runner. One of them ran whenever the plan said tool, so a download that requires it is covered.
        pool = "startsWith(runner.name, 'cmux-runner-pool-')"
        mirror_run = ('cd "$GITHUB_WORKSPACE"\nreuse=reused\n  if ! git reset -q --hard || ! git clean -ffdxq; then '
                      'reuse=fresh; fi\nif [[ $reuse == fresh ]]; then\n  find . -mindepth 1 -maxdepth 1 -exec rm -rf {} +\nfi')
        checkout = {"uses": CHECKOUT, "if": "${{ needs.plan.outputs.tool == 'true' && !" + pool + " }}"}
        mirror = {"name": "Pool mirror: Checkout", "if": "${{ needs.plan.outputs.tool == 'true' && " + pool + " }}",
                  "run": mirror_run}
        lay = {"uses": DOWNLOAD, "if": "${{ needs.plan.outputs.tool == 'true' }}",
               "with": {"pattern": "ci-infra-overlay-*", "path": "scripts/ci"}}
        self.assertEqual(problems({"w.yml": fixture(POOL, [checkout, mirror, lay])}), [])
        # A download that runs when the plan said no tool finds whatever an earlier job left.
        ungated = {key: value for key, value in lay.items() if key != "if"}
        self.assertEqual(len(problems({"w.yml": fixture(POOL, [checkout, mirror, ungated])})), 1)
        # Halves that differ in two operands leave a case neither covers.
        other = dict(mirror, **{"if": "${{ needs.plan.outputs.tool == 'true' && " + pool + " && env.X == '1' }}"})
        self.assertEqual(len(problems({"w.yml": fixture(POOL, [checkout, other, lay])})), 1)
        # Halves that are not each other's negation cover nothing.
        same = dict(checkout, **{"if": mirror["if"]})
        self.assertEqual(len(problems({"w.yml": fixture(POOL, [same, mirror, lay])})), 1)

    def test_only_the_directory_a_checkout_cleaned_is_fresh(self) -> None:
        # #40846 F3: a checkout into `tooling` leaves the workspace's `dist` as an earlier job left it.
        download = {"uses": DOWNLOAD, "with": {"name": "a", "path": "dist"}}
        tooling = {"uses": CHECKOUT, "with": {"path": "tooling"}}
        self.assertEqual(len(problems({"w.yml": fixture(POOL, [tooling, download])})), 1)
        inside = {"uses": DOWNLOAD, "with": {"name": "a", "path": "tooling/dist"}}
        self.assertEqual(problems({"w.yml": fixture(POOL, [tooling, inside])}), [])
        for root in ("", ".", "./", "${{ github.workspace }}"):
            with self.subTest(root=root):
                checkout = {"uses": CHECKOUT, "with": {"path": root}}
                self.assertEqual(problems({"w.yml": fixture(POOL, [checkout, download])}), [])
        prefixed = {"uses": DOWNLOAD, "with": {"name": "a", "path": "${{ github.workspace }}/dist"}}
        self.assertEqual(problems({"w.yml": fixture(POOL, [{"uses": CHECKOUT}, prefixed])}), [])
        escaped = {"uses": DOWNLOAD, "with": {"name": "a", "path": "tooling/../dist"}}
        self.assertEqual(len(problems({"w.yml": fixture(POOL, [tooling, escaped])})), 1)

    def test_only_a_checkout_that_runs_with_the_download_cleans(self) -> None:
        download = {"uses": DOWNLOAD, "with": {"name": "a", "path": "dist"}}
        skipped = {"uses": CHECKOUT, "if": "github.event_name == 'push'"}
        self.assertEqual(len(problems({"w.yml": fixture(POOL, [skipped, download])})), 1)
        same = dict(download, **{"if": "github.event_name  ==  'push'"})
        self.assertEqual(problems({"w.yml": fixture(POOL, [skipped, same])}), [])
        may_fail = {"uses": CHECKOUT, "continue-on-error": True}
        self.assertEqual(len(problems({"w.yml": fixture(POOL, [may_fail, download])})), 1)
        maybe_clean = {"uses": CHECKOUT, "with": {"clean": "${{ inputs.clean }}"}}
        self.assertEqual(len(problems({"w.yml": fixture(POOL, [maybe_clean, download])})), 1)

    def test_a_download_whose_condition_requires_the_checkouts_runs_with_it(self) -> None:
        checkout = {"uses": CHECKOUT, "if": "env.A != 'true' || steps.r.outputs.x != 'true'"}
        both = {"uses": DOWNLOAD, "if": "${{ (env.A != 'true' || steps.r.outputs.x != 'true') && (steps.p.outputs.ok != 'true') }}",
                "with": {"name": "a", "path": "dist"}}
        self.assertEqual(problems({"w.yml": fixture(POOL, [checkout, both])}), [])
        either = dict(both, **{"if": "(env.A != 'true' || steps.r.outputs.x != 'true') || steps.p.outputs.ok"})
        self.assertEqual(len(problems({"w.yml": fixture(POOL, [checkout, either])})), 1)
        other = dict(both, **{"if": "env.A != 'true' && steps.p.outputs.ok"})
        self.assertEqual(len(problems({"w.yml": fixture(POOL, [checkout, other])})), 1)

    def test_a_download_gated_on_a_tolerant_checkouts_success_runs_after_it_cleaned(self) -> None:
        # A checkout that may fail, then a step under its success, then the download under that step's success.
        checkout = {"uses": CHECKOUT, "id": "co", "continue-on-error": True}
        fetch = {"id": "fetch", "if": "${{ steps.co.outcome == 'success' }}", "continue-on-error": True, "run": "true"}
        download = {"uses": DOWNLOAD, "if": "steps.fetch.outcome == 'success'", "with": {"name": "a", "path": "dist"}}
        self.assertEqual(problems({"w.yml": fixture(POOL, [checkout, fetch, download])}), [])
        direct = dict(download, **{"if": "!cancelled() && steps.co.outcome == 'success'"})
        self.assertEqual(problems({"w.yml": fixture(POOL, [checkout, direct])}), [])
        # continue-on-error turns a failed checkout's conclusion into 'success': only its outcome says it cleaned.
        concluded = dict(download, **{"if": "steps.co.conclusion == 'success'"})
        self.assertEqual(len(problems({"w.yml": fixture(POOL, [checkout, concluded])})), 1)
        # The step it waits on ran without the checkout's success, or the download runs on a failure: named.
        unrelated = dict(fetch, **{"if": "always()"})
        self.assertEqual(len(problems({"w.yml": fixture(POOL, [checkout, unrelated, download])})), 1)
        on_failure = dict(download, **{"if": "steps.fetch.outcome == 'failure'"})
        self.assertEqual(len(problems({"w.yml": fixture(POOL, [checkout, fetch, on_failure])})), 1)
        either = dict(download, **{"if": "steps.fetch.outcome == 'success' || always()"})
        self.assertEqual(len(problems({"w.yml": fixture(POOL, [checkout, fetch, either])})), 1)
        # The tolerant checkout cleaned another directory.
        elsewhere = dict(checkout, **{"with": {"path": "tooling"}})
        self.assertEqual(len(problems({"w.yml": fixture(POOL, [elsewhere, fetch, download])})), 1)

    def test_a_download_under_either_tries_success_runs_after_one_cleaned(self) -> None:
        first = {"uses": CHECKOUT, "id": "checkout", "continue-on-error": True}
        retry = {"uses": CHECKOUT, "id": "retry", "if": "steps.checkout.outcome == 'failure'", "continue-on-error": True}
        either = {"uses": DOWNLOAD, "with": {"name": "a", "path": "dist"},
                  "if": "!cancelled() && (steps.checkout.outcome == 'success' || steps.retry.outcome == 'success')"}
        self.assertEqual(problems({"w.yml": fixture(POOL, [first, retry, either])}), [])
        # One operand is not a cleaning checkout's success: named.
        loose = dict(either, **{"if": "steps.checkout.outcome == 'success' || steps.retry.outcome == 'failure'"})
        self.assertEqual(len(problems({"w.yml": fixture(POOL, [first, retry, loose])})), 1)
        elsewhere = dict(retry, **{"with": {"path": "tooling"}})
        self.assertEqual(len(problems({"w.yml": fixture(POOL, [first, elsewhere, either])})), 1)

    def test_the_host_mirror_checkout_and_its_fallback_clean_the_workspace(self) -> None:
        # The mirror-checkout action clears its path and sets served=true; actions/checkout runs on served != 'true'.
        lay = {"uses": DOWNLOAD, "with": {"pattern": "ci-infra-overlay-*", "path": "scripts/ci"}}
        mirror = {"id": "mirror-1", "if": "steps.mirror-action.outputs.ready == 'true'", "continue-on-error": True,
                  "uses": "./.github/actions/mirror-checkout"}
        fallback = {"if": "steps.mirror-1.outputs.served != 'true'", "uses": CHECKOUT}
        self.assertEqual(problems({"w.yml": fixture(POOL, [mirror, fallback, lay])}), [])
        # Neither half alone, a fallback on another condition, or a fallback that keeps files, cleans.
        self.assertEqual(len(problems({"w.yml": fixture(POOL, [mirror, lay])})), 1)
        self.assertEqual(len(problems({"w.yml": fixture(POOL, [fallback, lay])})), 1)
        other = dict(fallback, **{"if": "steps.mirror-1.outputs.sha != 'true'"})
        self.assertEqual(len(problems({"w.yml": fixture(POOL, [mirror, other, lay])})), 1)
        kept = dict(fallback, **{"with": {"clean": False}})
        self.assertEqual(len(problems({"w.yml": fixture(POOL, [mirror, kept, lay])})), 1)
        # A fallback that may fail counts with its retry, which inherits the fallback's condition.
        tolerant = dict(fallback, **{"id": "checkout", "continue-on-error": True})
        retry = {"if": "steps.checkout.outcome == 'failure'", "uses": CHECKOUT}
        self.assertEqual(problems({"w.yml": fixture(POOL, [mirror, tolerant, retry, lay])}), [])
        self.assertEqual(len(problems({"w.yml": fixture(POOL, [mirror, tolerant, lay])})), 1)

    def test_a_retry_chain_counts_only_when_its_last_try_cannot_fail_on(self) -> None:
        download = {"uses": DOWNLOAD, "with": {"name": "a", "path": "dist"}}
        first = {"uses": CHECKOUT, "id": "checkout", "continue-on-error": True}
        second = {"uses": CHECKOUT, "id": "checkout-retry", "if": "steps.checkout.outcome == 'failure'",
                  "continue-on-error": True}
        third = {"uses": CHECKOUT, "if": "steps.checkout.outcome == 'failure' && steps.checkout-retry.outcome == 'failure'"}
        self.assertEqual(problems({"w.yml": fixture(POOL, [first, second, third, download])}), [])
        self.assertEqual(len(problems({"w.yml": fixture(POOL, [first, second, download])})), 1)
        # A retry of a try that cleaned another path is no retry of this one.
        tooling = dict(first, **{"with": {"path": "tooling"}})
        self.assertEqual(len(problems({"w.yml": fixture(POOL, [tooling, dict(third, **{"if": "steps.checkout.outcome == 'failure'"}), download])})), 1)

    def test_a_checkout_that_may_fail_counts_only_with_its_retry(self) -> None:
        download = {"uses": DOWNLOAD, "with": {"name": "a", "path": "dist"}}
        first = {"uses": CHECKOUT, "id": "checkout", "continue-on-error": True}
        retry = {"uses": CHECKOUT, "if": "steps.checkout.outcome == 'failure'"}
        self.assertEqual(problems({"w.yml": fixture(POOL, [first, retry, download])}), [])
        self.assertEqual(len(problems({"w.yml": fixture(POOL, [first, download])})), 1)
        wrong = dict(retry, **{"if": "steps.other.outcome == 'failure'"})
        self.assertEqual(len(problems({"w.yml": fixture(POOL, [first, wrong, download])})), 1)
        elsewhere = dict(retry, **{"with": {"path": "tooling"}})
        self.assertEqual(len(problems({"w.yml": fixture(POOL, [first, elsewhere, download])})), 1)

    def test_a_step_that_empties_the_directory_first_makes_it_fresh(self) -> None:
        download = {"uses": DOWNLOAD, "with": {"name": "dmg", "path": "final-dmg"}}
        empty = {"name": "Empty", "run": "rm -rf final-dmg"}
        self.assertEqual(problems({"w.yml": fixture(POOL, [empty, download])}), [])
        clean = {"run": "git clean -ffdxq -- final-dmg"}
        self.assertEqual(problems({"w.yml": fixture(POOL, [clean, download])}), [])
        # Without -x the ignored files stay; a step that may fail and go on, runs elsewhere, removes another
        # directory or does more than remove is not counted.
        for step in ({"run": "git clean -ffdq -- final-dmg"}, dict(empty, **{"continue-on-error": True}),
                     dict(empty, **{"working-directory": "sub"}), {"run": "rm -rf dist"},
                     {"run": "rm -rf final-dmg && cp -r old final-dmg"}, {"run": "rm -rf ${{ inputs.dir }}"}):
            self.assertEqual(len(problems({"w.yml": fixture(POOL, [step, download])})), 1, step)
        # It counts only when it ran whenever the download does.
        gated = dict(empty, **{"if": "env.X == '1'"})
        self.assertEqual(len(problems({"w.yml": fixture(POOL, [gated, download])})), 1)

    def test_a_path_chosen_by_condition_is_fresh_when_each_choice_was_cleaned(self) -> None:
        # compile-route: the pool mirror empties the workspace on a pool runner, actions/checkout cleans
        # .ci-sparse/route elsewhere, and the Lay writes into the one its runner used.
        pool = "startsWith(runner.name, 'cmux-runner-pool-')"
        mirror_run = ('cd "$GITHUB_WORKSPACE"\nreuse=reused\n  if ! git reset -q --hard || ! git clean -ffdxq; then '
                      'reuse=fresh; fi\nif [[ $reuse == fresh ]]; then\n  find . -mindepth 1 -maxdepth 1 -exec rm -rf {} +\nfi')
        checkout = {"uses": CHECKOUT, "if": "${{ !" + pool + " }}", "with": {"path": ".ci-sparse/route"}}
        mirror = {"name": "Pool mirror", "if": "${{ " + pool + " }}", "run": mirror_run}
        lay = {"uses": DOWNLOAD, "with": {"path": "${{ " + pool + " && '.' || '.ci-sparse/route' }}/scripts/ci"}}
        self.assertEqual(problems({"w.yml": fixture(POOL, [checkout, mirror, lay])}), [])
        # Each choice needs its own cleaner, under its own branch.
        self.assertEqual(len(problems({"w.yml": fixture(POOL, [checkout, lay])})), 1)
        self.assertEqual(len(problems({"w.yml": fixture(POOL, [mirror, lay])})), 1)
        swapped = dict(lay, **{"with": {"path": "${{ " + pool + " && '.ci-sparse/route' || '.' }}/scripts/ci"}})
        self.assertEqual(len(problems({"w.yml": fixture(POOL, [checkout, mirror, swapped])})), 1)
        # An empty first choice falls through `||`: not a branch this reads.
        empty = dict(lay, **{"with": {"path": "${{ " + pool + " && '' || '.ci-sparse/route' }}/scripts/ci"}})
        self.assertEqual(len(problems({"w.yml": fixture(POOL, [checkout, mirror, empty])})), 1)

    def test_a_tolerant_pool_mirror_cleans_only_under_its_success(self) -> None:
        mirror_run = ('cd "$GITHUB_WORKSPACE"\nreuse=reused\n  if ! git reset -q --hard || ! git clean -ffdxq; then '
                      'reuse=fresh; fi\nif [[ $reuse == fresh ]]; then\n  find . -mindepth 1 -maxdepth 1 -exec rm -rf {} +\nfi')
        mirror = {"id": "mirror", "run": mirror_run, "continue-on-error": True}
        lay = {"uses": DOWNLOAD, "if": "steps.mirror.outcome == 'success'", "with": {"path": "scripts/ci"}}
        self.assertEqual(problems({"w.yml": fixture(POOL, [mirror, lay])}), [])
        ungated = {"uses": DOWNLOAD, "with": {"path": "scripts/ci"}}
        self.assertEqual(len(problems({"w.yml": fixture(POOL, [mirror, ungated])})), 1)
        anonymous = {key: value for key, value in mirror.items() if key != "id"}
        self.assertEqual(len(problems({"w.yml": fixture(POOL, [anonymous, lay])})), 1)

    def test_a_one_shot_runner_is_not_held_to_it(self) -> None:
        for runs_on in ("ubuntu-24.04", "blacksmith-4vcpu-ubuntu-2404"):
            document = fixture(runs_on, [{"uses": DOWNLOAD, "with": {"name": "a", "path": "dist"}}])
            self.assertEqual(problems({"w.yml": document}), [])

    def test_a_matrix_runner_that_resolves_to_self_hosted_is_held_to_it(self) -> None:
        # Codex (#40784 F2, BLOCK at 341c7c1b): `${{ matrix.runner }}` named no selector, so the guard skipped the
        # job though one cell is self-hosted. Each cell is read; a matrix nothing resolves is held to it (fail closed).
        download = [{"uses": DOWNLOAD, "with": {"name": "a", "path": "dist"}}]
        for label, matrix in (("a self-hosted cell", {"runner": ["ubuntu-24.04", "self-hosted"]}),
                              ("a pool cell", {"runner": ["${{ vars.LINUX_RUNNER }}"]}),
                              ("an include cell", {"include": [{"runner": "self-hosted"}]}),
                              ("a matrix nothing resolves", "${{ fromJSON(needs.plan.outputs.matrix) }}")):
            with self.subTest(label):
                document = fixture("${{ matrix.runner }}", download)
                document["jobs"]["j"]["strategy"] = {"matrix": matrix}
                self.assertEqual(len(problems({"w.yml": document})), 1)
        hosted = fixture("${{ matrix.runner }}", download)
        hosted["jobs"]["j"]["strategy"] = {"matrix": {"runner": ["ubuntu-24.04", "blacksmith-4vcpu-ubuntu-2404"]}}
        self.assertEqual(problems({"w.yml": hosted}), [])

    def test_every_download_of_a_job_is_checked(self) -> None:
        steps = [{"uses": DOWNLOAD, "with": {"name": "a", "path": "${{ runner.temp }}/a"}},
                 {"uses": DOWNLOAD, "with": {"name": "b", "path": "b"}}]
        self.assertEqual(len(problems({"w.yml": fixture(POOL, steps)})), 1)



class ContainerActions(unittest.TestCase):
    def test_no_container_action_reads_the_runner_temp_directory(self) -> None:
        found = container_problems(load_all(), load_actions())
        self.assertEqual(found, [], "a container action cannot see ${{ runner.temp }} (only the workspace is "
                         "mounted); stage its input in a cleaned workspace directory:\n  " + "\n  ".join(found))

    def test_a_known_or_docker_url_action_reading_runner_temp_is_named(self) -> None:
        for uses in ("pypa/gh-action-pypi-publish@cef221092ed1bacb1cc03d23a2d87d1d172e277b",
                     "docker://alpine:3.20"):
            for field, value in (("with", {"packages-dir": "${{ runner.temp }}/dist"}),
                                 ("env", {"DIST": "${{runner.temp}}/dist"}),
                                 ("with", {"args": "ls $RUNNER_TEMP/dist"})):
                with self.subTest(uses=uses, field=field):
                    document = fixture(POOL, [{"uses": uses, field: value}])
                    self.assertEqual(len(container_problems({"w.yml": document})), 1)

    def test_a_workspace_path_or_a_host_action_passes(self) -> None:
        document = fixture(POOL, [{"uses": "pypa/gh-action-pypi-publish@v1", "with": {"packages-dir": "dist"}},
                                  {"uses": "actions/attest-build-provenance@v4",
                                   "with": {"subject-path": "${{ runner.temp }}/dist/*.tar.gz"}}])
        self.assertEqual(container_problems({"w.yml": document}), [])

    def test_a_local_docker_action_is_read_from_its_manifest(self) -> None:
        with mock.patch.object(sys.modules[__name__], "local_action_runs_in_a_container",
                               side_effect=lambda uses: uses == "./.github/actions/in-docker"):
            for uses, count in (("./.github/actions/in-docker", 1), ("./.github/actions/composite", 0)):
                with self.subTest(uses=uses):
                    document = fixture(POOL, [{"uses": uses, "with": {"dir": "${{ runner.temp }}/x"}}])
                    self.assertEqual(len(container_problems({"w.yml": document})), count)
        self.assertFalse(local_action_runs_in_a_container("./.github/actions/runner-cargo-home"))

    def test_a_composite_action_step_is_checked(self) -> None:
        action = {"runs": {"using": "composite", "steps": [
            {"uses": "docker://alpine:3.20", "env": {"D": "${{ runner.temp }}"}}]}}
        self.assertEqual(len(container_problems({}, {".github/actions/x/action.yml": action})), 1)


if __name__ == "__main__":
    unittest.main()
