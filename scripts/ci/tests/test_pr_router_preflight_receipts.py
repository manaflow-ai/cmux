#!/usr/bin/env python3
"""Ordinary routing and web preflight share one exact-head receipt search."""
import sys
import unittest
from pathlib import Path
from unittest.mock import Mock

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import pr_router as router  # noqa: E402

PREFLIGHT = router.PREFLIGHT_CALLEE
OTHER = "other.yml"
CALLEES = {PREFLIGHT: {}, OTHER: {}}
EVENT = {}
TIER = ("full", "test")
WEB = (True, "web needed")


class SharedReceiptSearch(unittest.TestCase):
    def test_preflight_and_ordinary_candidates_share_one_lookup(self):
        carry = Mock(return_value={OTHER, PREFLIGHT})
        kept, web = router.same_head_routes(EVENT, TIER, CALLEES, {OTHER}, WEB, carry)
        self.assertEqual(kept, {OTHER})
        self.assertFalse(web[0])
        carry.assert_called_once_with(EVENT, TIER, CALLEES, candidates={OTHER, PREFLIGHT})

    def test_no_proof_does_not_trigger_another_lookup(self):
        carry = Mock(return_value=set())
        kept, web = router.same_head_routes(EVENT, TIER, CALLEES, {OTHER}, WEB, carry)
        self.assertEqual((kept, web), (set(), WEB))
        carry.assert_called_once_with(EVENT, TIER, CALLEES, candidates={OTHER, PREFLIGHT})

    def test_unaffected_web_does_not_expand_candidates(self):
        carry = Mock(return_value={OTHER})
        web = (False, "unaffected")
        self.assertEqual(router.same_head_routes(EVENT, TIER, CALLEES, {OTHER}, web, carry),
                         ({OTHER}, web))
        carry.assert_called_once_with(EVENT, TIER, CALLEES, candidates={OTHER})

    def test_tier_none_only_asks_for_preflight(self):
        carry = Mock(return_value={PREFLIGHT})
        kept, web = router.same_head_routes(EVENT, ("none", "idle"), CALLEES, set(), WEB, carry)
        self.assertEqual(kept, set())
        self.assertFalse(web[0])
        carry.assert_called_once_with(EVENT, ("pr", "the compile preflight runs at every tier"),
                                      CALLEES, candidates={PREFLIGHT})

    def test_optional_lookup_failure_preserves_ordinary_proofs(self):
        carry = Mock(side_effect=[OSError("preflight lookup"), {OTHER}])
        self.assertEqual(router.same_head_routes(EVENT, TIER, CALLEES, {OTHER}, WEB, carry),
                         ({OTHER}, WEB))
        self.assertEqual(carry.call_count, 2)
        carry.assert_called_with(EVENT, TIER, CALLEES, candidates={OTHER})
        carry = Mock(side_effect=OSError("lookup"))
        self.assertEqual(router.same_head_routes(EVENT, ("none", "idle"), CALLEES, set(), WEB, carry),
                         (set(), WEB))
        carry.assert_called_once()
        with self.assertRaises(OSError):
            router.same_head_routes(EVENT, TIER, CALLEES, {OTHER}, (False, "unaffected"), carry)

    def test_no_candidates_and_no_web_needs_no_lookup(self):
        carry = Mock()
        web = (False, "unaffected")
        self.assertEqual(router.same_head_routes(EVENT, TIER, CALLEES, set(), web, carry),
                         (set(), web))
        carry.assert_not_called()


if __name__ == "__main__":
    unittest.main()
