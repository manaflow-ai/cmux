import argparse
import contextlib
import importlib.util
import io
import tempfile
import unittest
from pathlib import Path
from unittest import mock

SCRIPT = Path(__file__).resolve().parent.parent / "scripts" / "review-history.py"
_spec = importlib.util.spec_from_file_location("review_history", SCRIPT)
assert _spec and _spec.loader
review_history = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(review_history)


def page(remaining, cost):
    return {
        "rateLimit": {"cost": cost, "remaining": remaining, "resetAt": "2026-01-01T00:00:00Z"},
        "search": {"issueCount": 0, "pageInfo": {"hasNextPage": False, "endCursor": None}, "nodes": []},
    }


class CollectFloorGuard(unittest.TestCase):
    def run_collect(self, remaining, cost, floor):
        calls = []

        def fake_graphql(query, variables):
            if "search(" not in query:  # the rateLimit-only preflight, not a search page
                return {"rateLimit": {"cost": cost, "remaining": remaining, "resetAt": "2026-01-01T00:00:00Z"}}
            calls.append(variables)
            return page(remaining, cost)

        with tempfile.TemporaryDirectory() as directory:
            cache = Path(directory) / "cache.jsonl"
            args = argparse.Namespace(
                repo="manaflow-ai/cmux", since="2026-08-01", until="2026-08-02", window_days=2,
                cache=str(cache), page=20, max_pages=5, floor=floor, restart=False, command="collect",
            )
            err = io.StringIO()
            with mock.patch.object(review_history, "graphql", fake_graphql), contextlib.redirect_stderr(err):
                code = review_history.collect(args)
            return code, calls, err.getvalue()

    def test_no_search_page_is_spent_when_the_quota_is_already_below_the_floor(self):
        # Issue #40391: remaining 6 - cost 5 < floor 10, so the first page must not be sent.
        code, calls, err = self.run_collect(remaining=6, cost=5, floor=10)
        self.assertEqual(code, 0)
        self.assertEqual(calls, [], "a search page was sent although the floor was already reached")
        self.assertIn("stopping: GraphQL quota near the floor", err)

    def test_preflight_cost_does_not_predict_a_search_page(self):
        # The 1-point preflight leaves 6 - 1 >= floor 5, but a search page costs 5 and would leave 1.
        quota = {"remaining": 7}  # the preflight reports 6 left

        def fake_graphql(query, variables):
            cost = 5 if "search(" in query else 1
            quota["remaining"] -= cost
            rate = {"cost": cost, "remaining": quota["remaining"], "resetAt": "2026-01-01T00:00:00Z"}
            return {**page(quota["remaining"], cost), "rateLimit": rate} if cost == 5 else {"rateLimit": rate}

        with tempfile.TemporaryDirectory() as directory:
            args = argparse.Namespace(
                repo="manaflow-ai/cmux", since="2026-08-01", until="2026-08-02", window_days=2,
                cache=str(Path(directory) / "cache.jsonl"), page=20, max_pages=5, floor=5, restart=False, command="collect",
            )
            with mock.patch.object(review_history, "graphql", fake_graphql), contextlib.redirect_stderr(io.StringIO()):
                review_history.collect(args)
        self.assertGreaterEqual(quota["remaining"], 5, "a search page took the quota below the floor")

    def test_a_finished_sweep_reports_done_even_near_the_floor(self):
        # The saved cursor is past --until, so no search page is needed and the quota does not matter.
        calls = []

        def fake_graphql(query, variables):
            calls.append(query)
            return {"rateLimit": {"cost": 1, "remaining": 6, "resetAt": "2026-01-01T00:00:00Z"}}

        with tempfile.TemporaryDirectory() as directory:
            cache = Path(directory) / "cache.jsonl"
            cursor = Path(directory) / "cache.jsonl.cursor"
            cursor.write_text("2026-08-03")
            args = argparse.Namespace(
                repo="manaflow-ai/cmux", since="2026-08-01", until="2026-08-02", window_days=2,
                cache=str(cache), page=20, max_pages=5, floor=10, restart=False, command="collect",
            )
            err = io.StringIO()
            with mock.patch.object(review_history, "graphql", fake_graphql), contextlib.redirect_stderr(err):
                review_history.collect(args)
            self.assertIn("done: every window read", err.getvalue())
            self.assertFalse(cursor.exists(), "the cursor of a finished sweep was kept")
        self.assertFalse([q for q in calls if "search(" in q])

    def test_a_quota_blocked_restart_keeps_the_cache_and_cursor(self):
        def fake_graphql(query, variables):
            self.assertNotIn("search(", query, "a search page was sent below the floor")
            return {"rateLimit": {"cost": 1, "remaining": 6, "resetAt": "2026-01-01T00:00:00Z"}}

        with tempfile.TemporaryDirectory() as directory:
            cache = Path(directory) / "cache.jsonl"
            cursor = Path(directory) / "cache.jsonl.cursor"
            cache.write_text('{"number": 1}\n')
            cursor.write_text("2026-08-02 abc")
            args = argparse.Namespace(
                repo="manaflow-ai/cmux", since="2026-08-01", until="2026-08-05", window_days=2,
                cache=str(cache), page=20, max_pages=5, floor=10, restart=True, command="collect",
            )
            with mock.patch.object(review_history, "graphql", fake_graphql), contextlib.redirect_stderr(io.StringIO()):
                review_history.collect(args)
            self.assertEqual(cache.read_text(), '{"number": 1}\n', "a quota-blocked restart emptied the cache")
            self.assertEqual(cursor.read_text(), "2026-08-02 abc")

    def test_the_guard_allows_pages_and_later_checks_use_the_real_page_cost(self):
        # Preflight 32 - estimate 21 >= floor 10 allows page 1; page 1 leaves 27 at cost 5, so 27 - 5 allows page 2.
        pr = {"number": 7, "title": "t", "mergedAt": "2026-08-01T00:00:00Z", "author": {"login": "a"},
              "commits": {"nodes": []}, "reviewThreads": {"nodes": []}}
        responses = [(27, True, "c1"), (22, False, None)]
        calls = []

        def fake_graphql(query, variables):
            if "search(" not in query:
                return {"rateLimit": {"cost": 1, "remaining": 32, "resetAt": "2026-01-01T00:00:00Z"}}
            calls.append(variables)
            remaining, more, end = responses[len(calls) - 1]
            data = page(remaining, 5)
            data["search"] = {"issueCount": 2, "pageInfo": {"hasNextPage": more, "endCursor": end}, "nodes": [pr]}
            return data

        with tempfile.TemporaryDirectory() as directory:
            cache = Path(directory) / "cache.jsonl"
            args = argparse.Namespace(
                repo="manaflow-ai/cmux", since="2026-08-01", until="2026-08-02", window_days=2,
                cache=str(cache), page=20, max_pages=2, floor=10, restart=False, command="collect",
            )
            with mock.patch.object(review_history, "graphql", fake_graphql), contextlib.redirect_stderr(io.StringIO()):
                review_history.collect(args)
            self.assertEqual([c["after"] for c in calls], [None, "c1"])
            self.assertEqual(len(cache.read_text().splitlines()), 2)
            self.assertEqual(Path(directory, "cache.jsonl.cursor").read_text(), "2026-08-03")


if __name__ == "__main__":
    unittest.main()
