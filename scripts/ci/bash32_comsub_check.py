#!/usr/bin/env python3
"""Find command substitutions macOS /bin/bash 3.2 cannot parse when they run, though `bash -n` passes.

bash 3.2 parses the body of a $( ... ) again when it runs it, and that second parse is not the first one: a case
pattern with no leading paren inside $( ) (`arm64|aarch64) ...`) ends the substitution early, and a heredoc whose
body has an apostrophe inside $( ) is misread. `bash -n` never runs the substitution, so it passes: cmux#78446 put
such a case in scripts/cmux-next/nightly-app-ffi-tip-pin.sh, check-bash32-parse.sh passed it, and four NIGHTLY
runs died with "command substitution: syntax error near unexpected token `newline'" (12-10,
fixed by #79549).

This finds every $( ... ) in each script (a scanner that knows quotes, comments, heredocs, $(( )), backticks and
case patterns), then has the bash under test parse each body the way it does at run time, with nothing run:

    x="$(set -n
    BODY
    )"

under `env -i`, PATH=/nonexistent, in an empty directory. A body that bash 3.2 refuses and a modern bash (--modern,
default the first bash on PATH that is 4 or newer) accepts is the bash 3.2 bug; a body both refuse is this scanner's
misread and is not reported. One bash run per script finds the scripts to look at; each of their bodies is then
parsed on its own.

    bash32_comsub_check.py --bash /bin/bash [--modern BASH] [--files-from LIST | FILE ...]
    bash32_comsub_check.py --list FILE     print each body's line and first line (no bash; the scanner only)

Exit 0: none found; 1: each found body named as FILE:LINE; 2: usage.
"""
from __future__ import annotations

import argparse
import os
import re
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

WORD_END = set(" \t\n;&|()<>")
HEREDOC = re.compile(r"<<(-?)[ \t]*(?:'([^'\n]+)'|\"([^\"\n]+)\"|\\?([A-Za-z_][A-Za-z0-9_]*))")


class Scanner:
    """Collects (line, body) for every $( ... ) in TEXT, nested ones too."""

    def __init__(self, text: str):
        self.t = text
        self.n = len(text)
        self.bodies: list[tuple[int, str]] = []
        self.pending: list[tuple[str, bool]] = []  # heredocs whose bodies start at the next newline

    def line_of(self, i: int) -> int:
        return self.t.count("\n", 0, i) + 1

    def skip_heredocs(self, i: int) -> int:
        """At a newline (index I): skip the bodies of the heredocs opened on the line it ends."""
        i += 1
        for delim, dash in self.pending:
            while i < self.n:
                end = self.t.find("\n", i)
                end = self.n if end < 0 else end
                line = self.t[i:end]
                i = end + 1
                if (line.lstrip("\t") if dash else line) == delim:
                    break
        self.pending = []
        return i - 1  # the caller steps past the last newline

    def squote(self, i: int) -> int:
        j = self.t.find("'", i + 1)
        return self.n if j < 0 else j + 1

    def backtick(self, i: int) -> int:
        i += 1
        while i < self.n and self.t[i] != "`":
            i += 2 if self.t[i] == "\\" else 1
        return i + 1

    def dquote(self, i: int) -> int:
        i += 1
        while i < self.n:
            c = self.t[i]
            if c == "\\":
                i += 2
            elif c == '"':
                return i + 1
            elif c == "`":
                i = self.backtick(i)
            elif self.t.startswith("$((", i):
                i = self.arith(i + 3)
            elif self.t.startswith("$(", i):
                i = self.comsub(i + 2)
            else:
                i += 1
        return i

    def arith(self, i: int) -> int:
        depth = 2
        while i < self.n and depth:
            c = self.t[i]
            if c == "(":
                depth += 1
            elif c == ")":
                depth -= 1
            i += 1
        return i

    def comsub(self, i: int) -> int:
        """I is just past `$(`: record the body, return the index past its `)`."""
        start = i
        end = self.code(i, closing=True)
        self.bodies.append((self.line_of(start), self.t[start:end - 1]))
        return end

    def code(self, i: int, closing: bool) -> int:
        """Shell code from I; with CLOSING, up to and past the `)` that ends a $( ... )."""
        depth = 0
        cases: list[str] = []  # per open case: "head" (before `in`), "pattern" or "body"
        word = ""
        word_start = True  # at the start of a word (where `#` starts a comment)
        pattern_open = False  # a leading `(` of the current case pattern was seen
        while i < self.n:
            c = self.t[i]
            if c in WORD_END:
                w, word = word, ""
                if w == "case":
                    cases.append("head")
                elif w == "in" and cases and cases[-1] == "head":
                    cases[-1] = "pattern"
                    pattern_open = False
                elif w == "esac" and cases and cases[-1] in ("pattern", "body"):
                    cases.pop()
            if c == "\\":
                word += self.t[i:i + 2]
                i += 2
                word_start = False
                continue
            if c == "'":
                j = self.squote(i)
                word += "'"
                i, word_start = j, False
                continue
            if c == '"':
                word += '"'
                i, word_start = self.dquote(i), False
                continue
            if c == "`":
                word += "`"
                i, word_start = self.backtick(i), False
                continue
            if c == "#" and word_start:
                j = self.t.find("\n", i)
                i = self.n if j < 0 else j
                continue
            if self.t.startswith("$((", i):
                word += "$"
                i, word_start = self.arith(i + 3), False
                continue
            if self.t.startswith("$(", i):
                word += "$"
                i, word_start = self.comsub(i + 2), False
                continue
            if self.t.startswith("<<<", i):
                i += 3
                word_start = True
                continue
            if self.t.startswith("<<", i):
                m = HEREDOC.match(self.t, i)
                if m:
                    delim = m.group(2) or m.group(3) or m.group(4)
                    self.pending.append((delim, m.group(1) == "-"))
                    i = m.end()
                    word_start = True
                    continue
            if c == "\n":
                if self.pending:
                    i = self.skip_heredocs(i)
                i += 1
                word_start = True
                continue
            if cases and cases[-1] == "pattern":
                if c == "(" and not pattern_open:
                    pattern_open = True
                    i += 1
                    word_start = True
                    continue
                if c == ")":
                    cases[-1] = "body"
                    i += 1
                    word_start = True
                    continue
            if cases and cases[-1] == "body" and self.t.startswith(";;", i):
                cases[-1] = "pattern"
                pattern_open = False
                i += 3 if self.t.startswith(";;&", i) else 2
                word_start = True
                continue
            if cases and cases[-1] == "body" and self.t.startswith(";&", i):
                cases[-1] = "pattern"
                pattern_open = False
                i += 2
                word_start = True
                continue
            if c == "(":
                depth += 1
            elif c == ")":
                if depth == 0 and closing:
                    return i + 1
                depth = max(0, depth - 1)
            if c in WORD_END:
                word_start = True
            else:
                word += c
                word_start = False
            i += 1
        return i


