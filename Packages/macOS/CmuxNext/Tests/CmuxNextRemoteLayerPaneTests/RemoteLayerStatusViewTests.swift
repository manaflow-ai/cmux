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

    /// Every state's button has a name an assistive app reads: what it says, and as its help the card's title, which
    /// names the helper ("Show Once…" alone says nothing of what is shown). A state with no button names none.
    @Test func everyStatesButtonHasAnAccessibilityName() throws {
        let status = RemoteLayerStatusView(frame: NSRect(x: 0, y: 0, width: 520, height: 360))
        let signer = RemoteLayerHelperSigner(identifier: "local.helper.Counter", teamID: nil, cdhash: String(repeating: "a", count: 40),
                                             path: "/Users/you/cmux-helpers/Counter/Counter.app")
        let states: [(RemoteLayerPaneSession.Phase, String, String)] = [
            (.empty, RemoteLayerStrings.chooseHelper, RemoteLayerStrings.emptyTitle),
            (.paused, RemoteLayerStrings.start("Counter"), "Counter"),
            (.notResponding, RemoteLayerStrings.forceQuit, RemoteLayerStrings.notResponding("Counter")),
            (.ended(reason: "signal 11", crashed: true), RemoteLayerStrings.reopen, RemoteLayerStrings.crashed("Counter")),
            (.ended(reason: "", crashed: false), RemoteLayerStrings.reopen, RemoteLayerStrings.quit("Counter")),
            (.blocked(.notAdded(signer)), RemoteLayerStrings.add, RemoteLayerStrings.notAdded("Counter")),
            (.blocked(.notSealed(signer)), RemoteLayerStrings.showOnce, RemoteLayerStrings.notSealed("Counter")),
            (.blocked(.notSigned("not signed")), RemoteLayerStrings.chooseHelper, RemoteLayerStrings.notSigned("Counter")),
        ]
        #expect(status.primary.accessibilityIdentifier() == "cmux.remote-layer.status.primary")
        for (phase, name, about) in states {
            status.show(phase, name: "Counter")
            #expect(!status.primary.isHidden, "\(phase)")
            #expect(status.primary.accessibilityLabel() == name, "\(phase)")
            #expect(status.primary.accessibilityLabel()?.isEmpty == false, "\(phase)")
            #expect(status.primary.accessibilityHelp() == about, "\(phase)")
        }
        // No button, so no name left over from the state before.
        status.show(.starting, name: "Counter")
        #expect(status.primary.isHidden)
        #expect((status.primary.accessibilityLabel() ?? "").isEmpty)
        #expect((status.primary.accessibilityHelp() ?? "").isEmpty)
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
