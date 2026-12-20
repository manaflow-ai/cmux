"""nightly.yml with the jobs it moved into reusable workflows put back inline, as one job graph.

GitHub refuses a workflow file near 512,000 bytes, so nightly.yml calls some of its jobs from their own file under the
same job id. Readers that walk the nightly's jobs (tests, nightly-sim) use inline_moved_jobs() to see them in place.
"""

from __future__ import annotations

import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
WORKFLOWS = ROOT / ".github" / "workflows"


def _yaml():
    try:
        import yaml  # noqa: PLC0415
    except ImportError:
        sys.path.insert(0, str(ROOT / "scripts" / "ci" / "_vendor"))
        import yaml  # noqa: PLC0415
    return yaml


# Jobs moved out of nightly.yml into a reusable workflow it calls under the same job id, to stay under GitHub's
# workflow size limit (tests/test_workflow_file_size.py). The callee reads each needs output the job used as a
# workflow_call input the caller passes (`with: K: ${{ needs.J.outputs.O }}`). Tests (tests/nightly_workflow_text.py)
# and nightly-sim (scripts/nightly-sim/sim.py) read nightly.yml with these jobs put back, so they see one job graph.
MOVED_JOBS = {"build-nightly-app": "nightly-build-app.yml"}
_PASSED_NEEDS = re.compile(r"^\$\{\{\s*(needs\.[A-Za-z0-9_-]+\.(?:outputs\.[A-Za-z0-9_-]+|result))\s*\}\}$")


def _job_block(text: str, job: str) -> tuple[int, int] | None:
    """The span of `  job:` and its lines (indented 4 or more, or blank) in a workflow's jobs mapping."""
    found = re.search(rf"^  {re.escape(job)}:[ \t]*(?:#.*)?\n", text, re.MULTILINE)
    if not found:
        return None
    end = found.end()
    for line in text[found.end():].splitlines(keepends=True):
        if line.strip() and not line.startswith("    "):
            break
        end += len(line)
    while text[:end].endswith("\n\n"):  # leave the blank lines between jobs where they were
        end -= 1
    return found.start(), end


def inline_moved_jobs(text: str, workflows: Path | None = None) -> str:
    """nightly.yml's TEXT with each MOVED_JOBS call replaced by the job as it read in one file: the callee's job body
    under the caller's needs and if, each input fed from a needs output read from that output again. The body's YAML
    anchors are renamed `moved-<name>` so they never repeat one nightly.yml defines."""
    yaml = _yaml()
    workflows = workflows or WORKFLOWS
    for job, callee_name in MOVED_JOBS.items():
        span = _job_block(text, job)
        if span is None:
            continue
        caller_text = text[span[0]:span[1]]
        # Only a call is parsed: a job still inline uses anchors defined elsewhere in nightly.yml, which its block
        # alone cannot resolve.
        if not re.search(rf"^    uses: \./\.github/workflows/{re.escape(callee_name)}[ \t]*$", caller_text, re.MULTILINE):
            continue
        caller = (yaml.load(caller_text, Loader=getattr(yaml, "CSafeLoader", yaml.SafeLoader)) or {}).get(job) or {}
        if caller.get("uses") != f"./.github/workflows/{callee_name}":
            continue
        if not (workflows / callee_name).is_file():  # a fixture tree with only nightly.yml
            continue
        callee_text = (workflows / callee_name).read_text(encoding="utf-8")
        body_span = _job_block(callee_text, job)
        if body_span is None:
            continue
        head = re.match(rf"  {re.escape(job)}:[^\n]*\n", callee_text[body_span[0]:]).end()
        start, end = body_span[0] + head, body_span[1]
        edits = []
        if "&" in callee_text or "*" in callee_text:
            yaml_loader = getattr(yaml, "CSafeLoader", yaml.SafeLoader)
            for token in yaml.scan(callee_text, Loader=yaml_loader):
                if isinstance(token, (yaml.AnchorToken, yaml.AliasToken)) and start <= token.start_mark.index < end:
                    edits.append((token.start_mark.index + 1, token.end_mark.index, "moved-" + token.value))
        body = callee_text
        for lo, hi, new in sorted(edits, reverse=True):
            body = body[:lo] + new + body[hi:]
        body = body[start:end + sum(len(new) - (hi - lo) for lo, hi, new in edits)]
        names = {key: m.group(1) for key, value in (caller.get("with") or {}).items()
                 if (m := _PASSED_NEEDS.match(str(value)))}
        body = re.sub(r"(?<![\w.-])inputs\.([A-Za-z0-9_-]+)", lambda m: names.get(m.group(1), m.group(0)), body)
        kept = []
        keep = False
        for line in caller_text.splitlines(keepends=True)[1:]:
            key = re.match(r"^    ([A-Za-z0-9_-]+):", line)
            if key:
                keep = key.group(1) in ("needs", "if")
            elif line.strip() and not line.startswith("     ") and not line.startswith("    #"):
                keep = False
            if keep:
                kept.append(line)
        text = text[:span[0]] + f"  {job}:\n" + "".join(kept) + body + text[span[1]:]
    return text
