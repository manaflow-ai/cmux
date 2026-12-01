"""A cmux-next.yml step's commands, read from its script when the step runs one.

To keep cmux-next.yml under GitHub's workflow file size limit (tests/test_ci_workflow_file_size.py), some steps
run `bash -e scripts/ci/cmux-next-steps/<step>.sh` instead of an inline `run: |` block; their env: stays in the
workflow. Tests that check a step's commands read them through step_run.
"""
from __future__ import annotations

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


ANCHORED_KEY = re.compile(r"^( *)([A-Za-z0-9_-]+): &([A-Za-z0-9_-]+)\n", re.MULTILINE)
ALIASED_KEY = re.compile(r"^( *)([A-Za-z0-9_-]+): \*([A-Za-z0-9_-]+)$", re.MULTILINE)


def expand_aliases(text: str) -> str:
    """TEXT with each block-mapping alias (`with: *name`) replaced by the block its anchor (`with: &name`) holds.

    To keep cmux-next.yml under GitHub's size limit, a step repeated in two jobs reads its `with:` or `env:` block
    from the first copy by a YAML anchor; a text check of the second copy reads the block it resolves to."""
    blocks = {}
    for match in ANCHORED_KEY.finditer(text):
        indent = len(match.group(1))
        lines = []
        for line in text[match.end():].splitlines(keepends=True):
            if line.strip() and len(line) - len(line.lstrip(" ")) <= indent:
                break
            lines.append(line)
        while lines and not lines[-1].strip():
            lines.pop()
        blocks[match.group(3)] = (indent, lines)

    def expand(match: re.Match) -> str:
        if match.group(3) not in blocks:
            return match.group(0)
        indent, lines = blocks[match.group(3)]
        shift = len(match.group(1)) - indent
        body = "".join((" " * shift + line if shift >= 0 else line[-shift:]) if line.strip() else line for line in lines)
        return f"{match.group(1)}{match.group(2)}:\n{body.rstrip(chr(10))}"
    return ALIASED_KEY.sub(expand, text)


def inline_steps(text: str) -> str:
    """Workflow TEXT with each moved step's script put back as the `run: |` block it was, and each block-mapping
    alias expanded to its anchor's block."""
    def inline(match: re.Match) -> str:
        indent = match.group(1) + "  "
        body = "".join(indent + line if line.strip() else line
                       for line in step_body(match.group(2)).splitlines(keepends=True))
        return f"{match.group(1)}run: |\n{body.rstrip(chr(10))}"
    return expand_aliases(STEP_CALL_LINE.sub(inline, text))
