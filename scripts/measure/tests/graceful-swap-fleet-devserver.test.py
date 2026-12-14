#!/usr/bin/env python3
"""graceful-swap-fleet.py's dev server check names why no save can reach a chat page. Compiles dev_server_miss
alone from the source, so the test needs none of the fleet script's imports."""
import ast
import os
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
SOURCE = open(os.path.join(HERE, "..", "graceful-swap-fleet.py"), encoding="utf-8").read()


def alone(name):
    """One of the fleet script's static methods, compiled alone (it uses nothing else)."""
    tree = ast.parse(SOURCE)
    fn = next(n for n in ast.walk(tree) if isinstance(n, ast.FunctionDef) and n.name == name)
    fn.decorator_list = []
    scope = {}
    exec(compile(ast.Module(body=[fn], type_ignores=[]), "graceful-swap-fleet.py", "exec"), scope)
    return scope[name]


def dev_server_miss():
    return alone("dev_server_miss")


class DevServerCheck(unittest.TestCase):
    """server() stops before the films with the reason no save can reach a chat page (step 8c6948cc: 20 films, no
    repaint, no reason)."""

    def test_names_each_miss(self):
        miss = dev_server_miss()
        ok = {"origin": "cmux-agent://pane", "hmr": "connected"}
        self.assertIsNone(miss({"a": 1, "b": 1}, {"a": ok, "b": ok}))
        self.assertIn("chat-b is not on the dev server", miss({"a": 1, "b": 0}, {"a": ok, "b": ok}))
        self.assertIn("no hot-swap client mark", miss({"a": 1, "b": 1}, {"a": ok, "b": {"hmr": None}}))
        self.assertIn("HMR socket is connecting", miss({"a": 1, "b": 1}, {"a": {"hmr": "connecting"}, "b": ok}))


class StartFailure(unittest.TestCase):
    """A dev server that did not start names why, from its log (steps on cmux18-bench, 2026-12-13: a bare
    "the dev server did not start" in the only artifact the cron keeps)."""

    def test_the_cause_carries_the_logs_last_error(self):
        why = alone("start_failure")("$ bun run protocol:codegen\nerror: cargo not found\nerror: script \"dev\" exited with code 1\n")
        self.assertIn('error: script "dev" exited with code 1', why)
        self.assertIn("last error of dev-server.log", why)

    def test_a_log_with_no_error_gives_its_last_line(self):
        why = alone("start_failure")("$ bun run protocol:codegen\n   Compiling cmux-github-refs v0.1.0\n")
        self.assertIn("Compiling cmux-github-refs v0.1.0 (last line of dev-server.log)", why)

    def test_an_empty_or_missing_log_says_so(self):
        self.assertIn("its dev-server.log is empty", alone("start_failure")(""))
        self.assertIn("no dev-server.log at /x", alone("start_failure")("no dev-server.log at /x"))


if __name__ == "__main__":
    unittest.main()
