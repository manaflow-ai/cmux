"""Every AppleScript (heredoc or .applescript file) in the eval closes each handler with its own name.

The apple target's tests stub osascript, so an AppleScript compile error (a handler `on f(...)`
closed by `end run`) reached a leased two-Mac run before anything noticed. This reads the
heredocs as text, so it runs on any OS.
"""
from pathlib import Path
import re
import unittest

HERE = Path(__file__).resolve().parent
HEREDOC = re.compile(r"<<-?'(?P<tag>[A-Z_]*OSA[A-Z_]*)'[^\n]*\n(?P<body>.*?)\n(?P=tag)\n", re.S)
HANDLER_OPEN = re.compile(r"^\s*(?:on|to)\s+([A-Za-z_][A-Za-z0-9_]*)\b")
HANDLER_CLOSE = re.compile(r"^\s*end\s+([A-Za-z_][A-Za-z0-9_]*)\s*$")
BLOCK_WORDS = {"tell", "repeat", "try", "if", "considering", "ignoring", "using", "with", "timeout", "transaction"}


def handler_errors(body):
    """Mismatched handler open/close pairs, as 'line N: ...' strings."""
    errors, open_name, open_line = [], None, 0
    for number, line in enumerate(body.splitlines(), 1):
        line = line.split("--", 1)[0]
        if (m := HANDLER_OPEN.match(line)) and m.group(1) not in BLOCK_WORDS | {"error"}:
            if open_name:
                errors.append(f"line {number}: handler {m.group(1)} opens inside {open_name} (line {open_line})")
            open_name, open_line = m.group(1), number
        elif (m := HANDLER_CLOSE.match(line)) and m.group(1) not in BLOCK_WORDS:
            if m.group(1) != open_name:
                errors.append(f"line {number}: end {m.group(1)} closes {open_name or 'nothing'} (line {open_line})")
            open_name = None
    if open_name:
        errors.append(f"handler {open_name} (line {open_line}) never closes")
    return errors


def heredocs():
    for path in sorted(HERE.rglob("*.sh")):
        for m in HEREDOC.finditer(path.read_text()):
            yield path, m.group("body")
    for path in sorted(HERE.rglob("*.applescript")):
        yield path, path.read_text()


class HandlerTests(unittest.TestCase):
    def test_every_heredoc_handler_closes_with_its_name(self):
        found = list(heredocs())
        self.assertTrue(any(p.name == "apple-quality.applescript" for p, _ in found),
                        "apple-quality.applescript not found; the quality-menu script moved")
        for path, body in found:
            with self.subTest(path=path.name):
                self.assertEqual(handler_errors(body), [])

    def test_detects_handler_closed_by_end_run(self):
        body = "on run argv\n  return 1\nend run\n\non helper(x)\n  return x\nend run\n"
        self.assertEqual(handler_errors(body), ["line 7: end run closes helper (line 5)"])

    def test_on_error_is_not_a_handler(self):
        body = "on run argv\n  try\n    error \"x\"\n  on error message\n    return message\n  end try\nend run\n"
        self.assertEqual(handler_errors(body), [])


if __name__ == "__main__":
    unittest.main()
