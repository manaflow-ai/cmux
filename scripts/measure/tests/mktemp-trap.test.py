#!/usr/bin/env python3
"""Every `mktemp -d` under scripts/measure removes its folder on every exit.

A bench script that makes a scratch folder and removes it only on its last line leaks the folder
when a build fails (ENOSPC, a bench crash, a TERM): four leaked tab-switch workspaces of 13-18 GB
each filled a bench Mac's disk. The rule, checked statically on every script (so a new one cannot
forget it):

  1. A script with `mktemp -d` registers an EXIT trap (or git_fixture_trap_exit) in the same file.
  2. After the `mktemp -d`, no bare `exec CMD`: exec replaces the shell and drops the trap. A here-document's body
     is text the script hands to another program, not a line this shell runs: cloud-api-idle-spawns.sh writes a
     wrapper whose `exec` hands its own process to the real cmux on purpose. Only a body whose terminator line comes
     is skipped, so a `<<` that starts no here-document (a shift in `$(( ))`) hides no line after it.

Each registration block that also traps TERM and INT (its `mktemp -d` line down to its trap lines) is also run in bash
with an injected failure (a failing command under set -e, exit 3, TERM, INT): the folder must be gone and
the exit code kept (the failure's, 143, 130). A block whose trap calls a helper from a library the script sources
before its `mktemp -d` (measure_remove_scratch in app-at-commit.sh) runs with that library sourced first, as the
script does; a library is sourced this way only when it holds nothing but functions, assignments and bare fd
duplications (`exec 9>&1`).

The checker is also run on fixtures that break each rule, and on one that follows them, so a
checker that stops seeing a violation fails here too.
Run: python3 -I scripts/measure/tests/mktemp-trap.test.py
"""
import os
import re
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
MEASURE = ROOT / "scripts" / "measure"

TRAP = re.compile(r"(^|[;&{(]|then|do)\s*trap\s+\S.*\bEXIT\b|\bgit_fixture_trap_exit\b")
# A folder that is the run's output, handed back to the caller to read, is not scratch: it must outlive the script.
# Only a shared helper whose whole job is to make that folder is listed, with why; a script's own scratch never is.
KEEPS = {
    "scripts/measure/out-dir.sh": "measure_out_dir makes the OUT folder a bench writes its numbers to and prints it",
}
EXEC = re.compile(r"^\s*(\w+=\S+\s+)*exec\s+[^\s<>&0-9-]")


# `<<WORD`, `<<-WORD`, `<<'WORD'`, `<<"WORD"`; not a `<<<` here-string.
HEREDOC = re.compile(r"(?<!<)<<(?!<)(-?)\s*(['\"]?)([A-Za-z_][A-Za-z0-9_]*)\2")


def code_lines(text):
    """The lines bash runs as this script: no comment, and no heredoc body (a wrapper the script writes out, with
    its own `exec`, is another program; cloud-api-idle-spawns.sh's gh wrapper)."""
    ending = None
    for number, line in enumerate(text.splitlines(), 1):
        if ending is not None:
            if line.strip() == ending:
                ending = None
            continue
        if not line.lstrip().startswith("#"):
            yield number, line
            start = HEREDOC.search(line)
            if start:
                ending = start.group(3)


def heredoc_body_lines(text):
    """The line numbers of every here-document body and its terminator line. A `<<` whose terminator line never
    comes is not taken for a here-document, so it hides nothing."""
    lines = text.splitlines()
    body, index = set(), 0
    while index < len(lines):
        start, index = index, index + 1
        if lines[start].lstrip().startswith("#"):
            continue
        for match in HEREDOC.finditer(lines[start]):
            strip_tabs, word = match.group(1) == "-", match.group(3)
            end = next((i for i in range(index, len(lines))
                        if (lines[i].lstrip("\t") if strip_tabs else lines[i]) == word), None)
            if end is not None:
                body.update(range(index + 1, end + 2))
                index = end + 1
    return body


def violations(name, text):
    lines = list(code_lines(text))
    made = [n for n, line in lines if re.search(r"\bmktemp\s+-d\b", line)]
    if not made:
        return []
    found = []
    if not any(TRAP.search(line) for _, line in lines):
        found.append(f"{name}:{made[0]}: mktemp -d without an EXIT trap in the same file")
    data = heredoc_body_lines(text)
    for n, line in lines:
        if n > made[0] and n not in data and EXEC.match(line):
            found.append(f"{name}:{n}: exec after mktemp -d drops the EXIT trap")
    return found


