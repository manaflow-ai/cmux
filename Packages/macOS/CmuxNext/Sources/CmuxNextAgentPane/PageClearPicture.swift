import AppKit
import CmuxNextPages

/// A Chromium page clear anywhere (the New Tab page, a see-through window) is pictured as a PNG with its alpha
/// (``PageWebView/picture(maxPixelWidth:)``) for ``AgentPaneView/pageImage(for:)``: its JPEG snapshot shows those pixels
/// black, so it had no picture, and an update's relaunch drew its pane blank until Chromium painted again (RFD 0082 path 1).
@MainActor
enum PageClearPicture {
    /// The page as it last drew at `window`'s scale, its clear pixels kept (Chromium's PNG); nil with no page.
    static func take(_ page: PageWebView?, window: NSWindow?) async -> NSImage? {
        guard let page else { return nil }
        let size = page.bounds.size
        guard let picture = await page.picture(maxPixelWidth: size.width * (window?.backingScaleFactor ?? 2)) else { return nil }
        return NSImage(cgImage: picture, size: size)
    }
}
