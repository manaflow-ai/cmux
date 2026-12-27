public import AppKit
public import SwiftUI
import CmuxRemoteLayerWire

/// Links the app opens go to cmux (PROTOCOL.md, "Links"): an `http` or `https` link opens as a link clicked in the
/// helper's pane does, by the person's link settings (a cmux browser tab beside the pane, or the default browser).
extension RemoteLayerHelper {
    /// A SwiftUI helper: hosts `rootView` in an `NSHostingView` sized by the pane, with `openURL` set so every `Link`
    /// and `openURL` call in it opens through ``open(_:background:)``.
    ///
    /// ```swift
    /// RemoteLayerHelper(name: "Dashboard", rootView: ContentView()).run()
    /// ```
    public convenience init<Content: View>(name: String, rootView: Content) {
        _ = RemoteLayerApplication.shared  // the SDK's application, before any view
        let box = HelperBox()
        let view = NSHostingView(rootView: rootView.environment(\.openURL, Self.openURLAction { box.helper }))
        view.sizingOptions = []  // the pane sets the size, not the SwiftUI content
        self.init(name: name, view: view)
        box.helper = self
    }

    /// Opens `url` as a link clicked in the helper's pane: an `http` or `https` link in cmux, by the person's link
    /// settings; any other link, or any link while cmux is not connected (or is older and does not open links), with
    /// the system (`NSWorkspace`). `background` opens a cmux browser tab without selecting it, as a Command-click does.
    /// Use it instead of `NSWorkspace.shared.open` in AppKit code. A link sent to cmux is never also opened here: while
    /// the build is in Preview cmux drops it, and it opens nowhere.
    public func open(_ url: URL, background: Bool = false) {
        open(url, background: background, from: nil)
    }

    /// ``open(_:background:)`` from `surface`'s pane (nil: the helper's pane, else its focused one).
    func open(_ url: URL, background: Bool, from surface: RemoteLayerSurface?) {
        if !sendLink(url, background: background, from: surface) { openOutside(url) }
    }

    /// The hosted view's `openURL`: every link goes through ``open(_:background:)`` on the main actor, which sends a web
    /// link to cmux and opens any other with the system, as SwiftUI would.
    static func openURLAction(_ helper: @escaping @MainActor () -> RemoteLayerHelper?) -> OpenURLAction {
        OpenURLAction { url in
            Task { @MainActor in helper()?.open(url, background: clickOpensInBackground) }
            return .handled
        }
    }

    /// Sends `link.open` when cmux opens this link; false when the app must open it itself.
    func sendLink(_ url: URL, background: Bool, from source: RemoteLayerSurface? = nil) -> Bool {
        let link = RemoteLayerMessage.OpenLink(url: url.absoluteString, background: background ? true : nil)
        guard cmuxOpensLinks, link.webURL != nil, let surface = source ?? linkSurface, surface.isConnected else { return false }
        surface.send(.openLink(link))
        return true
    }

    /// Command without Shift on the click being replayed: its tab opens in the background, as in cmux.
    static var clickOpensInBackground: Bool {
        let flags = NSApp.currentEvent?.modifierFlags.intersection(.deviceIndependentFlagsMask) ?? []
        return flags.contains(.command) && !flags.contains(.shift)
    }
}

extension RemoteLayerSurface {
    /// A SwiftUI pane of a helper that serves several panes (``RemoteLayerHelper/init(name:makeSurface:)``): hosts
    /// `rootView` sized by the pane, with `openURL` set so every `Link` and `openURL` call in it opens as a link clicked
    /// in this pane (``open(_:background:)``).
    public convenience init<Content: View>(rootView: Content) {
        let box = SurfaceBox()
        let view = NSHostingView(rootView: rootView.environment(\.openURL, OpenURLAction { url in
            Task { @MainActor in box.surface?.open(url, background: RemoteLayerHelper.clickOpensInBackground) }
            return .handled
        }))
        view.sizingOptions = []  // the pane sets the size, not the SwiftUI content
        self.init(view: view)
        box.surface = self
    }

    /// Opens `url` as a link clicked in this pane (``RemoteLayerHelper/open(_:background:)``): a web link in cmux, any
    /// other with the system, as is any link before the pane is connected.
    public func open(_ url: URL, background: Bool = false) {
        if let linkHelper { linkHelper.open(url, background: background, from: self) } else { _ = NSWorkspace.shared.open(url) }
    }
}

/// Lets a surface's hosted view reach the surface made after it.
@MainActor private final class SurfaceBox {
    weak var surface: RemoteLayerSurface?
}

/// Lets the hosted view's `openURL` reach the helper made after it.
@MainActor private final class HelperBox {
    weak var helper: RemoteLayerHelper?
}
