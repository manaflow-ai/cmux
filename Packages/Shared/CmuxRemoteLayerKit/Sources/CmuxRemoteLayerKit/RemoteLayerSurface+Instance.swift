import AppKit
public import CmuxRemoteLayerWire
import Foundation
public import SwiftUI

extension RemoteLayerSurface {
    /// One tab showing a SwiftUI view, sized by the pane. Its ``CmuxStorage`` values are the tab's, and every `Link` and
    /// `openURL` call in it opens as a link clicked in this pane (``open(_:background:)``):
    ///
    /// ```swift
    /// RemoteLayerHelper(name: "Counter") { open, cmux in
    ///     RemoteLayerSurface(rootView: CounterView())
    /// }.run()
    /// ```
    ///
    /// `open`: as in ``init(view:open:)``, for a factory that reads ``storage`` itself.
    public convenience init<Content: View>(rootView: Content, open: RemoteLayerMessage.SurfaceOpen? = nil) {
        let storage = RemoteLayerStorage(scope: .instance), shared = SharedStorage()
        let box = SurfaceBox()
        let content = rootView.environment(\.openURL, RemoteLayerHelper.openURLAction { box.surface?.open($0, background: $1) })
        let view = NSHostingView(rootView: StoredRoot(content: content, instance: storage, shared: shared))
        view.sizingOptions = []  // the pane sets the size, not the SwiftUI content
        self.init(view: view, storage: storage, shared: shared, open: open)
        box.surface = self
    }

    /// Lets the hosted view reach the surface made after it.
    @MainActor
    private final class SurfaceBox {
        weak var surface: RemoteLayerSurface?
    }

    /// The helper's shared storage, which a surface gets once its factory made it.
    @MainActor
    final class SharedStorage: ObservableObject {
        @Published var storage: RemoteLayerStorage

        init() {
            storage = RemoteLayerStorage(scope: .shared)
            storage.load(nil)
        }
    }

    private struct StoredRoot<Content: View>: View {
        let content: Content
        let instance: RemoteLayerStorage
        @ObservedObject var shared: SharedStorage

        var body: some View { content.cmuxStorage(of: instance, shared: shared.storage) }
    }

    /// The tab a factory made this surface for. The factory's turn is not over, so nothing was drawn without it.
    func opened(_ open: RemoteLayerMessage.SurfaceOpen, shared: RemoteLayerStorage) {
        self.shared.storage = shared
        if !storage.isLoaded { take(open) }
    }

    func take(_ open: RemoteLayerMessage.SurfaceOpen) {
        instance = open.instance
        link = open.link.flatMap { URL(string: $0) }
        storage.load(open.storage, owner: open.instance)
    }

    /// The tab a single-view helper's pane is, and what it saved.
    func load(_ opened: RemoteLayerMessage.Storage) {
        instance = opened.instance
        link = opened.link.flatMap { URL(string: $0) }
        storage.load(opened.contents, owner: opened.instance)
    }
}
