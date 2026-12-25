public import AppKit

/// Seam for a cmux page view (`PageWebView`) hosting a Chromium view so `CmuxNextBrowser` does
/// not depend on `CmuxNextPages`.
@MainActor
public protocol ChromiumPasteAndMatchStyleHost: AnyObject {
    var showsChromium: Bool { get }
    var focusView: NSView { get }
    var window: NSWindow? { get }
    func chromiumPasteAndMatchStyle()
}
