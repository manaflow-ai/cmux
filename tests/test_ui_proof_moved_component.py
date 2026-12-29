"""A component or Swift view file a PR adds by moving an existing view out of a file it changes is not new visible UI,
and genuinely new visible UI with 3+ diffed gallery captures and a video satisfies completeness automatically.

cmux#81628 (2026-12-12): a Fast Refresh refactor moved the existing `BeforeCommit` class out of `useListFolds.tsx`
into its own `BeforeCommit.tsx`. new_ui counted the added .tsx as new visible UI, so cmux/ui-proof waited on the
author ("say Visible-UI: complete") on a PR that changes nothing a user sees, and the land queue waited on it.

cmux#87480 (2026-12-21): extracted the existing `SidebarNowPlayingScrubber` (`NSView`) out of
`SidebarNowPlayingCardView.swift` into its own `SidebarNowPlayingScrubber.swift`. `new_ui` checked `moved_component`
only for `.tsx` files, so the moved Swift view still triggered "New visible UI (1 files) ships whole ... say
Visible-UI: complete" even after passing its live `mac-flows` look with 3+ captures and a video.
"""

from __future__ import annotations

import pathlib
import sys
import unittest
from types import SimpleNamespace
from unittest import mock

ROOT = pathlib.Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts/ci"))
import proof_record  # noqa: E402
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

SWIFT_MOVED_PATH = "Packages/macOS/CmuxNext/Sources/CmuxNextSidebar/Views/SidebarNowPlayingScrubber.swift"
SWIFT_FRESH_PATH = "Packages/macOS/CmuxNext/Sources/CmuxNextSidebar/Views/BrandNewNowPlayingPopover.swift"
SWIFT_MOVED = ("import AppKit\n"
               "final class SidebarNowPlayingScrubber: NSView {\n"
               "    override func draw(_ dirtyRect: NSRect) {}\n"
               "}\n")
SWIFT_BEFORE = ("import AppKit\n"
                "final class SidebarNowPlayingCardView: NSView {\n"
                "    let scrubber = SidebarNowPlayingScrubber()\n"
                "}\n"
                "final class SidebarNowPlayingScrubber: NSView {\n"
                "    override func draw(_ dirtyRect: NSRect) {}\n"
                "}\n")


def passing_record(suite="mac-flows", captures=4, video=True, diffed=True) -> dict:
    return {
        "kind": proof_record.KIND, "version": 1, "suite": suite, "repo": "o/r", "pr": 87480,
        "head_sha": "a" * 40, "selection": {"flows": []},
        "runs": [{"name": "look", "result": "pass"}],
        "captures": [{"name": f"after/{i}.png", "verdict": "changed" if diffed else "new"} for i in range(captures)],
        "visual": {"screens": captures, "baselined": captures if diffed else 0, "changed": captures if diffed else 0,
                   "video": video, "diffed": diffed},
        "verdict": "pass", "timing": {"push_to_proof_s": 120}, "tool": "t",
    }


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


