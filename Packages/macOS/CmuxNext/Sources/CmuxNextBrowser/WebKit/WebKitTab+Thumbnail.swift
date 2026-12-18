public import CoreGraphics
import WebKit

extension WebKitTab {
    /// Target `WKSnapshotConfiguration.snapshotWidth` (in points) so WebKit GPU-scales directly to Retina
    /// thumbnail width (`maxPixelWidth` physical pixels) instead of transferring a full-viewport bitmap across XPC.
    public nonisolated static func thumbnailSnapshotWidth(
        viewWidth: CGFloat,
        backingScale: CGFloat,
        maxPixelWidth: CGFloat = 960
    ) -> CGFloat {
        guard viewWidth > 0 else { return 0 }
        let scale = max(backingScale, 1)
        let targetPoints = (max(maxPixelWidth, 1) / scale).rounded(.up)
        return max(1, min(viewWidth, targetPoints))
    }

    /// Fast Retina hover-card thumbnail: reads the already-composited WebKit layer (`afterScreenUpdates = false`)
    /// directly at Retina thumbnail width instead of waiting for a full-viewport `snapshot()`.
    public func thumbnail() async throws -> CGImage {
        guard !isClosed else { throw BrowserTabError.closed }
        guard !webView.cmuxIsSuspended else { throw BrowserTabError.frozen }
        let configuration = WKSnapshotConfiguration()
        configuration.afterScreenUpdates = false
        let width = webView.bounds.width
        if width >= 1 {
            let scale = max(webView.window?.backingScaleFactor ?? 2, 1)
            configuration.snapshotWidth = NSNumber(value: Double(Self.thumbnailSnapshotWidth(viewWidth: width, backingScale: scale)))
        }
        let image = try await webView.takeSnapshot(configuration: configuration)
        guard let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            throw BrowserTabError.snapshotUnavailable
        }
        return cgImage
    }
}
