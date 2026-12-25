import AppKit
import CmuxNextDesign

extension PaletteController {
    /// Picks the window the palette parents to. An explicit on-screen `window` wins;
    /// otherwise the key window, `defaultParentWindow`, and main window are checked
    /// in order, skipping transient panels (such as Quick Agent Chat) and browser
    /// popups so the palette stays anchored to a main cmux window.
    func resolveParentWindow(relativeTo window: NSWindow?) -> NSWindow? {
        let app = NSApplication.shared
        return Self.resolveParentWindow(
            explicit: window,
            keyWindow: app.keyWindow,
            mainWindow: app.mainWindow,
            defaultParent: defaultParentWindow?()
        )
    }

    static func resolveParentWindow(
        explicit: NSWindow?,
        keyWindow: NSWindow?,
        mainWindow: NSWindow?,
        defaultParent: NSWindow?
    ) -> NSWindow? {
        if let anchor = topWindow(explicit), isOnAScreen(anchor) {
            return anchor
        }
        for candidate in [keyWindow, defaultParent, mainWindow] {
            if let anchor = topWindow(candidate), isEligibleImplicitParent(anchor) {
                return anchor
            }
        }
        return nil
    }

    static func isEligibleImplicitParent(_ window: NSWindow) -> Bool {
        !(window is PalettePanel)
            && !(window is NSPanel)
            && window.windowKind != .browserPopup
            && isOnAScreen(window)
    }

    /// `window`'s top ancestor (a Chromium page window's document window).
    static func topWindow(_ window: NSWindow?) -> NSWindow? {
        var top = window
        while let owner = top?.parent { top = owner }
        return top
    }

    /// Whether `window` overlaps a screen (true with no screens: nothing to check against).
    static func isOnAScreen(_ window: NSWindow) -> Bool {
        let screens = NSScreen.screens
        return screens.isEmpty || screens.contains { $0.frame.intersects(window.frame) }
    }
}
