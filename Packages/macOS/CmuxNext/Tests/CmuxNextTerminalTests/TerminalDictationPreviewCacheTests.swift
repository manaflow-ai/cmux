import AppKit
@testable import CmuxNextTerminal
import Testing

@MainActor
@Suite
struct TerminalDictationPreviewCacheTests {
    @Test func showAndHideSkipRedundantUpdates() {
        let preview = TerminalDictationPreview()

        preview.hide()
        #expect(preview.isHidden)
        #expect(preview.textApplyCount == 0)

        preview.show(volatileText: "git status")
        #expect(!preview.isHidden)
        #expect(preview.textApplyCount == 1)

        preview.show(volatileText: "git status")
        preview.show(volatileText: "git status")
        #expect(preview.textApplyCount == 1)

        preview.show(volatileText: "git status --short")
        #expect(preview.textApplyCount == 2)

        preview.hide()
        #expect(preview.isHidden)
        preview.show(volatileText: "git status --short")
        #expect(preview.textApplyCount == 3)
    }
}
