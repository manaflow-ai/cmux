import CmuxNextCompat
public import WebKit

extension WKWebView {
    /// Makes the view transparent: WebKit's opaque backing would hide the window's backdrop.
    /// macOS has no public switch, so this uses `_setDrawsBackground:` through checked KVC.
    func clearPageBackground() {
        CheckedKVC.set("drawsBackground", to: false, on: self)
        underPageBackgroundColor = .clear
    }
}
