import AppKit
import CmuxNextBrowser
import CmuxNextDesign
import CmuxNextFiles
import CmuxNextFilesUI
import CmuxNextTestSupport
import Foundation
import Testing

/// Regression tests for manaflow-ai/cmux#77119: clicking Share… in a browser right-click context
/// menu (or triggering Share from a toolbar button / shortcut, or from a Files split pane) anchors
/// `NSSharingServicePicker` to the active split pane and click/control rect rather than the key
/// window's top-left corner.
@MainActor @Suite(.closesItsWindows)
struct PageShareMenuAnchorTests {
    private func makeSplitWindow() -> (window: NSWindow, leftPane: NSView, rightPane: NSView) {
        _ = NSApplication.shared
        let window = NSWindow(
            contentRect: NSRect(x: 80, y: 80, width: 1200, height: 800),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 1200, height: 800))
        let leftPane = NSView(frame: NSRect(x: 0, y: 0, width: 600, height: 800))
        let rightPane = NSView(frame: NSRect(x: 600, y: 0, width: 600, height: 800))
        root.addSubview(leftPane)
        root.addSubview(rightPane)
        window.contentView = root
        return (window, leftPane, rightPane)
    }

    @Test func onlyHTTPAndHTTPSURLsProduceAShareRow() {
        #expect(BrowserPageShareMenu.items(for: nil).isEmpty)
        #expect(BrowserPageShareMenu.items(for: URL(string: "cmux://settings")).isEmpty)
        #expect(BrowserPageShareMenu.items(for: URL(fileURLWithPath: "/tmp/index.html")).isEmpty)
        #expect(BrowserPageShareMenu.items(for: URL(string: "about:blank")).isEmpty)

        for raw in ["http://example.com", "https://google.com/search?q=cmux", "HTTPS://EXAMPLE.COM/path"] {
            let rows = BrowserPageShareMenu.items(for: URL(string: raw))
            #expect(rows.count == 2)
            #expect(rows.first?.isSeparatorItem == true)
            #expect(rows.last?.action != nil)
            #expect(rows.last?.target != nil)
            #expect(rows.last?.image != nil)
        }
    }

    @Test func contextMenuShareRowAnchorsPickerInsideRightBrowserSplitPane() throws {
        let (window, leftPane, rightPane) = makeSplitWindow()
        defer { window.close() }
        let browserContent = NSView(frame: NSRect(x: 0, y: 0, width: 600, height: 760))
        rightPane.addSubview(browserContent)

        var captured: (url: URL, anchor: SharingPickerAnchor)?
        let url = try #require(URL(string: "https://google.com/search?q=steve+jobs"))
        let rows = BrowserPageShareMenu.items(
            for: url, in: browserContent, clickLocation: CGPoint(x: 240, y: 180)
        ) { sharedURL, anchor in
            captured = (sharedURL, anchor)
        }
        let shareItem = try #require(rows.last)
        let action = try #require(shareItem.action)
        NSApp.sendAction(action, to: shareItem.target, from: shareItem)

        // BrowserPageShareMenu defers presentation to the next default run-loop pass so menu teardown finishes first.
        RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.05))

        let presented = try #require(captured)
        #expect(presented.url == url)
        #expect(presented.anchor.view === browserContent)
        #expect(presented.anchor.rect == NSRect(x: 240, y: 580, width: 1, height: 1))
        #expect(presented.anchor.preferredEdge == .minY)

        let windowRect = presented.anchor.view.convert(presented.anchor.rect, to: nil)
        #expect(windowRect == NSRect(x: 840, y: 580, width: 1, height: 1))
        #expect(rightPane.frame.contains(windowRect))
        #expect(!leftPane.frame.intersects(windowRect))
    }

    @Test func toolbarAndShortcutTriggersAnchorToButtonOrPaneFallbackInsideRightSplit() throws {
        let (window, leftPane, rightPane) = makeSplitWindow()
        defer { window.close() }
        let browserContent = NSView(frame: NSRect(x: 0, y: 0, width: 600, height: 760))
        let shareButton = NSButton(frame: NSRect(x: 556, y: 766, width: 28, height: 28))
        rightPane.addSubview(browserContent)
        rightPane.addSubview(shareButton)

        // Toolbar button trigger anchors directly to the button in the right split pane.
        let buttonAnchor = try #require(
            BrowserPageShareMenu.anchor(in: browserContent, clickLocation: nil, triggerButton: shareButton)
        )
        #expect(buttonAnchor.view === shareButton)
        #expect(buttonAnchor.rect == shareButton.bounds)
        #expect(buttonAnchor.preferredEdge == .minY)
        let buttonInWindow = buttonAnchor.view.convert(buttonAnchor.rect, to: nil)
        #expect(rightPane.frame.contains(buttonInWindow))
        #expect(!leftPane.frame.intersects(buttonInWindow))

        // Keyboard shortcut / palette trigger with no visible button anchors inside the browser pane.
        shareButton.isHidden = true
        let shortcutAnchor = try #require(
            BrowserPageShareMenu.anchor(in: browserContent, clickLocation: nil, triggerButton: shareButton)
        )
        #expect(shortcutAnchor.view === browserContent)
        #expect(shortcutAnchor.rect == NSRect(x: 584, y: 744, width: 1, height: 1))
        #expect(shortcutAnchor.preferredEdge == .minY)
        let shortcutInWindow = shortcutAnchor.view.convert(shortcutAnchor.rect, to: nil)
        #expect(rightPane.frame.contains(shortcutInWindow))
        #expect(!leftPane.frame.intersects(shortcutInWindow))
    }

    @Test func fileActionsMenuShareAnchorStaysInsideRightFilesSplitPane() throws {
        let (window, leftPane, rightPane) = makeSplitWindow()
        defer { window.close() }

        // Pointer inside right split pane anchors at that local point.
        let clickScreen = window.convertPoint(toScreen: NSPoint(x: 880, y: 410))
        let anchor = try #require(
            FileActionsMenu.shareAnchor(anchorView: rightPane, window: window, screenPoint: clickScreen)
        )
        #expect(anchor.view === rightPane)
        #expect(anchor.rect == NSRect(x: 280, y: 410, width: 1, height: 1))
        #expect(anchor.preferredEdge == .minY)
        #expect(rightPane.frame.contains(anchor.view.convert(anchor.rect, to: nil)))

        // Pointer outside the Files pane still clamps inside rightPane rather than leaking into leftPane.
        let outsideScreen = window.convertPoint(toScreen: NSPoint(x: 100, y: 410))
        let clamped = try #require(
            FileActionsMenu.shareAnchor(anchorView: rightPane, window: window, screenPoint: outsideScreen)
        )
        let clampedInWindow = clamped.view.convert(clamped.rect, to: nil)
        #expect(rightPane.frame.contains(clampedInWindow))
        #expect(!leftPane.frame.intersects(clampedInWindow))
    }
}
