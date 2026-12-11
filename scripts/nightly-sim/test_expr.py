#!/usr/bin/env python3
"""GitHub expression rules nightly-sim depends on; each case is one GitHub documents or one the nightly relies on."""
from __future__ import annotations

import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import expr  # noqa: E402

CTX = {
    "github": {"event_name": "push", "ref": "refs/heads/nightly-next", "run_attempt": "1", "run_id": "42"},
    "inputs": {},
    "vars": {"NIGHTLY_NEXT_SLOTS": "3"},
    "needs": {
        "decide": {"result": "success", "outputs": {"should_build": "true", "one_job": "true"}},
        "pick": {"result": "skipped", "outputs": {}},
        "a": {"result": "failure", "outputs": {}},
    },
}


def ev(status_ok=True):
    return expr.Evaluator(CTX, {"success": lambda: status_ok, "failure": lambda: not status_ok,
                                "cancelled": lambda: False})


class Expressions(unittest.TestCase):
    def test_missing_input_equals_empty_string(self):
        # On a push there are no inputs: null == '' is true (both coerce to 0).
        self.assertTrue(ev().eval("inputs.nightly_next_loop_retry == ''"))
        self.assertFalse(ev().eval("inputs.nightly_next_loop_retry != ''"))

    def test_or_returns_operand(self):
        self.assertEqual(ev().eval("inputs.x || 'off'"), "off")
        self.assertEqual(ev().eval("vars.NIGHTLY_NEXT_SLOTS == '3' && 'yes' || 'no'"), "yes")

    def test_string_compare_case_insensitive(self):
        self.assertTrue(ev().eval("'ABC' == 'abc'"))

    def test_number_string_coercion(self):
        self.assertTrue(ev().eval("github.run_attempt == 1"))
        self.assertFalse(ev().eval("'true' == 1"))

    def test_star_filter_and_contains(self):
        self.assertTrue(ev().eval("contains(needs.*.result, 'failure')"))
        self.assertFalse(ev().eval("contains(needs.*.result, 'cancelled')"))

    def test_format_and_fromjson(self):
        self.assertEqual(ev().eval("format('a-{0}-{1}', github.run_id, 'x')"), "a-42-x")
        self.assertEqual(ev().eval("fromJSON('[\"x\",\"y\"]')[1]"), "y")
        self.assertEqual(ev().eval("format('{{{0}}}', 1)"), "{1}")

    def test_implicit_success(self):
        self.assertFalse(expr.check_condition("needs.decide.outputs.should_build == 'true'", ev(False)))
        self.assertTrue(expr.check_condition("always() && needs.decide.outputs.should_build == 'true'", ev(False)))
        self.assertTrue(expr.check_condition("${{ !cancelled() && needs.pick.result == 'skipped' }}", ev(False)))

    def test_render_joins_pieces(self):
        self.assertEqual(expr.render("g-${{ github.run_id }}-${{ inputs.x || 'full' }}", ev()), "g-42-full")
        self.assertIs(expr.render("${{ github.run_attempt == '1' }}", ev()), True)

    def test_quote_with_braces(self):
        self.assertEqual(expr.render("${{ format('}}{0}', 'x') }}", ev()), "}x")


if __name__ == "__main__":
    unittest.main()
