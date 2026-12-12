public import AppKit

/// The first-party page that holds the keys in a window: a picker or panel a page asks for opens over it
/// (``PaletteController``'s anchor) and fits it, never the whole window. Leo, 2026-12-10, of the wallpaper folder
/// picker opened from Settings: "it just ates the whole thing."
@MainActor
public struct PagePane {
    public init() {}
    /// The page view holding the keys in `window` (else the key window); nil when a native view holds them.
    public static func asking(in window: NSWindow?) -> NSView? {
        guard let window = window ?? NSApplication.shared.keyWindow, let responder = window.firstResponder as? NSView else { return nil }
        return sequence(first: responder, next: \.superview).first { $0 is PageWKWebView }
    }
}
