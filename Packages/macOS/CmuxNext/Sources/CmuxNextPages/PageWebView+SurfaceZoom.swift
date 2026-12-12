public import AppKit

extension PageWebView {
    /// Points per CSS px of the page: WebKit's page zoom times its magnification once loaded, else the zoom it was
    /// given (the sidebar's update surfaces size themselves by it).
    public var surfaceZoom: CGFloat { webKitViewIfLoaded.map { $0.pageZoom * $0.magnification } ?? CGFloat(pageZoom) }
}
