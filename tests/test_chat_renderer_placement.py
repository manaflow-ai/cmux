#!/usr/bin/env python3
import importlib.util
from pathlib import Path
import unittest

SCRIPT = Path(__file__).resolve().parents[1] / "scripts/measure/chat-renderer-placement.py"
SPEC = importlib.util.spec_from_file_location("chat_renderer_placement", SCRIPT)
PROBE = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(PROBE)


def page(browser, tab, *clients):
    return {"browser": browser, "owner": {"tab": tab} if tab else None, "renderer_clients": clients}


def helper(client, pid):
    return {"client": client, "pid": pid}


class PlacementTests(unittest.TestCase):
    def placement(self, pages, helpers, **tabs):
        return PROBE.placement({"pages": pages, "helpers": helpers}, {"long": "L", "short": "S", **tabs})

    def test_both_need_their_own_page_process(self):
        result = self.placement([page(1, "L", 10), page(2, "S", 20)], [helper(10, 100), helper(20, 200)])
        self.assertTrue(result["pair_exclusive"])
        self.assertEqual(result["tabs"]["short"]["pid"], 200)

    def test_other_page_in_same_pid_counts_even_if_owner_is_missing(self):
        pages = [page(1, "L", 10), page(2, "S", 20), page(3, None, 10)]
        result = self.placement(pages, [helper(10, 100), helper(20, 200)])
        self.assertFalse(result["pair_exclusive"])
        self.assertEqual(result["tabs"]["long"]["state"], "cohosted")
        self.assertEqual(result["tabs"]["long"]["other_browsers"], [3])

    def test_distinct_client_ids_dont_prove_distinct_pids(self):
        result = self.placement([page(1, "L", 10), page(2, "S", 20)], [helper(10, 100), helper(20, 100)])
        self.assertFalse(result["pair_exclusive"])

    def test_missing_and_ambiguous_attribution_report_different_states(self):
        result = self.placement([page(1, "L", 10)], [helper(10, 100), helper(10, 101)], peer1="P")
        self.assertFalse(result["pair_exclusive"])
        self.assertEqual(result["tabs"]["short"]["state"], "unloaded")
        self.assertEqual(result["tabs"]["peer1"]["state"], "unloaded")
        self.assertEqual(result["tabs"]["long"]["state"], "unattributed")

    def test_nonpositive_pid_and_multiple_clients_are_not_proof(self):
        result = self.placement([page(1, "L", 10), page(2, "S", 20, 21)], [helper(10, -1), helper(20, 200)])
        self.assertFalse(result["pair_exclusive"])
        self.assertEqual(result["tabs"]["long"]["state"], "unattributed")
        self.assertEqual(result["tabs"]["short"]["state"], "unattributed")

    def test_unattributed_third_page_makes_pair_isolation_unproven(self):
        result = self.placement([page(1, "L", 10), page(2, "S", 20), page(3, None)],
                                [helper(10, 100), helper(20, 200)])
        self.assertFalse(result["pair_exclusive"])
        self.assertEqual(result["unattributed_browsers"], [3])
        self.assertEqual(result["tabs"]["short"]["state"], "unproven")


if __name__ == "__main__":
    unittest.main()
