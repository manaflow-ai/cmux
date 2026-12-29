import AppKit
@testable import CmuxNextBrowser
import Testing

@MainActor @Suite struct SidePanelHeaderViewFastPathTests {
    @Test func cachesAppliedStateAndPaintStateAndRestoresLayerDrift() throws {
        let header = SidePanelHeaderView(frame: NSRect(x: 0, y: 0, width: 320, height: 36))
        let initialPaint = try #require(header.appliedPaintState)
        #expect(header.layer?.backgroundColor == initialPaint.backgroundColor)

        // External layer drift is repaired on effective appearance refresh.
        header.layer?.backgroundColor = nil
        header.viewDidChangeEffectiveAppearance()
        #expect(header.layer?.backgroundColor == initialPaint.backgroundColor)

        let state1 = try #require(CEFSidePanelState(json: """
        {"open":true,"title":"Bookmarks","pin_visible":true,"pinned":false,"open_in_new_tab":true,"more_info":false,"header":{"x":0,"y":0,"width":320,"height":36}}
        """))
        header.apply(state1)
        #expect(header.appliedState == state1)
        #expect(header.accessibilityLabel() == "Bookmarks")

        // Repeat apply with identical state stays stable.
        header.apply(state1)
        #expect(header.appliedState == state1)

        // Toggling pin updates appliedState without changing title.
        var state2 = state1
        state2.isPinned = true
        header.apply(state2)
        #expect(header.appliedState == state2)
    }
}
