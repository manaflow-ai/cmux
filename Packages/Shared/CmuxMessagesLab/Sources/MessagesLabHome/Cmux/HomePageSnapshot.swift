import AppKit
import WebKit

/// A web page's thumbnail for a page card: the page loaded off screen in a private, cookie-less web view
/// (nothing it stores outlives the load), its top drawn once it finishes, and written as a PNG.
@MainActor
final class HomePageSnapshot: NSObject, WKNavigationDelegate {
    /// The page's size as loaded: a laptop window.
    static let viewport = CGSize(width: 1280, height: 800)
    /// How long a page may take to load.
    static let timeout: Duration = .seconds(20)
    /// After the load ends, how long the page may take to paint (fonts, a first frame of its script).
    static let settle: Duration = .milliseconds(700)

    private var finished: CheckedContinuation<Bool, Never>?

    /// The page's thumbnail written in `directory`, or nil when it did not load in time.
    func take(_ url: URL, into directory: URL) async -> URL? {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.mediaTypesRequiringUserActionForPlayback = .all
        let view = WKWebView(frame: CGRect(origin: .zero, size: Self.viewport), configuration: configuration)
        view.navigationDelegate = self
        defer {
            view.stopLoading()
            view.navigationDelegate = nil
        }
        view.load(URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20))
        // A bounded load deadline (intended delay), cancelled by the load's own end.
        let deadline = Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.timeout)
            self?.resume(false)
        }
        let loaded = await withCheckedContinuation { finished = $0 }
        deadline.cancel()
        guard loaded else { return nil }
        // A bounded settle delay: the page's first paint after its load event (the intended wait, not a poll).
        try? await Task.sleep(for: Self.settle)
        let config = WKSnapshotConfiguration()
        config.rect = CGRect(origin: .zero, size: Self.viewport)
        config.snapshotWidth = NSNumber(value: Double(Self.viewport.width / 2))
        guard let image = try? await view.takeSnapshot(configuration: config),
              let tiff = image.tiffRepresentation, let bitmap = NSBitmapImageRep(data: tiff),
              let png = bitmap.representation(using: .png, properties: [:]) else { return nil }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appendingPathComponent(UUID().uuidString + ".png")
        do { try png.write(to: file) } catch { return nil }
        return file
    }

    private func resume(_ ok: Bool) {
        finished?.resume(returning: ok)
        finished = nil
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation?) { resume(true) }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation?, withError error: Error) { resume(false) }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation?, withError error: Error) { resume(false) }
}
