public import AppKit

extension NSWindow {
    /// A Chromium Views bubble or popup (`NativeWidgetMacNSWindow`, e.g. `ExtensionPopup`)
    /// forwarded onto a cmux window in in-tree mode, excluding Chromium page windows (`CefNSWindow`).
    public nonisolated var isChromiumBubbleWindow: Bool {
        guard let widget = NSClassFromString("NativeWidgetMacNSWindow"), isKind(of: widget) else { return false }
        if let page = NSClassFromString("CefNSWindow"), isKind(of: page) { return false }
        return true
    }
}
