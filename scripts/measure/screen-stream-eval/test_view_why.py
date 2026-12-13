"""view_why in screen-stream-eval.sh: the err line names osascript's real error, not the tail of its source.

ssqc-0001 (2026-11-30) printed "window 1 failed: end repeat end tell return missing value end quality_item_of
OSA": the last lines of view.err were AppleScript source, and the execution error above them never reached the
err line. This runs the shell function itself, cut out of the script, on a view.err written here."""
import re
import subprocess
import tempfile
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parent.parent / "screen-stream-eval.sh"


def view_why_source() -> str:
    text = SCRIPT.read_text()
    match = re.search(r"^view_why\(\) \{\n.*?^\}\n", text, re.S | re.M)
    assert match, "view_why() not found in screen-stream-eval.sh"
    return match.group(0)


def run_view_why(err_text: str) -> str:
    with tempfile.TemporaryDirectory() as state:
        Path(state, "view.err").write_text(err_text)
        result = subprocess.run(
            ["bash", "-c", 'set -euo pipefail\n' + view_why_source() + 'view_why', "view_why"],
            env={"EVAL_STATE": state, "PATH": "/usr/bin:/bin"}, capture_output=True, text=True, check=True)
        return result.stdout


class ViewWhyTest(unittest.TestCase):
    def test_osascript_error_beats_trailing_source(self):
        err = "\n".join([
            "-:2310:2389: execution error: System Events got an error: Can’t get menu bar item \"View\" of "
            "menu bar 1 of application process \"Screen Sharing\". Invalid index. (-1719)",
            "        end try", "      end repeat", "    end tell", "  return missing value",
            "end quality_item_of", "OSA", ""])
        why = run_view_why(err)
        self.assertIn("execution error", why)
        self.assertIn("(-1719)", why)
        self.assertNotIn("quality_item_of OSA", why)

    def test_target_next_line_kept(self):
        why = run_view_why("noise 1\napple-high: selected window is missing or ambiguous; next: leave one "
                           "connection window in the selected process\nnoise 2\nnoise 3\n")
        self.assertTrue(why.startswith(": apple-high: selected window"), why)

    def test_plain_tail_when_no_error_line(self):
        why = run_view_why("".join(f"line {n}\n" for n in range(1, 10)))
        self.assertEqual(why, ": line 4 line 5 line 6 line 7 line 8 line 9")

    def test_pairing_link_and_password_hidden(self):
        why = run_view_why("cmux-vnc://pair?secret=1\nerror: vnc://user:hunter2@10.0.0.2 refused\n")
        self.assertNotIn("hunter2", why)
        self.assertNotIn("cmux-vnc://", why)
        self.assertIn("vnc://user:***@", why)

    def test_empty_file_prints_nothing(self):
        self.assertEqual(run_view_why(""), "")


if __name__ == "__main__":
    unittest.main()
