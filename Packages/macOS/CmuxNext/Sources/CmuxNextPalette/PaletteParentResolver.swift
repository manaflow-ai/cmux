import AppKit
import CmuxNextDesign

/// Resolves the window the palette parents to. An explicit on-screen `window` wins;
/// otherwise the key window, fallback main window, and `NSApp.mainWindow` are checked
/// in order, skipping transient panels (such as Quick Agent Chat) and browser popups
/// so the palette stays anchored to a main cmux window.
@MainActor
struct PaletteParentResolver {
    var keyWindow: @MainActor () -> NSWindow?
    var mainWindow: @MainActor () -> NSWindow?
    var defaultParent: @MainActor () -> NSWindow?

    init(
        keyWindow: @escaping @MainActor () -> NSWindow? = { NSApplication.shared.keyWindow },
        mainWindow: @escaping @MainActor () -> NSWindow? = { NSApplication.shared.mainWindow },
        defaultParent: @escaping @MainActor () -> NSWindow? = { nil }
    ) {
        self.keyWindow = keyWindow
        self.mainWindow = mainWindow
        self.defaultParent = defaultParent
    }

    func resolve(relativeTo explicit: NSWindow?) -> NSWindow? {
        if let anchor = topWindow(explicit), isOnAScreen(anchor) {
            return anchor
        }
        for candidate in [keyWindow(), defaultParent(), mainWindow()] {
            if let anchor = topWindow(candidate), isEligibleImplicitParent(anchor) {
                return anchor
            }
        }
        return nil
    }

    func isEligibleImplicitParent(_ window: NSWindow) -> Bool {
        !(window is PalettePanel)
            && !(window is NSPanel)
            && window.windowKind != .browserPopup
            && isOnAScreen(window)
    }

    /// `window`'s top ancestor (a Chromium page window's document window).
    func topWindow(_ window: NSWindow?) -> NSWindow? {
        var top = window
        while let owner = top?.parent { top = owner }
        return top
    }

    /// Whether `window` overlaps a screen (true with no screens: nothing to check against).
    func isOnAScreen(_ window: NSWindow) -> Bool {
        let screens = NSScreen.screens
        return screens.isEmpty || screens.contains { $0.frame.intersects(window.frame) }
    }
}