FIXTURES = {
    "no-trap": ('out="$(mktemp -d)"\ntrue\nrm -rf "$out"\n', 1),
    "exec-drops-trap": ('out="$(mktemp -d)"\ntrap \'rm -rf "$out"\' EXIT\nexec python3 x.py\n', 1),
    "env-exec-drops-trap": ('out="$(mktemp -d)"\ntrap \'rm -rf "$out"\' EXIT\nFOO=1 exec python3 x.py\n', 1),
    "ok": ('out="$(mktemp -d)"\ntrap \'rm -rf "$out"\' EXIT INT TERM\npython3 x.py\n', 0),
    # A wrapper written through a here-document execs in its own process; an exec after the body is this shell's.
    "ok-exec-in-heredoc": ('out="$(mktemp -d)"\ntrap \'rm -rf "$out"\' EXIT\ncat >"$out/w" <<W\n#!/bin/bash\n'
                           'exec real "\\$@"\nW\ncat >"$out/v" <<-\'V\'\n\texec real "$@"\n\tV\npython3 x.py\n', 0),
    "exec-after-heredoc": ('out="$(mktemp -d)"\ntrap \'rm -rf "$out"\' EXIT\ncat >"$out/w" <<W\nexec real\nW\n'
                           'exec python3 x.py\n', 1),
    "exec-after-unclosed-heredoc": ('out="$(mktemp -d)"\ntrap \'rm -rf "$out"\' EXIT\necho $((1 <<n))\n'
                                    'exec python3 x.py\n', 1),
    "ok-no-mktemp": ("echo hi\nexec python3 x.py\n", 0),
    "ok-comment": ("# mktemp -d is described here\necho hi\n", 0),
    "ok-exec-in-heredoc": ('out="$(mktemp -d)"\ntrap \'rm -rf "$out"\' EXIT\ncat >w <<WRAP\nexec python3 x.py\nWRAP\n', 0),
    "heredoc-then-exec": ('out="$(mktemp -d)"\ntrap \'rm -rf "$out"\' EXIT\ncat >w <<\'WRAP\'\nexec a\nWRAP\nexec python3 x.py\n', 1),
}


TRAP_LINE = re.compile(r"^\s*trap\s")
INJECTED = [("false", 1), ("exit 3", 3), ("kill -TERM $$; sleep 1", 143), ("kill -INT $$; sleep 1", 130)]


def registration_blocks(text):
    """Every `mktemp -d` line with the trap lines that follow it within 15 lines, as one bash snippet.
    Only blocks that also trap TERM and INT (a script that cleans up on a kill, not only on a plain exit)."""
    lines = text.splitlines()
    for index, line in enumerate(lines):
        if line.lstrip().startswith("#") or not re.search(r"\bmktemp\s+-d\b", line):
            continue
        last = max((i for i in range(index + 1, min(index + 16, len(lines))) if TRAP_LINE.match(lines[i])), default=None)
        # A kill-trap block by its trap lines alone: a TERM or INT elsewhere in it (a timeout helper's perl signal
        # list, persona-walk.sh's to()) traps nothing.
        traps = "\n".join(l for l in lines[index:last + 1] if TRAP_LINE.match(l)) if last is not None else ""
        if "TERM" in traps and "INT" in traps:
            yield index + 1, "\n".join(lines[index:last + 1])


SOURCE_LINE = re.compile(r'^(?:\.|source)\s+"?(?:\$root/|\$\{root\}/)?(scripts/[A-Za-z0-9_./-]+\.sh)"?\s*$')
# `exec 9>&1` (a bare fd duplication, no command) only opens a descriptor: app-at-commit.sh keeps its caller's stdout so.
# `. "$(dirname "${BASH_SOURCE[0]}")/NAME.sh"` sources a sibling library (app-at-commit.sh's remove-scratch.sh).
LIBRARY_TOP = re.compile(
    r"^(#|$|\}|[A-Za-z_][A-Za-z0-9_]*\(\)\s*\{|[A-Za-z_][A-Za-z0-9_]*=|exec(\s+[0-9]+[<>]&?[0-9-]+)+\s*$"
    r'|\.\s+"\$\(dirname "\$\{BASH_SOURCE\[0\]\}"\)/[A-Za-z0-9_-]+\.sh"\s*$)'
)


def function_library(path):
    """True when PATH defines only functions and variables at its top level, so sourcing it runs nothing."""
    if not path.is_file():
        return False
    lines = path.read_text(errors="replace").splitlines()
    return all(LIBRARY_TOP.match(line) for line in lines if not line[:1].isspace())


def sourced_libraries(text, before_line):
    """The repository libraries TEXT sources at its top level before line BEFORE_LINE, as `. PATH` lines."""
    found = []
    for number, line in enumerate(text.splitlines(), 1):
        if number >= before_line:
            break
        match = SOURCE_LINE.match(line)
        if match and function_library(ROOT / match.group(1)):
            found.append(f'. "{ROOT / match.group(1)}"')
    return "\n".join(found)


