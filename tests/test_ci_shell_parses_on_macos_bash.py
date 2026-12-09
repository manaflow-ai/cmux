#!/usr/bin/env python3
"""Every tracked shell script parses under macOS /bin/bash 3.2, not only under Linux bash 5.

macOS ships bash 3.2.57 as /bin/bash, and `#!/usr/bin/env bash` resolves to it on a Mac without Homebrew bash.
bash 3.2 reads the body of a heredoc opened inside `$(...)` as shell text while it looks for the closing `)`: an
apostrophe or an unpaired double quote in the heredoc body (a Python comment saying "job's") makes it refuse the
whole file with "unexpected EOF while looking for matching `)'". bash 5 reads the body as data, so Linux CI stayed
green while tests/test_ci_self_hosted_guard.sh could not run on any Mac from c4945545ef (#36013) to #78046.

Two checks, one detector:
- everywhere (Linux CI included): every heredoc opened inside a `$(` on its own line must have a body whose
  quotes pair up, as bash 3.2's scan needs. The fix: read the program into a variable first
  (`IFS= read -r -d '' prog <<'PY' || true`) and run `python3 -c "$prog"`, or keep the heredoc outside the
  command substitution.
- where /bin/bash is 3.x (a Mac): the real parser, `/bin/bash -n`, on every tracked .sh file.
"""
from __future__ import annotations

import re
import subprocess
import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
HEREDOC = re.compile(r"<<(-?)[ \t]*(['\"]?)([A-Za-z_][A-Za-z0-9_]*)\2")


def tracked_shell_files() -> list[Path]:
    out = subprocess.run(["git", "-C", str(ROOT), "ls-files", "-z", "--", "*.sh"], check=True,
                         capture_output=True).stdout.decode()
    return [ROOT / name for name in out.split("\0") if name and (ROOT / name).is_file()]


def open_comsub_depth(prefix: str) -> int:
    """How many `$(` are open at the end of prefix; 0 when prefix ends inside quotes (a quoted `<<` is text).

    Each `$(` starts a fresh quoting context (`x="$(cmd <<'PY'` is inside the substitution, not the quotes)."""
    outer: list[str] = []  # the quote each open `$(` was entered from
    i, quote, parens = 0, "", [0]
    while i < len(prefix):
        c = prefix[i]
        if quote == "'":
            quote = "" if c == "'" else quote
        elif c == "\\":
            i += 1
        elif c == "$" and prefix[i + 1:i + 2] == "(":
            outer.append(quote)
            parens.append(0)
            quote = ""
            i += 1
        elif quote == '"':
            quote = "" if c == '"' else quote
        elif c in "'\"":
            quote = c
        elif c == "(" and outer:
            parens[-1] += 1
        elif c == ")" and outer:
            if parens[-1]:
                parens[-1] -= 1
            else:
                parens.pop()
                quote = outer.pop()
        i += 1
    return 0 if quote else len(outer)


def unpaired_quote(body: str) -> str | None:
    """The quote bash 3.2's scan of a `$(` is left inside after a heredoc body it reads as shell text.

    Only quotes: both refusals seen (#36013's apostrophe and the later PY_LIGHT block's) were an unpaired quote,
    and a paren count disagrees with the real parser on comment text. The /bin/bash -n check is exact on a Mac.
    """
    i, quote = 0, ""
    while i < len(body):
        c = body[i]
        if quote == "'":
            quote = "" if c == "'" else quote
        elif c == "\\":
            i += 1
        elif quote == '"':
            quote = "" if c == '"' else quote
        elif c in "'\"":
            quote = c
        i += 1
    return quote or None


def heredoc_in_comsub_problems(text: str) -> list[tuple[int, str, str]]:
    lines = text.split("\n")
    problems, n = [], 0
    while n < len(lines):
        line = lines[n]
        match = next((m for m in HEREDOC.finditer(line) if line[m.start() - 1:m.start()] != "<"
                      and line[m.end():m.end() + 1] != "<"), None)
        if match is None or not open_comsub_depth(line[:match.start()]):
            n += 1
            continue
        strip_tabs, tag = match.group(1) == "-", match.group(3)
        end = n + 1
        while end < len(lines) and (lines[end].lstrip("\t") if strip_tabs else lines[end]) != tag:
            end += 1
        quote = unpaired_quote("\n".join(lines[n + 1:end]))
        if quote:
            problems.append((n + 1, tag, f"an unpaired {quote} in its body (bash 3.2 reads on to end of file)"))
        n = end + 1
    return problems


class ShellParsesOnMacosBashTest(unittest.TestCase):
    def test_no_heredoc_inside_a_command_substitution_breaks_bash_3_2(self) -> None:
        found = []
        for path in tracked_shell_files():
            text = path.read_text(encoding="utf-8", errors="replace")
            for line, tag, problem in heredoc_in_comsub_problems(text):
                found.append(f"{path.relative_to(ROOT)}:{line}: heredoc {tag} inside $(...): {problem}")
        self.assertEqual(found, [], "macOS /bin/bash 3.2 refuses these files (module docstring has the fix):\n"
                         + "\n".join(found))

    def test_the_detector_flags_the_shapes_bash_3_2_refuses(self) -> None:
        refused = ["x=\"$(python3 - <<'PY'\n# it's\nPY\n)\"", "x=\"$(cat <<E\nsay \"x\nE\n)\""]
        passed = ["x=\"$(python3 - <<'PY'\nprint('ok')\nPY\n)\"", "cat <<'E'\nit's fine outside $(\nE",
                  "x=\"$(cat <<<\"it's\")\"", "eval \"$(awk '/<<EOF$/ { d = 1 }' f)\"\nit's\nEOF",
                  "IFS= read -r -d '' p <<'PY' || true\n# it's\nPY\nx=\"$(python3 -c \"$p\")\""]
        for text in refused:
            with self.subTest(refused=text):
                self.assertTrue(heredoc_in_comsub_problems(text))
        for text in passed:
            with self.subTest(passed=text):
                self.assertEqual(heredoc_in_comsub_problems(text), [])

    @unittest.skipUnless(Path("/bin/bash").exists(), "no /bin/bash")
    def test_every_tracked_script_parses_under_bin_bash_when_it_is_3_2(self) -> None:
        version = subprocess.run(["/bin/bash", "-c", "echo ${BASH_VERSINFO[0]}"], capture_output=True,
                                 text=True).stdout.strip()
        if version != "3":
            self.skipTest(f"/bin/bash is bash {version}, not macOS's 3.2")
        failed = []
        for path in tracked_shell_files():
            result = subprocess.run(["/bin/bash", "-n", str(path)], capture_output=True, text=True)
            if result.returncode:
                failed.append(f"{path.relative_to(ROOT)}: {(result.stderr.strip().splitlines() or ['?'])[0]}")
        self.assertEqual(failed, [], "\n".join(failed))


if __name__ == "__main__":
    unittest.main(verbosity=2 if "-v" in sys.argv else 1)
