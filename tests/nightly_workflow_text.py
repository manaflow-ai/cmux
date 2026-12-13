"""nightly.yml with its moved step scripts put back inline, for workflow tests.

To stay under GitHub's workflow file size limit, some nightly.yml steps run
`bash scripts/ci/nightly-steps/<step>.sh` (cmux-owned ones: `bash .github/scripts/nightly/<step>.sh`; `bash -e` for a block that ran under GitHub's
default `bash -e {0}` without its own `set -e`; or the same path under
.publish-tooling/, or build-sign-notarize-nightly's
`s=<path>; [ -f "$s" ] || s=".nightly-signing-control/$s"; bash "$s"` for an
unsigned resume of an older tree, with a further `.publish-tooling/` fallback where nightly-next-one
reuses the step) instead of an inline `run: |` block. Tests that read the
workflow's text or YAML read this expansion, so they keep checking those
steps' commands in place.

A github-script step can move the same way: its `script:` becomes
`return await require('./scripts/ci/nightly-steps/<step>.cjs')({...})`, and the module
holds the inline script verbatim inside `module.exports = async ({...}) => {` ... `};`.
"""
from __future__ import annotations
# guard-inputs: scripts/ci/nightly-steps/ scripts/nightly/ .github/scripts/nightly/ .github/workflows/nightly.yml

from pathlib import Path
import re

ROOT = Path(__file__).resolve().parents[1]
NIGHTLY_YML = ROOT / ".github/workflows/nightly.yml"
STEP_CALL = re.compile(
    r"^(?P<indent> *)run: (?P<anchor>&[A-Za-z0-9_-]+ )?(?:bash (?:-e )?(?:\.publish-tooling/|\.nightly-signing-control/)?(?P<path>(?:scripts/ci/nightly-steps|scripts/nightly|\.github/scripts/nightly)/[A-Za-z0-9_.-]+\.sh)"
    # #80506: `s=scripts/nightly/<step>.sh; for r in .nightly-signing-control .publish-tooling; do [ ! -f "$r/$s" ] ||
    # { s=$r/$s; break; }; done; bash -e "$s"` (the signing tree's copy first, then the publish tooling's).
    r'|s=(?P<loop_path>(?:scripts/ci/nightly-steps|scripts/nightly|\.github/scripts/nightly)/[A-Za-z0-9_.-]+\.sh); '
    r'for r in [A-Za-z0-9_. -]+; do \[ ! -f "\$r/\$s" \] \|\| \{ s=\$r/\$s; break; \}; done; bash (?:-e )?"\$s"'
    r"|s=(?P<signing_path>scripts/ci/nightly-steps/[A-Za-z0-9_.-]+\.sh); "
    r'\[ -f "\$s" \] \|\| s="\.nightly-signing-control/\$s"; '
    r'(?:\[ -f "\$s" \] \|\| s="\.publish-tooling/\$\{s#\*/\}"; )?bash (?:-e )?"\$s")[ \t]*$',
    re.MULTILINE,
)


SCRIPT_CALL = re.compile(
    r"^(?P<indent> *)script: return await require\('\./(?P<path>(?:scripts/ci/nightly-steps|\.github/scripts/nightly)/[A-Za-z0-9_.-]+\.cjs)'\)\(\{[^}]*\}\)[ \t]*$",
    re.MULTILINE,
)


def script_body(path: str) -> str:
    """A moved github-script module's inline script: without its `//` header and its module.exports wrapper."""
    lines = (ROOT / path).read_text().splitlines()
    while lines and lines[0].startswith("//"):
        lines.pop(0)
    assert lines[0].startswith("module.exports = async (") and lines[-1] == "};", path
    return "\n".join(lines[1:-1])


def step_body(path: str) -> str:
    """A moved step's script without its shebang and leading comment header."""
    lines = (ROOT / path).read_text().splitlines()
    while lines and lines[0].startswith("#"):
        lines.pop(0)
    return "\n".join(lines)


def expand(text: str) -> str:
    def inline(match: re.Match[str]) -> str:
        path = match.group("path") or match.group("loop_path") or match.group("signing_path")
        if not (ROOT / path).is_file():
            return match.group(0)
        indent = match.group("indent")
        body = "\n".join(f"{indent}  {line}" if line else "" for line in step_body(path).split("\n"))
        # A YAML anchor on the call (`run: &warm-checkout-run bash ...`, #25948) stays on the inlined block,
        # so the steps that reuse it (`run: *warm-checkout-run`) read the same script.
        return f"{indent}run: {match.group('anchor') or ''}|\n{body}"

    return inline_scripts(STEP_CALL.sub(inline, text))