def run_block(snippet, ending, prelude=""):
    with tempfile.TemporaryDirectory() as sandbox:
        script = f'set -euo pipefail\nroot="$PWD"\n{prelude}\n{snippet}\n{ending}\n'
        # This sandbox folder is the only TMPDIR the snippet sees, so what is left in it is what leaked.
        env = dict(os.environ, TMPDIR=sandbox)
        done = subprocess.run(["bash", "-c", script], env=env, cwd=sandbox, capture_output=True, text=True, timeout=60)
        return done.returncode, sorted(os.listdir(sandbox))


def runtime_failures(name, text):
    found = []
    for line, snippet in registration_blocks(text):
        prelude = sourced_libraries(text, line)
        for ending, want in INJECTED:
            code, left = run_block(snippet, ending, prelude)
            if left or code != want:
                found.append(f"{name}:{line}: after `{ending}` rc={code} (wanted {want}), left behind {left}")
    return found


RUNTIME_FIXTURE_BAD = 'out="$(mktemp -d)"\ntrap true EXIT\ntrap \'exit 130\' INT\ntrap \'exit 143\' TERM\n'
RUNTIME_FIXTURE_OK = 'out="$(mktemp -d)"\ntrap \'rm -rf -- "$out"\' EXIT\ntrap \'exit 130\' INT\ntrap \'exit 143\' TERM\n'
# A trap that calls a sourced library's helper: it cleans up with the library sourced, and fails when the
# script never sources it (the helper is not found, exit 127, and the folder stays).
HELPER_BLOCK = 'out="$(mktemp -d)"\ntrap \'measure_remove_scratch "$out"\' EXIT\ntrap \'exit 130\' INT\ntrap \'exit 143\' TERM\n'
RUNTIME_FIXTURE_HELPER_OK = ". scripts/measure/app-at-commit.sh\n" + HELPER_BLOCK
RUNTIME_FIXTURE_HELPER_UNSOURCED = HELPER_BLOCK
# Only an EXIT trap, so no kill-trap block to run: the INT and TERM words are in a timeout helper's perl signal
# list between the mktemp -d and the trap (persona-walk.sh's to()), not in a trap. A block is a kill-trap block by
# its trap lines alone.
EXIT_ONLY_WITH_SIGNAL_WORDS = ('out="$(mktemp -d)"\nto() { perl -e \'$SIG{$_}=sub{exit 142} for qw(INT TERM)\' "$@"; }\n'
                               'trap \'rm -rf -- "$out"\' EXIT\n')


def main():
    failed = []
    for name, (text, want) in FIXTURES.items():
        got = len(violations(name, text))
        if got != want:
            failed.append(f"fixture {name}: wanted {want} violation(s), got {got}")
    if not runtime_failures("fixture-bad", RUNTIME_FIXTURE_BAD):
        failed.append("runtime fixture without a cleanup trap did not fail")
    for problem in runtime_failures("fixture-ok", RUNTIME_FIXTURE_OK):
        failed.append("runtime fixture that cleans up failed: " + problem)
    for problem in runtime_failures("fixture-helper-ok", RUNTIME_FIXTURE_HELPER_OK):
        failed.append("runtime fixture that cleans up through a sourced helper failed: " + problem)
    if not runtime_failures("fixture-helper-unsourced", RUNTIME_FIXTURE_HELPER_UNSOURCED):
        failed.append("runtime fixture whose trap calls a helper it never sources did not fail")
    if list(registration_blocks(EXIT_ONLY_WITH_SIGNAL_WORDS)):
        failed.append("a block that traps only EXIT was run as a kill-trap block: INT and TERM outside its trap lines")
    scripts = sorted(p for p in MEASURE.rglob("*.sh") if "/tests/" not in p.as_posix())
    scripts += sorted(p for p in MEASURE.rglob("*.py") if "/tests/" not in p.as_posix())
    checked = 0
    for path in scripts:
        text = path.read_text(errors="replace")
        if "mktemp" not in text:
            continue
        checked += 1
        rel = path.relative_to(ROOT).as_posix()
        if rel in KEEPS:
            continue
        failed.extend(violations(rel, text))
        failed.extend(runtime_failures(rel, text))
    for rel in KEEPS:
        if not (ROOT / rel).is_file():
            failed.append(f"KEEPS lists {rel}, which is gone: drop it")
    if checked < 10:
        failed.append(f"only {checked} scripts with mktemp seen: the scan lost its way")
    if failed:
        print("\n".join(failed), file=sys.stderr)
        print(f"FAIL: {len(failed)} problem(s)", file=sys.stderr)
        return 1
    print(f"ok: {checked} scripts with mktemp, every mktemp -d is removed on exit")
    return 0


if __name__ == "__main__":
    sys.exit(main())
