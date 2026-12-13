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
        #expect(status.detail.accessibilityValue() as? String == RemoteLayerStrings.notSignedDetail)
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
}
