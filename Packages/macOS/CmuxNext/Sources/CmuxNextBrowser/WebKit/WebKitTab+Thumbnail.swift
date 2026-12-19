public import CoreGraphics
import WebKit

/// Fast Retina hover-card thumbnails for WebKit tabs (mirrors `CEFThumbnail` so `WebKitTab` does not grow).
public struct WebKitThumbnail {
    public init() {}
    /// Target `WKSnapshotConfiguration.snapshotWidth` (in points) so WebKit GPU-scales directly to Retina
    /// thumbnail width (`maxPixelWidth` physical pixels) instead of transferring a full-viewport bitmap across XPC.
    public nonisolated static func snapshotWidth(
        viewWidth: CGFloat,
        backingScale: CGFloat,
        maxPixelWidth: CGFloat = 960
    ) -> CGFloat {
        guard viewWidth > 0 else { return 0 }
        let scale = max(backingScale, 1)
        let targetPoints = (max(maxPixelWidth, 1) / scale).rounded(.up)
        return max(1, min(viewWidth, targetPoints))
    }

    /// Reads the already-composited WebKit layer (`afterScreenUpdates = false`) directly at Retina thumbnail width.
    @MainActor static func capture(_ tab: WebKitTab) async throws -> CGImage {
        guard !tab.isClosed else { throw BrowserTabError.closed }
        guard !tab.webView.cmuxIsSuspended else { throw BrowserTabError.frozen }
        let configuration = WKSnapshotConfiguration()
        configuration.afterScreenUpdates = false
        let width = tab.webView.bounds.width
        if width >= 1 {
            let scale = max(tab.webView.window?.backingScaleFactor ?? 2, 1)
            configuration.snapshotWidth = NSNumber(value: Double(snapshotWidth(viewWidth: width, backingScale: scale)))
        }
        let image = try await tab.webView.takeSnapshot(configuration: configuration)
        guard let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            throw BrowserTabError.snapshotUnavailable
        }
        return cgImage
    }
}
