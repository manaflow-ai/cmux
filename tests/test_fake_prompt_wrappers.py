import ast
import json
import unittest
from pathlib import Path


ROOT = Path(__file__).parents[1]


def load_unwrapper(path):
    tree = ast.parse(path.read_text())
    wanted = [node for node in tree.body if isinstance(node, (ast.FunctionDef, ast.AsyncFunctionDef))
              and node.name in {"product_wrapper_markers", "unwrap_product_wrappers"}]
    namespace = {"os": __import__("os"), "json": json, "__file__": str(path)}
    exec(compile(ast.Module(body=wanted, type_ignores=[]), str(path), "exec"), namespace)
    return namespace["unwrap_product_wrappers"]


class FakePromptWrappers(unittest.TestCase):
    def test_ticking_prompt_inside_inbox_envelope_matches_bare_command(self):
        envelope = "[inbox digest] 1 message\n\n[cmux agent message] from render (acp:render)\n---\nticking:2:1\n--- end of message m ---"
        for name in ("fake_agent.py", "fake_claude.py"):
            unwrap = load_unwrapper(ROOT / "cmux-tui/crates/acpmux/tests" / name)
            self.assertEqual(unwrap("ticking:2:1"), "ticking:2:1")
            self.assertEqual(unwrap(envelope), "ticking:2:1")


if __name__ == "__main__":
    unittest.main()