def inline_scripts(text: str) -> str:
    """TEXT with only its moved github-script modules put back inline (moved `run:` steps stay calls)."""
    def inline_script(match: re.Match[str]) -> str:
        path = match.group("path")
        if not (ROOT / path).is_file():
            return match.group(0)
        indent = match.group("indent")
        body = "\n".join(f"{indent}  {line}" if line else "" for line in script_body(path).split("\n"))
        return f"{indent}script: |\n{body}"

    return SCRIPT_CALL.sub(inline_script, text)


# Jobs moved out of nightly.yml into a reusable workflow it calls under the same job id, to stay under GitHub's
# workflow size limit (tests/test_workflow_file_size.py). The callee reads each needs output the job used as a
# workflow_call input the caller passes (`with: K: ${{ needs.J.outputs.O }}`). tests/workflow_jobs.py inline_calls()
# does the same for a loaded document.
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
    import yaml  # tests only

    workflows = workflows or NIGHTLY_YML.parent
    for job, callee_name in MOVED_JOBS.items():
        span = _job_block(text, job)
        if span is None:
            continue
        caller_text = text[span[0]:span[1]]
        caller = (yaml.safe_load(caller_text) or {}).get(job) or {}
        if caller.get("uses") != f"./.github/workflows/{callee_name}":
            continue
        callee_text = (workflows / callee_name).read_text(encoding="utf-8")
        body_span = _job_block(callee_text, job)
        if body_span is None:
            continue
        head = re.match(rf"  {re.escape(job)}:[^\n]*\n", callee_text[body_span[0]:]).end()
        start, end = body_span[0] + head, body_span[1]
        edits = []
        for token in yaml.scan(callee_text):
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


def nightly_source() -> str:
    """nightly.yml's text with its moved jobs put back (inline_moved_jobs), its moved step scripts left as calls."""
    return inline_moved_jobs(NIGHTLY_YML.read_text(encoding="utf-8"))


def nightly_text() -> str:
    return expand(nightly_source())


def workflow_text(name: str) -> str:
    """Another workflow (one nightly.yml calls, such as nightly-compilation-cache.yml) with its moved steps inline."""
    return expand((ROOT / ".github/workflows" / name).read_text(encoding="utf-8"))


STEP_ANCHOR = re.compile(r"^( *)- &([A-Za-z0-9_-]+)\n((?:\1  .*\n|\n(?=\1  ))+)", re.MULTILINE)
# A `key: &name` anchor inside an anchored step (the publish lease's `env: &next-publish-lease`, #42267), or a
# scalar one, `key: &name value` (the Chromium engine fetch's `&r2a ${{ secrets... }}`, #45938): a written-out
# copy of that step drops it, so the text keeps one anchor per name and stays valid YAML, and the copy's later
# `*name` reuses still read the first one.
NESTED_ANCHOR = re.compile(r"^( *[^ #\n][^\n]*?:) &[A-Za-z0-9_-]+(?=$| )", re.MULTILINE)


def write_out_step_aliases(text: str) -> str:
    """Every `- &name` step and its `- *name` reuses written out as plain `- name: ...` steps.

    Steps repeated across jobs are written once as YAML anchors (tests/test_nightly_workflow_size.py);
    line-based checks that look for `      - name: <step>` in each job read this form.
    """
    anchors = {m.group(2): (m.group(1), m.group(3)) for m in STEP_ANCHOR.finditer(text)}

    def alias(match: re.Match[str]) -> str:
        indent, name = match.group(1), match.group(2)
        if anchors.get(name, ("",))[0] != indent:
            return match.group(0)
        return f"{indent}- " + NESTED_ANCHOR.sub(r"\1", anchors[name][1][len(indent) + 2:])

    text = re.sub(r"^( *)- \*([A-Za-z0-9_-]+)\n", alias, text, flags=re.MULTILINE)
    text = STEP_ANCHOR.sub(lambda m: f"{m.group(1)}- " + m.group(3)[len(m.group(1)) + 2:], text)
    scalars = {
        m.group(1): m.group(2)
        for m in re.finditer(r"^[ \t]*(?:- )?[A-Za-z0-9_.-]+: &([A-Za-z0-9_-]+) ([^|>\n][^\n]*)$", text, re.MULTILINE)
    }
    return re.sub(
        r"^([ \t]*(?:- )?[A-Za-z0-9_.-]+:) \*([A-Za-z0-9_-]+)[ \t]*$",
        lambda m: f"{m.group(1)} {scalars[m.group(2)]}" if m.group(2) in scalars else m.group(0),
        text,
        flags=re.MULTILINE,
    )


if __name__ == "__main__":
    # tests/test_nightly_universal_build.sh reads this: moved scripts inline, every step written out.
    # An argument names a workflow nightly.yml calls (nightly-compilation-cache.yml) to print instead.
    import sys
    print(write_out_step_aliases(workflow_text(sys.argv[1]) if len(sys.argv) > 1 else nightly_text()), end="")
