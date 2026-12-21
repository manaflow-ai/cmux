import AppKit
@testable import CmuxNextRemoteLayerPane
import Testing

/// The words a pane shows in place of a helper (``RemoteLayerStatusView``).
@MainActor @Suite
struct RemoteLayerStatusViewTests {
    /// The not-signed state names `codesign --sign -`; a line never breaks inside it, at any width, in any language
    /// that keeps it as written.
    @Test(arguments: [CGFloat(300), 520, 1100])
    func theNotSignedCommandNeverBreaks(width: CGFloat) throws {
        let status = RemoteLayerStatusView(frame: NSRect(x: 0, y: 0, width: width, height: 360))
        status.show(.blocked(.notSigned("/Users/you/bin/viewer is not signed")), name: "viewer")
        status.layoutSubtreeIfNeeded()
        let shown = status.detail.stringValue
        #expect(!shown.contains("codesign --sign -"))
        #expect(shown.replacingOccurrences(of: "\u{2060}", with: "").replacingOccurrences(of: "\u{00A0}", with: " ") == RemoteLayerStrings.notSignedDetail)
        #expect(status.detail.accessibilityValue() == RemoteLayerStrings.notSignedDetail)
        let storage = NSTextStorage(attributedString: status.detail.attributedStringValue)
        let layout = NSLayoutManager()
        let container = NSTextContainer(size: NSSize(width: status.detail.frame.width, height: .greatestFiniteMagnitude))
        container.lineFragmentPadding = 2
        layout.addTextContainer(container)
        storage.addLayoutManager(layout)
        let command = (shown as NSString).range(of: RemoteLayerStatusView.keepingCommandsWhole("codesign --sign -"))
        #expect(command.location != NSNotFound)
        var lines: Set<Int> = []
        for index in command.location..<NSMaxRange(command) {
            var line = NSRange()
            layout.lineFragmentRect(forGlyphAt: layout.glyphIndexForCharacter(at: index), effectiveRange: &line)
            lines.insert(line.location)
        }
        #expect(lines.count == 1)
    }

    /// An added helper whose code is not sealed: the pane offers Show Once, and names the command that ends the
    /// question, kept whole.
    @Test func anAddedHelperThatIsNotSealedOffersShowOnce() throws {
        let status = RemoteLayerStatusView(frame: NSRect(x: 0, y: 0, width: 520, height: 360))
        let signer = RemoteLayerHelperSigner(identifier: "local.helper.Counter", teamID: nil, cdhash: String(repeating: "a", count: 40),
                                             path: "/Users/you/cmux-helpers/Counter/Counter.app")
        status.show(.blocked(.notSealed(signer)), name: "Counter")
        #expect(status.shownState == "blocked_not_sealed")
        #expect(status.detail.accessibilityValue() == RemoteLayerStrings.notSealedDetail)
        #expect(!status.detail.stringValue.contains("codesign --options runtime"))
        #expect(status.detail.stringValue.contains(RemoteLayerStatusView.keepingCommandsWhole("codesign --options runtime")))
    }

    @Test(arguments: [CGFloat(300), 520, 1100])
    func aSourcePolicyBlockExplainsTheRequirementAndRemovesThePreviousButton(width: CGFloat) {
        let status = RemoteLayerStatusView(frame: NSRect(x: 0, y: 0, width: width, height: 360))
        status.show(.blocked(.notSigned("unsigned")), name: "Helper")
        #expect(!status.primary.isHidden)
        status.show(.blocked(.notAllowedSource), name: "Helper")
        #expect(status.shownState == "blocked_not_allowed_source")
        #expect(status.detail.accessibilityValue() == RemoteLayerStrings.notAllowedSourceDetail)
        #expect(status.primary.isHidden)
    }
}
