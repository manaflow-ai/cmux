"""The GitHub expression subset cmux-next.yml's `if:` and `runs-on:` use, evaluated against literal context.

Shared by tests/test_cmux_next_checks_workflow.py and the guards that import its evaluator. It lives apart from
that test so an importer does not inherit the test's reads (it reads the workflow notes under docs/, which a
docs-only pull request must not start: tests/test_ci_docs_only_prs.py, tests/test_ci_workflow_paths_cover_inputs.py).
"""
from __future__ import annotations

import json
import re
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts" / "ci"))
import gh_expressions  # noqa: E402


class _UnsetIsEmpty(dict):
    def __missing__(self, key):
        return ""


class _RunnerPools(dict):
    """Small GitHub-expression stand-in for `fromJSON(vars.RUNNER_POOLS).pool` and `fromJSON(vars.CI_LINUX_SPLIT || '{}')[key]`."""

    def __missing__(self, key):
        return ""

    def __getattr__(self, name):
        return self[name]


DEFAULT_RUNNER_POOLS = json.dumps({
    "linux_2": "blacksmith-2vcpu-ubuntu-2404",
    "linux_4": "blacksmith-4vcpu-ubuntu-2404",
    "linux_8": "blacksmith-8vcpu-ubuntu-2404",
    "linux_16": "blacksmith-16vcpu-ubuntu-2404",
    "linux_32": "blacksmith-32vcpu-ubuntu-2404",
    "macos_15": "blacksmith-6vcpu-macos-15",
    "macos_26": "blacksmith-6vcpu-macos-26",
    "macos_26_large": "blacksmith-12vcpu-macos-26",
})


def evaluate(expression: str, context: dict):
    """Evaluate a job `if:` or `runs-on:` against literal context values.

    Covers the subset of GitHub's expression syntax this workflow uses: `&&`, `||`, `!`,
    `==`, `!=`, `<=`, contains(), startsWith(), endsWith(), fromJSON(), format() and `!cancelled()` (true: the
    run was not cancelled). It resolves the github, needs, inputs, vars, env, steps and runner
    contexts; success() reads true and failure() false.
    A context name the test does not set reads as '' (unset).
    """
    text = expression.strip()
    # A value of several `${{ }}` pieces (the concurrency group's ready_for_review suffix) is their strings joined,
    # with any literal text between them, as GitHub renders it.
    pieces = gh_expressions.EXPRESSION.split(text)
    if len(pieces) > 3 or len(pieces) == 3 and (pieces[0] or pieces[2]):
        return "".join(str(evaluate("${{" + piece + "}}", context)) if index % 2 else piece
                       for index, piece in enumerate(pieces))
    if text.startswith("${{"):
        text = text[3:].rsplit("}}", 1)[0]
    text = text.replace("!cancelled()", "True")
    text = re.sub(r"\b(?:github|needs|inputs|vars|env|steps|runner)\.[A-Za-z0-9_.*-]+",
                  lambda match: f"_ctx[{match.group(0)!r}]", text)
    text = text.replace("&&", " and ").replace("||", " or ")
    text = re.sub(r"!(?!=)", " not ", text)
    text = re.sub(r"(?<!')\btrue\b(?!')", "True", text)
    # Blacksmith macOS on unless a test says otherwise (note-350 of the cmux-next workflow notes).
    eval_context = {"vars.RUNNER_POOLS": DEFAULT_RUNNER_POOLS, "vars.CI_BLACKSMITH_MACOS": "on", **context}
    names = {
        "_ctx": _UnsetIsEmpty(eval_context),
        "always": lambda: True,
        "success": lambda: True,
        "failure": lambda: False,
        "contains": lambda haystack, needle: needle in haystack,
        "startsWith": lambda value, prefix: str(value).startswith(prefix),
        "endsWith": lambda value, suffix: str(value).endswith(suffix),
        "fromJSON": lambda value: (
            _RunnerPools(json.loads(value)) if isinstance(json.loads(value), dict) else json.loads(value)
        ),
        "format": lambda template, *values: re.sub(r"\{(\d+)\}", lambda match: str(values[int(match.group(1))]), template),
    }
    return eval(text, {"__builtins__": {}}, names)  # noqa: S307 - this repository's workflow, not input
