import AppKit
import CmuxRemoteLayerWire
import Foundation
public import SwiftUI

extension RemoteLayerSurface {
    /// One tab showing a SwiftUI view, sized by the pane, whose ``CmuxStorage`` values are the tab's:
    ///
    /// ```swift
    /// RemoteLayerHelper(name: "Counter") { open, cmux in
    ///     RemoteLayerSurface(rootView: CounterView())
    /// }.run()
    /// ```
    public convenience init<Content: View>(rootView: Content) {
        let storage = Self.openedStorage()
        let shared = Self.opening?.shared ?? Self.emptyStorage(.shared)
        let view = NSHostingView(rootView: rootView.cmuxStorage(of: storage, shared: shared))
        view.sizingOptions = []  // the pane sets the size, not the SwiftUI content
        self.init(view: view, storage: storage)
    }

    /// The tab a factory is making its surface for: its storage is there before the view is, so a view starts with its
    /// saved values instead of jumping to them.
    struct Opening {
        let open: RemoteLayerMessage.SurfaceOpen
        let shared: RemoteLayerStorage
    }

    /// Set only while a factory runs.
    @TaskLocal static var opening: Opening?

    static func making(_ open: RemoteLayerMessage.SurfaceOpen, shared: RemoteLayerStorage,
                       _ make: () -> RemoteLayerSurface) -> RemoteLayerSurface {
        $opening.withValue(Opening(open: open, shared: shared)) { make() }
    }

    /// The storage of the tab being opened; one that waits for cmux outside a factory (a single-view helper's pane).
    static func openedStorage() -> RemoteLayerStorage {
        let storage = RemoteLayerStorage(scope: .instance)
        if let opening { storage.load(opening.open.storage, owner: opening.open.instance) }
        return storage
    }

    private static func emptyStorage(_ scope: RemoteLayerMessage.StorageScope) -> RemoteLayerStorage {
        let storage = RemoteLayerStorage(scope: scope)
        storage.load(nil)
        return storage
    }

    /// The tab a single-view helper's pane is, and what it saved.
    func load(_ opened: RemoteLayerMessage.Storage) {
        instance = opened.instance
        link = opened.link.flatMap { URL(string: $0) }
        storage.load(opened.contents, owner: opened.instance)
    }
}
