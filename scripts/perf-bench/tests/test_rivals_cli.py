#!/usr/bin/env python3
"""rivals.py's terminal-program rival (claude-code, the Claude Code CLI) with no Mac: it is a CLI app, an executable
file is accepted where an app needs a bundle, its round is warm launches with the last one soaked (no copy, purge,
signature or quarantine rows), the soak records the summed RSS of every process (soak-rss-end, for every app), and the
report and results.json carry the claude-code column.
Run: python3 -I scripts/perf-bench/tests/test_rivals_cli.py"""
import contextlib, io, json, os, sys, tempfile, types, unittest

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, ".."))
import rivals  # noqa: E402  (imports procs lazily, so this runs on Linux)

MACHINE = {"chip": "Apple M4", "model": "Mac16,10", "cores": 10, "ram_gb": 16, "macos": "26.1", "build": "x",
           "host": "test"}


class FakeRun(rivals.Run):
    def __init__(self, warm):
        self.args = types.SimpleNamespace(warm=warm)
        self.rows = []
        self.calls = []

    def record(self, app, round_no, row, value, **extra):
        self.rows.append((app, round_no, row, value))

    def launch(self, app, round_no, kind, profile, urls=None):
        self.calls.append(("launch", kind))
        return True

    def soak(self, app, round_no, prefix="soak"):
        self.calls.append(("soak", prefix))


class FakeApp:
    def __init__(self, path):
        self.name, self.bundle, self.quits = "claude-code", path, 0

    def quit(self):
        self.quits += 1


class Cli(unittest.TestCase):
    def test_claude_code_is_a_cli_rival(self):
        self.assertIn("claude-code", rivals.CLI)
        self.assertEqual(rivals.LABELS["claude-code"], "Claude Code (CLI)")
        self.assertLess(rivals.ORDER.index("chatgpt"), rivals.ORDER.index("claude-code"))
        self.assertEqual(rivals.UNITS["soak-rss-end"], "MB")

    def test_session_is_warm_launches_then_one_soak(self):
        run = FakeRun(warm=2)
        tmp = tempfile.mkdtemp()
        binary = os.path.join(tmp, "claude")
        with open(binary, "wb") as handle:
            handle.write(b"\0" * 2048)
        app = FakeApp(binary)
        with contextlib.redirect_stderr(io.StringIO()):
            run.session_cli(app, 1, os.path.join(tmp, "profile"))
        self.assertEqual(run.calls, [("launch", "warm"), ("launch", "warm"), ("soak", "soak")])
        self.assertEqual([row for _a, _r, row, _v in run.rows], ["bundle-size"])
        self.assertGreaterEqual(app.quits, 2)
        run.rows.clear()
        run.session_cli(app, 2, os.path.join(tmp, "profile"))
        self.assertEqual(run.rows, [])  # size once, on round 1

    def test_report_has_claude_code_rss_column(self):
        out = tempfile.mkdtemp()
        samples = []
        for app, rss, mem, procs_n, cpu in (("claude", 410.0, 133.0, 9, 0.4), ("claude-code", 180.0, 95.0, 1, 0.1)):
            for row, value in (("soak-rss-end", rss), ("soak-memory-end", mem), ("soak-processes", procs_n),
                               ("soak-cpu", cpu)):
                samples.append({"browser": app, "round": 1, "row": row, "value": value})
        with open(os.path.join(out, "samples.jsonl"), "w") as handle:
            handle.write("".join(json.dumps(s) + "\n" for s in samples))
        with open(os.path.join(out, "meta.json"), "w") as handle:
            json.dump({"machine": MACHINE, "args": {"rounds": 1, "warm": 1, "after": 20, "soak": 60, "sample": 10},
                       "apps": {a: {"name": rivals.LABELS[a]} for a in ("claude", "claude-code")}}, handle)
        json_path = os.path.join(out, "results.json")
        with contextlib.redirect_stdout(io.StringIO()) as buf:
            rivals.report(out, None, json_path)
        self.assertIn("Claude Code (CLI)", buf.getvalue())
        self.assertIn("resident set at end", buf.getvalue())
        rows = json.load(open(json_path))["rows"]
        self.assertEqual(rows["soak-rss-end"]["claude-code"]["median"], 180.0)
        self.assertEqual(rows["soak-processes"]["claude-code"]["median"], 1)


if __name__ == "__main__":
    unittest.main()
