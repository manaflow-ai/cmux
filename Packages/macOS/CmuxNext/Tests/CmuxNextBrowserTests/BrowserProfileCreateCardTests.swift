import AppKit
@testable import CmuxNextBrowser
import CmuxNextDesign
import Testing

@MainActor
struct BrowserProfileCreateCardTests {
    @Test func cardFitsCompactlyWithFullWidthNameFieldAndNoClipping() throws {
        let card = BrowserProfileCreateCard(
            defaultName: "Profile 2",
            initialColor: .purple,
            closeImage: NSImage.icon(.actionClose, size: 12)
        )
        let size = card.fittingSize
        #expect(size.width == BrowserProfileCreateCard.width)
        #expect(size.height >= 260 && size.height <= 420, "unexpected dialog height \(size.height)")

        card.setFrameSize(size)
        card.layoutSubtreeIfNeeded()

        let nameField = try #require(findSubview(in: card, id: "cmux.browserProfile.create.name") as? NSTextField)
        let fieldBox = try #require(nameField.superview)
        let fieldFrame = card.convert(fieldBox.bounds, from: fieldBox)
        #expect(fieldFrame.width >= 280, "name field should span remaining width beside 48pt avatar, got \(fieldFrame.width)")

        let ids = [
            "cmux.browserProfile.create.close",
            "cmux.browserProfile.create.avatar",
            "cmux.browserProfile.create.name",
            "cmux.browserProfile.create.color.purple",
            "cmux.browserProfile.create.color.none",
            "cmux.browserProfile.create.icon.initial",
            "cmux.browserProfile.create.icon.gamecontroller.fill",
            "cmux.browserProfile.create.moreIcons",
            "cmux.browserProfile.create.cancel",
            "cmux.browserProfile.create.confirm",
        ]
        for id in ids {
            let view = try #require(findSubview(in: card, id: id), "missing subview \(id)")
            let rect = card.convert(view.bounds, from: view)
            #expect(rect.width > 0 && rect.height > 0, "\(id) has empty rect \(rect)")
            #expect(card.bounds.insetBy(dx: -1, dy: -1).contains(rect), "\(id) rect \(rect) clipped outside card bounds \(card.bounds)")
        }
    }

    @Test func presenterCentersDialogInsideWindowBounds() throws {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 700),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        let host = WindowOverlayHost.host(for: window)
        var dismissed = false
        let card = BrowserProfileCreateCard.present(
            on: host,
            defaultName: "Profile 2",
            initialColor: .purple,
            assetImage: { _, _ in nil },
            onPickMoreIcons: { _, _, _ in },
            onCreate: { _ in },
            onDismiss: { dismissed = true }
        )
        defer {
            card.onCancel?()
            WindowOverlayHost.windowIsClosing(window)
        }
        #expect(card.frame.width == BrowserProfileCreateCard.width)
        #expect(card.frame.height >= 260 && card.frame.height <= 420)
        #expect(abs(card.frame.midX - 500) <= 2, "expected horizontally centered card, got \(card.frame)")
        #expect(abs(card.frame.midY - 350) <= 2, "expected vertically centered card, got \(card.frame)")
        card.onCancel?()
        #expect(dismissed)
    }

    private func findSubview(in view: NSView, id: String) -> NSView? {
        if view.identifier?.rawValue == id { return view }
        for child in view.subviews {
            if let found = findSubview(in: child, id: id) { return found }
        }
        return nil
    }
}
