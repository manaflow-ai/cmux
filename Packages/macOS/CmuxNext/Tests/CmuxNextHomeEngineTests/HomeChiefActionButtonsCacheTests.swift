import AppKit
@testable import CmuxNextHomeEngine
import Testing

@MainActor
@Suite struct HomeChiefActionButtonsCacheTests {
    @Test func actionButtonSkipsUnchangedTitleRebuildAndUsesImmutableParagraphStyle() {
        _ = NSApplication.shared
        let button = HomeChiefActionButton(title: "Connect", primary: true)
        var builds = 0
        var seenStyle: NSParagraphStyle?
        button.makeAttributedTitle = { text, font, ink, style in
            builds += 1
            seenStyle = style
            return NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: ink, .paragraphStyle: style])
        }

        // First applyTheme after hook sees the same key as init and skips rebuilding.
        button.applyTheme()
        #expect(builds == 0)

        // Setting the identical title is a no-op.
        button.title = "Connect"
        #expect(builds == 0)

        // Changing title invalidates once and supplies an immutable NSParagraphStyle.
        button.title = "Disconnect"
        #expect(builds == 1)
        #expect(seenStyle != nil)
        #expect(!(seenStyle is NSMutableParagraphStyle))

        // Repeat theme pass with identical resolved ink/font/text skips rebuilding.
        button.applyTheme()
        #expect(builds == 1)

        // Disabling changes resolved ink and invalidates once; redundant disable is a no-op.
        button.isEnabled = false
        #expect(builds == 2)
        button.isEnabled = false
        #expect(builds == 2)
    }

    @Test func quietActionButtonSkipsUnchangedRebuildAndInvalidatesOnDestructiveChange() {
        _ = NSApplication.shared
        let button = HomeChiefQuietActionButton(title: "Pause")
        var builds = 0
        button.makeAttributedTitle = { text, font, ink, style in
            builds += 1
            return NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: ink, .paragraphStyle: style])
        }

        button.applyTheme()
        button.actionTitle = "Pause"
        #expect(builds == 0)

        button.isDestructive = true
        #expect(builds == 1)
        button.applyTheme()
        #expect(builds == 1)

        button.actionTitle = "Delete"
        #expect(builds == 2)
    }
}