def bodies(text: str) -> list[tuple[int, str]]:
    s = Scanner(text)
    s.code(0, closing=False)
    return sorted(s.bodies)


def wrap(body: str) -> str:
    return 'x="$(set -n\n' + body + '\n)"\n'


def refused(bash: str, script: str, cwd: str) -> str:
    """The parse errors BASH prints for SCRIPT run with nothing on PATH in CWD ('' when it has none)."""
    path = Path(cwd) / "wrapped.sh"
    path.write_text(script, encoding="utf-8")
    # Only a parse error is this check's red. A parse that outlives its limit (a busy or cold runner) gets one
    # retry with a longer limit, then a warning naming it, never a red (tests/test_ci_timeout_handlers.py).
    r = None
    for limit in (20, 120):
        try:
            r = subprocess.run([bash, str(path)], cwd=cwd, capture_output=True, text=True, timeout=limit,
                               errors="replace", env={"PATH": "/nonexistent", "HOME": cwd, "LC_ALL": "C"})
            break
        except subprocess.TimeoutExpired:
            continue
    if r is None:
        print(f"::warning::{bash} did not finish parsing a wrapped body within 120 s; not judged", file=sys.stderr)
        return ""
    lines = [l for l in r.stderr.splitlines() if "syntax error" in l or "unexpected EOF" in l or "unexpected end" in l]
    return "\n".join(lines)


def modern_bash() -> str:
    for cand in (shutil.which("bash"), "/opt/homebrew/bin/bash", "/usr/local/bin/bash", "/bin/bash", "/usr/bin/bash"):
        if not cand or not os.path.exists(cand):
            continue
        try:
            v = subprocess.run([cand, "-c", "echo ${BASH_VERSINFO[0]}"], capture_output=True, text=True, timeout=5).stdout
        except (OSError, subprocess.TimeoutExpired):
            continue
        if v.strip().isdigit() and int(v) >= 4:
            return cand
    return ""


def check(files: list[str], bash: str, modern: str) -> list[str]:
    found = []
    with tempfile.TemporaryDirectory() as cwd:
        for f in files:
            try:
                text = Path(f).read_text(encoding="utf-8", errors="replace")
            except OSError:
                continue
            if "$(" not in text:
                continue
            bs = bodies(text)
            if not bs:
                continue
            # One run per script: most scripts have no such body.
            if not refused(bash, "".join(wrap(b) for _, b in bs), cwd):
                continue
            for line, body in bs:
                why = refused(bash, wrap(body), cwd)
                if not why:
                    continue
                if modern and refused(modern, wrap(body), cwd):
                    continue  # a modern bash refuses it too: the scanner misread this body
                first = why.splitlines()[0]
                first = re.sub(r"^.*?wrapped\.sh: ", "", first)
                found.append(f"{f}:{line}: this $( ... ) does not parse when macOS /bin/bash 3.2 runs it ({first})")
    return found


def main(argv: list[str]) -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--bash", default=os.environ.get("CMUX_PARSE_BASH", "/bin/bash"))
    ap.add_argument("--modern", default=None, help="a bash 4+ that tells a misread body from the bash 3.2 bug")
    ap.add_argument("--files-from")
    ap.add_argument("--list", action="store_true")
    ap.add_argument("files", nargs="*")
    a = ap.parse_args(argv)
    files = list(a.files)
    if a.files_from:
        files += [l for l in Path(a.files_from).read_text(encoding="utf-8").splitlines() if l.strip()]
    if not files:
        ap.error("no FILE")
    if a.list:
        for f in files:
            for line, body in bodies(Path(f).read_text(encoding="utf-8", errors="replace")):
                print(f"{f}:{line}: {body.strip().splitlines()[0] if body.strip() else ''}")
        return 0
    modern = modern_bash() if a.modern is None else a.modern
    found = check(files, a.bash, modern)
    for line in found:
        f, rest = line.split(":", 1)
        print(f"::error file={f},line={rest.split(':', 1)[0]}::{rest.split(': ', 1)[1]}", file=sys.stderr)
    if found:
        print("Rewrite each for bash 3.2: a case pattern inside $( ) takes a leading paren, `(arm64|aarch64)`; a heredoc"
              " inside $( ) moves to a function or a file.", file=sys.stderr)
    return 1 if found else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
