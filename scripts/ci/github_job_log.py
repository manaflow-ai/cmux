"""Read GitHub job output without the runner's echo of each step's source."""
from __future__ import annotations

import re

# `gh run view --log` prepends the job and step to the runner's timestamp.
TIMESTAMP = re.compile(r"^(?:[^\t]*\t[^\t]*\t)?\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(?:\.\d+)?Z ?")
ANSI = re.compile(r"\x1b\[[0-9;]*[A-Za-z]")

SCRIPT_ECHO = "\x1b[36;1m"


def log_sections(text: str, *, keep_annotations: bool = False) -> list[tuple[str, bool, list[str]]]:
    """Return each step's command, error flag and actual output lines.

    GitHub echoes the script in cyan or shows an action's `with:` inputs in
    its opening group. A group a step prints itself can also be titled
    `Run ...`, so look for the echo before dropping that group.
    """
    steps: list[tuple[str, bool, list[str]]] = [("", False, [])]
    raw_lines = text.splitlines()
    in_header = False
    in_settings = False
    for index, raw in enumerate(raw_lines):
        raw_text = TIMESTAMP.sub("", raw.lstrip("\ufeff"))
        line = ANSI.sub("", raw_text)
        if line.startswith("##[group]Run "):
            following = raw_lines[index + 1] if index + 1 < len(raw_lines) else ""
            following_text = TIMESTAMP.sub("", following.lstrip("\ufeff"))
            if following_text.startswith(SCRIPT_ECHO) or following_text == "with:":
                steps.append((line.removeprefix("##[group]Run ").strip(), False, []))
                in_header = True
                in_settings = False
                continue
        if in_header:
            if line.startswith("##[endgroup]"):
                in_header = False
                continue
            if raw_text.startswith(SCRIPT_ECHO):
                continue
            if line.startswith("shell: ") or line in ("with:", "env:"):
                in_settings = True
                continue
            if in_settings and line.startswith("  "):
                continue
            # The runner can append failure output before it closes the group.
            in_header = False
        command, failed, lines = steps[-1]
        if line.startswith("##[error]"):
            steps[-1] = (command, True, lines)
        lines.append(line if keep_annotations else line.removeprefix("##[error]"))
    return steps


def job_output(text: str) -> str:
    """Return the whole job's output, accepting unwrapped command logs too."""
    return "\n".join(line for _, _, lines in log_sections(text) for line in lines)
