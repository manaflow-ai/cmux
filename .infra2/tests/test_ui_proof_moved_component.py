"""A component file a PR adds by moving an existing component out of a file it changes is not new visible UI.

cmux#81628 (2026-12-12): a Fast Refresh refactor moved the existing `BeforeCommit` class out of `useListFolds.tsx`
into its own `BeforeCommit.tsx`. new_ui counted the added .tsx as new visible UI, so cmux/ui-proof waited on the
author ("say Visible-UI: complete") on a PR that changes nothing a user sees, and the land queue waited on it.
"""

from __future__ import annotations

import pathlib
import sys
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts/ci"))
import ui_proof_verdict as v  # noqa: E402

MOVED = ("import { Component } from \"react\";\n"
         "export class BeforeCommit<View> extends Component<{ view: View }> {\n"
         "  override render() {\n    return null;\n  }\n}\n")
BEFORE = ("import { Component, useRef } from \"react\";\n"
          "export function useListFolds() {\n  return useRef(0);\n}\n"
          "export class BeforeCommit<View> extends Component<{ view: View }> {\n"
          "  render() {\n    return null;\n  }\n}\n")
PATH = "webviews/src/agent-session/acpmux/list/BeforeCommit.tsx"
FRESH = "webviews/src/agent-session/acpmux/list/FreshCard.tsx"


class MovedComponentTest(unittest.TestCase):
    def test_a_component_moved_out_of_a_changed_file_is_not_new_ui(self):
        self.assertEqual(v.new_ui([PATH], read=lambda p: MOVED, before=BEFORE), [])

    def test_a_new_component_is_still_new_ui(self):
        text = "export function FreshCard() {\n  return <div className=\"card\" />;\n}\n"
        self.assertEqual(v.new_ui([FRESH], read=lambda p: text, before=BEFORE), [FRESH])

    def test_a_new_export_beside_a_moved_one_is_new_ui(self):
        text = MOVED + "export function FreshCard() {\n  return <div />;\n}\n"
        self.assertEqual(v.new_ui([PATH], read=lambda p: text, before=BEFORE), [PATH])

    def test_an_unread_or_exportless_file_counts(self):
        def gone(_p):
            raise OSError("unread")
        self.assertEqual(v.new_ui([PATH], read=gone, before=BEFORE), [PATH])
        self.assertEqual(v.new_ui([PATH], read=lambda p: "const x = 1;\n", before=BEFORE), [PATH])

    def test_with_no_base_text_it_counts(self):
        self.assertEqual(v.new_ui([PATH], read=lambda p: MOVED, before=""), [PATH])


if __name__ == "__main__":
    unittest.main()
