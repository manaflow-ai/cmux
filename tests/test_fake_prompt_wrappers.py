import ast
import unittest
from pathlib import Path


FAKES = Path(__file__).parents[1] / "cmux-tui/crates/acpmux/tests"


def load_unwrapper(path):
    tree = ast.parse(path.read_text())
    wanted = [node for node in tree.body if isinstance(node, (ast.FunctionDef, ast.AsyncFunctionDef))
              and node.name == "unwrap_product_wrappers"
              or isinstance(node, ast.Assign) and getattr(node.targets[0], "id", None) == "PROMPT_WRAPPERS"]
    namespace = {}
    exec(compile(ast.Module(body=wanted, type_ignores=[]), str(path), "exec"), namespace)
    return namespace


class FakePromptWrappers(unittest.TestCase):
    def test_ticking_prompt_inside_inbox_envelope_matches_bare_command(self):
        envelope = "[inbox digest] 1 message\n\n[cmux agent message] from render (acp:render)\n---\nticking:2:1\n--- end of message m ---"
        for name in ("fake_agent.py", "fake_claude.py"):
            unwrap = load_unwrapper(FAKES / name)["unwrap_product_wrappers"]
            self.assertEqual(unwrap("ticking:2:1"), "ticking:2:1")
            self.assertEqual(unwrap(envelope), "ticking:2:1")

    def test_the_fakes_know_the_same_envelopes(self):
        agent, claude = (load_unwrapper(FAKES / name)["PROMPT_WRAPPERS"]
                         for name in ("fake_agent.py", "fake_claude.py"))
        self.assertEqual(agent, claude)


if __name__ == "__main__":
    unittest.main()
