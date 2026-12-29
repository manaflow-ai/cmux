import AppKit
@testable import CmuxNextDesign
import Testing

@MainActor @Suite struct ButtonCellTitleCacheTests {
    @Test func themedPopUpButtonCellReusesInkedTitleUntilTitleOrInkChanges() {
        let cell = ThemedPopUpButtonCell(textCell: "System", pullsDown: false)
        let source = NSAttributedString(string: "System", attributes: [.font: NSFont.systemFont(ofSize: 13)])
        let primary = NSColor(srgbRed: 0.9, green: 0.9, blue: 0.9, alpha: 1)
        let secondary = NSColor(srgbRed: 0.5, green: 0.5, blue: 0.5, alpha: 1)

        let first = cell.inkedTitle(for: source, ink: primary)
        let second = cell.inkedTitle(for: source, ink: primary)
        #expect(first === second)
        #expect((first.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor) == primary)

        let recolored = cell.inkedTitle(for: source, ink: secondary)
        #expect(recolored !== first)
        #expect((recolored.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor) == secondary)

        let changedText = cell.inkedTitle(
            for: NSAttributedString(string: "Dark", attributes: [.font: NSFont.systemFont(ofSize: 13)]),
            ink: secondary
        )
        #expect(changedText !== recolored)
        #expect(changedText.string == "Dark")
    }

    @Test func ownInkButtonCellReusesResolvedTitleUntilSourceOrOwnInkChanges() {
        let cell = OwnInkButtonCell(textCell: "Create")
        let white = NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 1)
        let muted = NSColor(srgbRed: 0.6, green: 0.6, blue: 0.6, alpha: 1)
        let font = NSFont.systemFont(ofSize: 13, weight: .medium)
        cell.attributedTitle = NSAttributedString(string: "Create", attributes: [.font: font, .foregroundColor: white])
        let appKitTitle = NSAttributedString(string: "Create", attributes: [.font: font, .foregroundColor: NSColor.disabledControlTextColor])

        let first = cell.resolvedOwnTitle(for: appKitTitle)
        let second = cell.resolvedOwnTitle(for: appKitTitle)
        #expect(first === second)
        #expect((first.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor) == white)

        cell.attributedTitle = NSAttributedString(string: "Create", attributes: [.font: font, .foregroundColor: muted])
        let updated = cell.resolvedOwnTitle(for: appKitTitle)
        #expect(updated !== first)
        #expect((updated.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor) == muted)
    }
}
