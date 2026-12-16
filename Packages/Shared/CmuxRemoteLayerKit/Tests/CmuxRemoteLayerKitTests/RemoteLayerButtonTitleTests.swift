import AppKit
import Testing
@testable import CmuxRemoteLayerKit

/// 2026-12-15 app campaign (10-appkit-port): buttons titled "Add Circle" and "Add Square" with SF Symbol images were in
/// the tree as "Circle" and "square", AppKit's descriptions of the images, so an agent (or VoiceOver in cmux) looking
/// for the words on the button found the pull-down menu's "Add Circle" instead. A button that shows its title is named
/// by it, unless the app gave the button a label of its own.
@Suite("A titled button is named by its title")
@MainActor
struct RemoteLayerButtonTitleTests {
    static func tree(_ buttons: [NSButton]) -> [String] {
        let window = RemoteLayerWindow(size: NSSize(width: 400, height: 100))
        defer { window.close() }
        let content = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 100))
        for (index, button) in buttons.enumerated() {
            button.frame = NSRect(x: 10 + 130 * index, y: 30, width: 120, height: 30)
            content.addSubview(button)
        }
        window.contentView = content
        return RemoteLayerAccessibility(window: window).snapshot()
            .filter { $0.role == NSAccessibility.Role.button.rawValue }.map(\.label)
    }

    /// Every test makes its symbol first. A button with a symbol image, made while the process has no application yet,
    /// leaves one the helper can no longer adopt (on a CI step outside the GUI login, the helper-first tests of the
    /// other suites then failed), so the SDK's application comes first, as `RemoteLayerNilTargetTests` does.
    static func symbol(_ name: String) -> NSImage {
        RemoteLayerApplication.adopt(.shared)
        return NSImage(systemSymbolName: name, accessibilityDescription: nil) ?? NSImage(size: NSSize(width: 16, height: 16))
    }

    @Test("an image and a title: the title")
    func titleBesideImage() {
        let circle = NSButton(title: "Add Circle", image: Self.symbol("circle"), target: nil, action: nil)
        let square = NSButton(title: "Add Square", image: Self.symbol("square"), target: nil, action: nil)
        #expect(Self.tree([circle, square]) == ["Add Circle", "Add Square"])
    }

    /// chevron.left's own description is "Back": a title with no words ("←") does not replace it.
    @Test("a title of symbols never replaces a label")
    func symbolTitle() {
        let back = NSButton(title: "←", image: Self.symbol("chevron.left"), target: nil, action: nil)
        back.setAccessibilityLabel("Back")
        #expect(Self.tree([back]) == ["Back"])
    }

    @Test("the rule: only a label that describes the shown image gives way")
    func shownTitle() {
        // The image's own description, set here: a symbol made with none has one on some macOS versions and none on
        // others (a fleet Mac gave nil, and the rule had nothing to compare).
        let image = Self.symbol("circle")
        image.accessibilityDescription = "circle"
        let button = NSButton(title: "Add Circle", image: image, target: nil, action: nil)
        #expect(RemoteLayerAXElement.shownTitle(of: button, labelled: "circle") == "Add Circle")
        #expect(RemoteLayerAXElement.shownTitle(of: button, labelled: "Circle") == "Add Circle")
        #expect(RemoteLayerAXElement.shownTitle(of: button, labelled: "Draw a circle") == nil)
        button.imagePosition = .imageOnly
        #expect(RemoteLayerAXElement.shownTitle(of: button, labelled: "circle") == nil)
    }
}

