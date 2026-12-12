import CmuxNextCompat
import CmuxNextDaemon
import CmuxNextPages
import ObjectiveC
import Observation

/// Tells a page when its owner link (the local daemon) goes up or down, on its `cmux.page.connection` stream (the Settings
/// lead's page pattern): it re-arms an observation of the store's connection state; the page keeps it, and it ends with it.
@MainActor
final class PageConnectionWatch {
    private weak var page: PageWebView?
    private weak var store: DaemonStore?
    private var registration: CancellableTracking.Held? // ends with the watch
    private static var key: UnsafeRawPointer { unsafeBitCast(PageConnectionWatch.self as AnyClass, to: UnsafeRawPointer.self) }

    init(page: PageWebView, store: DaemonStore) { (self.page, self.store) = (page, store) }

    func start() {
        guard let page, let store else { return }
        objc_setAssociatedObject(page, Self.key, self, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        page.setConnected(Self.isConnected(store.connectionState))
        registration = CancellableTracking.track({ _ = store.connectionState }) { [weak self] in
            // task-owner: one hop per observed change, re-arms itself; ends with the page
            Task { @MainActor in self?.start() }
        }.registration.held
    }

    static func isConnected(_ state: DaemonConnectionState) -> Bool { if case .connected = state { true } else { false } }
}
