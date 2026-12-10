import AppKit

extension CEFLayerHosting {
    /// The page window over `view` is the app's key window.
    static func pageWindowIsKey(over view: NSView?) -> Bool {
        guard let view, let owner = view.window, let key = NSApp.keyWindow, key.parent === owner else { return false }
        return CEFTab.frame(key.frame, isPlacedAt: owner.convertToScreen(view.convert(view.bounds, to: nil)))
    }
}
