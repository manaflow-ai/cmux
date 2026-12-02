"""Read GitHub Actions job output separately from the runner's echoed step headers."""
from __future__ import annotations

import re

TIMESTAMP = re.compile(r"^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(?:\.\d+)?Z ?")
ANSI = re.compile(r"\x1b\[[0-9;]*[A-Za-z]")
SCRIPT_COLOR = "\x1b[36;1m"


def log_sections(text: str) -> list[tuple[str, bool, list[str]]]:
    """The log's steps as (command, failed, output lines), without timestamps, colors or echoed scripts.

    A step starts with `##[group]Run <command>`, and GitHub prints its script
    (colored), or an action's `with:` inputs, inside that group, so a signature
    spelled in a script (an `echo "::error::..."` branch never taken) must not
    count. A group a step prints itself may also be titled "Run ..."; its first
    line is output, not script, and it stays. A step failed when it printed an
    `##[error]` line. The command is what follows `Run ` (`actions/download-artifact@<sha>`
    for an action), "" before the first step.
    """
    steps: list[tuple[str, bool, list[str]]] = [("", False, [])]
    raw_lines = text.splitlines()
    in_header = False
    for index, raw in enumerate(raw_lines):
        message = TIMESTAMP.sub("", raw.lstrip("\ufeff"))
        line = ANSI.sub("", message)
        if line.startswith("##[group]Run "):
            following = raw_lines[index + 1] if index + 1 < len(raw_lines) else ""
            following_text = TIMESTAMP.sub("", following)
            if SCRIPT_COLOR in following or following_text.startswith("with:"):
                steps.append((line.removeprefix("##[group]Run ").strip(), False, []))
                in_header = True
                continue
        if in_header:
            if line.startswith("##[endgroup]"):
                in_header = False
                continue
            if SCRIPT_COLOR in message or not line or line.startswith(("with:", "env:", "shell:", " ", "\t")):
                continue
            # A runner can fail before printing the closing group marker.
            in_header = False
        command, failed, lines = steps[-1]
        if line.startswith("##[error]"):
            steps[-1] = (command, True, lines)
        lines.append(line.removeprefix("##[error]"))
    return steps


def job_output(text: str) -> str:
    """The entire job's output, with echoed step headers removed."""
    return "\n".join(line for _, _, lines in log_sections(text) for line in lines)
