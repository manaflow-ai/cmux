public import AppKit
public import SwiftUI
import CmuxRemoteLayerWire

/// Links the app opens go to cmux (PROTOCOL.md, "Links"): an `http` or `https` link opens as a link clicked in the
/// helper's pane does, by the person's link settings (a cmux browser tab beside the pane, or the default browser).
extension RemoteLayerHelper {
    /// A SwiftUI helper with one pane, hosted as ``RemoteLayerSurface/init(rootView:open:)`` hosts a tab: sized by the
    /// pane, its ``CmuxStorage`` values kept with the tab, every `Link` and `openURL` call opened in cmux.
    ///
    /// ```swift
    /// RemoteLayerHelper(name: "Dashboard", rootView: ContentView()).run()
    /// ```
    public convenience init<Content: View>(name: String, rootView: Content) {
        _ = RemoteLayerApplication.shared  // the SDK's application, before any view
        self.init(name: name, pane: RemoteLayerSurface(rootView: rootView))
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

    /// A hosted view's `openURL`: every link goes to `open` (its pane's ``RemoteLayerSurface/open(_:background:)``) on
    /// the main actor, which sends a web link to cmux and opens any other with the system, as SwiftUI would.
    static func openURLAction(_ open: @escaping @MainActor (URL, Bool) -> Void) -> OpenURLAction {
        OpenURLAction { url in
            Task { @MainActor in open(url, clickOpensInBackground) }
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
    /// Opens `url` as a link clicked in this pane (``RemoteLayerHelper/open(_:background:)``): a web link in cmux, any
    /// other with the system, as is any link before the pane is connected.
    public func open(_ url: URL, background: Bool = false) {
        if let linkHelper { linkHelper.open(url, background: background, from: self) } else { _ = NSWorkspace.shared.open(url) }
    }
}
