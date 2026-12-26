import AppKit
import CmuxNextActions
@testable import CmuxNextPalette
import CmuxNextTestSupport
import Testing

@MainActor @Suite(.closesItsWindows)
struct PaletteParentWindowAnchorTests {
    private static func onScreenFrame() -> NSRect {
        let origin = NSScreen.main?.visibleFrame.origin ?? .zero
        return NSRect(x: origin.x + 80, y: origin.y + 80, width: 640, height: 420)
    }

    @Test func transientNSPanelKeyWindowFallsBackToDefaultParentWindow() {
        _ = NSApplication.shared
        let frame = Self.onScreenFrame()
        let mainWindow = NSWindow(contentRect: frame, styleMask: .titled, backing: .buffered, defer: true)
        let quickPanel = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        defer {
            quickPanel.closeAfterTest()
            mainWindow.closeAfterTest()
        }

        let resolver = PaletteParentResolver(keyWindow: { quickPanel }, mainWindow: { nil }, defaultParent: { mainWindow })
        let resolved = resolver.resolve(relativeTo: nil)
        #expect(resolved === mainWindow, "Palette must never parent to a transient NSPanel like QuickComposerPanel")
    }

    @Test func childWindowOfTransientNSPanelFallsBackToDefaultParentWindow() {
        _ = NSApplication.shared
        let frame = Self.onScreenFrame()
        let mainWindow = NSWindow(contentRect: frame, styleMask: .titled, backing: .buffered, defer: true)
        let quickPanel = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        let webChild = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: true)
        quickPanel.addChildWindow(webChild, ordered: .above)
        defer {
            quickPanel.removeChildWindow(webChild)
            webChild.closeAfterTest()
            quickPanel.closeAfterTest()
            mainWindow.closeAfterTest()
        }

        let resolver = PaletteParentResolver(keyWindow: { webChild }, mainWindow: { nil }, defaultParent: { mainWindow })
        let resolved = resolver.resolve(relativeTo: nil)
        #expect(resolved === mainWindow, "Child page window of a transient NSPanel must not anchor the palette to the panel")
    }

    @Test func eligibleKeyWindowAndExplicitWindowAreStillRespected() {
        _ = NSApplication.shared
        let frame = Self.onScreenFrame()
        let keyWin = NSWindow(contentRect: frame, styleMask: .titled, backing: .buffered, defer: true)
        let fallbackWin = NSWindow(contentRect: frame, styleMask: .titled, backing: .buffered, defer: true)
        let explicitWin = NSWindow(contentRect: frame, styleMask: .titled, backing: .buffered, defer: true)
        defer {
            explicitWin.closeAfterTest()
            fallbackWin.closeAfterTest()
            keyWin.closeAfterTest()
        }

        let resolver = PaletteParentResolver(keyWindow: { keyWin }, mainWindow: { fallbackWin }, defaultParent: { fallbackWin })
        #expect(resolver.resolve(relativeTo: nil) === keyWin)
        #expect(resolver.resolve(relativeTo: explicitWin) === explicitWin)
    }

    @Test func defaultParentWindowCallbackIsUsedWhenPresentingWithoutExplicitWindow() throws {
        _ = NSApplication.shared
        let frame = Self.onScreenFrame()
        let mainWindow = NSWindow(contentRect: frame, styleMask: .titled, backing: .buffered, defer: true)
        defer { mainWindow.closeAfterTest() }
        let palette = PaletteController(registry: ActionRegistry.standard(), sources: PaletteSources(), frecencyPersistence: nil)
        defer { palette.closeForTest() }
        palette.defaultParentWindow = { mainWindow }

        var observedHost: NSWindow?
        palette.onVisibilityChange = { open, host in
            if open { observedHost = host }
        }
        palette.show(.commands, relativeTo: nil)

        #expect(observedHost === mainWindow)
        #expect(palette.visiblePanel?.parent === mainWindow)
    }
}
