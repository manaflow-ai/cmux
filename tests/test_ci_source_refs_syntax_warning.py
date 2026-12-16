"""Parsing a referrer's text for the helper walk must not print the text's own SyntaxWarning into the job log
(job 03949331732e397a15b1c97a printed "<unknown>:2: SyntaxWarning: invalid escape sequence" before its step results)."""
import sys
import unittest
import warnings
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "scripts" / "ci"))
import ci_source_refs  # noqa: E402


class ParsedPythonWarningTests(unittest.TestCase):
    def test_invalid_escape_in_the_text_is_not_warned_about(self):
        text = 'x = 1\ny = "a \\` b"\n'
        with warnings.catch_warnings(record=True) as seen:
            warnings.simplefilter("always")
            parsed = ci_source_refs._parsed_python(text)
        self.assertIsNotNone(parsed)
        self.assertEqual([str(w.message) for w in seen if issubclass(w.category, SyntaxWarning)], [])


if __name__ == "__main__":
    unittest.main()
