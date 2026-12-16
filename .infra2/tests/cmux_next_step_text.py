"""A cmux-next.yml step's commands, read from its script when the step runs one.

To keep cmux-next.yml under GitHub's workflow file size limit (tests/test_ci_workflow_file_size.py), some steps
run `bash -e scripts/ci/cmux-next-steps/<step>.sh` instead of an inline `run: |` block; their env: stays in the
workflow. Tests that check a step's commands read them through step_run.
"""
from __future__ import annotations

import functools
from pathlib import Path
import re

ROOT = Path(__file__).resolve().parents[1]
# A step with `working-directory:` calls its script relative to that directory (`../../../scripts/...`).
STEP_CALL = re.compile(r"^bash -e (?:\.\./)*(scripts/ci/cmux-next-steps/[A-Za-z0-9_.-]+\.sh)$")


# The checks job's slow commands moved out of the workflow into this manifest (#59284); the step that starts them
# feeds it to the pool on stdin, so its commands are that step's commands.
SLOW_CHECKS = "scripts/ci/cmux-next-slow-checks.txt"


def step_body(path: str) -> str:
    """A moved step's script without its shebang and leading comment header, plus the slow-check manifest's
    commands when the script runs them."""
    lines = (ROOT / path).read_text().splitlines(keepends=True)
    while lines and lines[0].startswith("#"):
        lines.pop(0)
    body = "".join(lines)
    if SLOW_CHECKS in body:
        manifest = (ROOT / SLOW_CHECKS).read_text().splitlines()
        body = body.rstrip("\n") + "\n" + "".join(line + "\n" for line in manifest if line.strip() and not line.startswith("#"))
    return body


def step_run(step: dict) -> str:
    """STEP's `run:` text, or its script's body when the step runs a moved script."""
    run = str(step.get("run") or "")
    call = STEP_CALL.match(run.strip())
    return step_body(call.group(1)) if call else run


STEP_CALL_LINE = re.compile(r"^( *)run: bash -e (?:\.\./)*(scripts/ci/cmux-next-steps/[A-Za-z0-9_.-]+\.sh)$", re.MULTILINE)


@functools.lru_cache(maxsize=4)
def _inline_plan(text: str) -> tuple[tuple[int, int, str, str], ...]:
    """Exact workflow text's moved-step spans, with the original indent and path."""
    return tuple((match.start(), match.end(), match.group(1), match.group(2))
                 for match in STEP_CALL_LINE.finditer(text))


@functools.lru_cache(maxsize=4)
def _expanded_text(text: str, bodies: tuple[tuple[str, str], ...]) -> str:
    by_path = dict(bodies)
    parts, end = [], 0
    for start, stop, indent, path in _inline_plan(text):
        parts.append(text[end:start])
        body = "".join(indent + "  " + line if line.strip() else line
                       for line in by_path[path].splitlines(keepends=True))
        parts.append(f"{indent}run: |\n{body.rstrip(chr(10))}")
        end = stop
    parts.append(text[end:])
    return "".join(parts)


def inline_steps(text: str) -> str:
    """Workflow TEXT with each moved step's script put back as the `run: |` block it was.

    Re-read the current script bodies (including the slow-check manifest)
    before lookup. Only identical workflow and dependency contents reuse
    the immutable expanded text; paths and timestamps alone are insufficient.
    """
    plan = _inline_plan(text)
    if not plan:
        return text
    paths = dict.fromkeys(path for _, _, _, path in plan)
    bodies = tuple((path, step_body(path)) for path in paths)
    return _expanded_text(text, bodies)
