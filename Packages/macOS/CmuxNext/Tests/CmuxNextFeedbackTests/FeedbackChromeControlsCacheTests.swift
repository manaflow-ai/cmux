import AppKit
@testable import CmuxNextFeedback
import Testing

@MainActor
@Suite struct FeedbackChromeControlsCacheTests {
    @Test func attachButtonSkipsTitleRebuildOnHighlightAndInvalidatesOnEnableToggle() {
        _ = NSApplication.shared
        let button = FeedbackAttachButton(title: "Attach files")
        var builds = 0
        button.makeAttributedTitle = { text, font, color in
            builds += 1
            return NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: color])
        }

        // Highlight changes only background fill, never the attributed title.
        button.isHighlighted = true
        button.isHighlighted = false
        button.applyColors()
        #expect(builds == 0)

        // Disabling changes text ink and invalidates once; repeat disable is a no-op.
        button.isEnabled = false
        #expect(builds == 1)
        button.isEnabled = false
        #expect(builds == 1)
        button.isEnabled = true
        #expect(builds == 2)
    }

    @Test func foundersButtonSkipsRedundantEmailAndCopiedWrites() {
        _ = NSApplication.shared
        let button = FeedbackFoundersButton(email: "founders@cmux.com")
        var builds = 0
        button.makeAttributedTitle = { text, font, color in
            builds += 1
            return NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: color])
        }

        button.email = "founders@cmux.com"
        button.showsCopied = false
        button.applyColors()
        #expect(builds == 0)

        button.showsCopied = true
        #expect(builds == 1)
        button.showsCopied = true
        #expect(builds == 1)
    }
}