class MovedSwiftViewTest(unittest.TestCase):
    def test_a_swift_view_moved_out_of_a_changed_file_is_not_new_ui(self):
        # Exact cmux#87480 case: SidebarNowPlayingScrubber extracted from SidebarNowPlayingCardView.swift.
        self.assertEqual(v.new_ui([SWIFT_MOVED_PATH], read=lambda p: SWIFT_MOVED, before=SWIFT_BEFORE), [])

    def test_swiftui_view_modifiers_generics_and_nested_moves_are_recognized(self):
        moved_swiftui = (
            "import SwiftUI\n"
            "@MainActor\n"
            "public struct NowPlayingHeader<Label: View>: Equatable, View {\n"
            "    public var body: some View { EmptyView() }\n"
            "}\n"
            "private struct HeaderMetrics { static let gap: CGFloat = 6 }\n"
            "struct Wrapper<Content>: Equatable where Content: View {}\n"
        )
        before_nested = (
            "struct ParentCard: View {\n"
            "    fileprivate struct NowPlayingHeader<Label: View>: View {\n"
            "        var body: some View { EmptyView() }\n"
            "    }\n"
            "    var body: some View { EmptyView() }\n"
            "}\n"
        )
        self.assertTrue(v.moved_swift_view(moved_swiftui, before_nested))
        self.assertEqual(v.new_ui([SWIFT_MOVED_PATH], read=lambda p: moved_swiftui, before=before_nested), [])

    def test_a_new_swift_view_is_still_new_ui(self):
        fresh = "import AppKit\nfinal class BrandNewNowPlayingPopover: NSView {}\n"
        self.assertFalse(v.moved_swift_view(fresh, SWIFT_BEFORE))
        self.assertEqual(v.new_ui([SWIFT_FRESH_PATH], read=lambda p: fresh, before=SWIFT_BEFORE), [SWIFT_FRESH_PATH])

    def test_a_new_swift_view_beside_a_moved_one_is_new_ui(self):
        mixed = SWIFT_MOVED + "final class FreshOverlayView: NSView {}\n"
        self.assertFalse(v.moved_swift_view(mixed, SWIFT_BEFORE))
        self.assertEqual(v.new_ui([SWIFT_MOVED_PATH], read=lambda p: mixed, before=SWIFT_BEFORE), [SWIFT_MOVED_PATH])

    def test_a_new_view_extension_beside_a_moved_view_is_new_ui(self):
        mixed = SWIFT_MOVED + "struct FreshSection {}\nextension FreshSection: View { var body: some View { EmptyView() } }\n"
        self.assertFalse(v.moved_swift_view(mixed, SWIFT_BEFORE))
        self.assertEqual(v.new_ui([SWIFT_MOVED_PATH], read=lambda p: mixed, before=SWIFT_BEFORE), [SWIFT_MOVED_PATH])

    def test_comment_or_prefix_collision_in_before_does_not_count_as_moved(self):
        before = "// final class SidebarNowPlayingScrubber: NSView\nfinal class SidebarNowPlayingScrubberV2: NSView {}\n"
        self.assertFalse(v.moved_swift_view(SWIFT_MOVED, before))
        self.assertEqual(v.new_ui([SWIFT_MOVED_PATH], read=lambda p: SWIFT_MOVED, before=before), [SWIFT_MOVED_PATH])

    def test_unread_or_no_base_text_fails_closed(self):
        def gone(_p):
            raise OSError("unread")
        self.assertEqual(v.new_ui([SWIFT_MOVED_PATH], read=gone, before=SWIFT_BEFORE), [SWIFT_MOVED_PATH])
        self.assertEqual(v.new_ui([SWIFT_MOVED_PATH], read=lambda p: SWIFT_MOVED, before=""), [SWIFT_MOVED_PATH])

    def test_base_source_reads_changed_swift_and_web_files_only_when_needed(self):
        changed = [
            SWIFT_MOVED_PATH,
            "Packages/macOS/CmuxNext/Sources/CmuxNextSidebar/Views/SidebarNowPlayingCardView.swift",
            "Packages/macOS/CmuxNext/Tests/SidebarNowPlayingTests.swift",
            "webviews/src/chat/useListFolds.tsx",
        ]
        seen = []

        def fake_run(cmd, **_kw):
            seen.append(cmd[-1])
            return SimpleNamespace(stdout=f"// {cmd[-1]}\n")

        with mock.patch.object(v, "changed_files", return_value=changed),                 mock.patch.object(v, "run_bounded", side_effect=fake_run):
            out_swift = v.base_source([SWIFT_MOVED_PATH])
            self.assertEqual(seen, ["HEAD^1:Packages/macOS/CmuxNext/Sources/CmuxNextSidebar/Views/SidebarNowPlayingCardView.swift"])
            self.assertIn("SidebarNowPlayingCardView.swift", out_swift)

            seen.clear()
            out_web = v.base_source([PATH])
            self.assertEqual(seen, ["HEAD^1:webviews/src/chat/useListFolds.tsx"])
            self.assertIn("useListFolds.tsx", out_web)

            seen.clear()
            self.assertEqual(v.base_source([]), "")
            self.assertEqual(seen, [])


class AutoVisibleUiCompleteTest(unittest.TestCase):
    def test_new_visible_ui_passes_automatically_with_3_plus_captures_and_video(self):
        recs = {"mac-flows": passing_record(captures=3, video=True)}
        state, desc = v.verdict("app", "", recs, [SWIFT_FRESH_PATH], 87480)
        self.assertEqual(state, "success", desc)
        self.assertIn("mac-flows at this head", desc)

    def test_visible_ui_complete_remains_accepted_for_backwards_compatibility(self):
        recs = {"mac-flows": passing_record(captures=4, video=True)}
        self.assertEqual(v.verdict("app", "Visible-UI: complete", recs, [SWIFT_FRESH_PATH], 87480)[0], "success")

    def test_thin_look_still_holds_new_visible_ui_until_3_plus_captures_or_visible_ui_none(self):
        thin = {"mac-flows": passing_record(captures=2, video=True)}
        for body in ("", "Visible-UI: complete"):
            state, desc = v.verdict("app", body, thin, [SWIFT_FRESH_PATH], 87480)
            self.assertEqual(state, "pending", (body, desc))
            self.assertIn(f"{v.MIN_GALLERY}+ gallery captures", desc)
        self.assertEqual(v.verdict("app", "Visible-UI: none (helper view)", thin, [SWIFT_FRESH_PATH], 87480)[0],
                         "success")

    def test_missing_video_still_fails_even_with_3_plus_captures(self):
        no_vid = {"mac-flows": passing_record(captures=4, video=False)}
        for body in ("", "Visible-UI: complete"):
            state, desc = v.verdict("app", body, no_vid, [SWIFT_FRESH_PATH], 87480)
            self.assertEqual(state, "failure", (body, desc))
            self.assertTrue(desc.startswith(v.NO_VIDEO), desc)
        body_vid = "https://github.com/user-attachments/assets/0f8c2b1e-1111-4a2b-9c3d-123456789abc"
        self.assertEqual(v.verdict("app", body_vid, no_vid, [SWIFT_FRESH_PATH], 87480)[0], "success")


if __name__ == "__main__":
    unittest.main()
