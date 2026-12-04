import CmuxNextCompat
import CmuxNextDaemon
import CmuxNextPages
import Foundation

/// Tells a page when its owner link (the local daemon) goes up or down, on `cmux.page.connection`.
/// Owned by `page.connectionWatch` and cancelled via `OwnedTask` when the page closes or releases.
@MainActor
final class PageConnectionWatch {
    private weak var page: PageWebView?
    private weak var store: DaemonStore?
    private var observation: OwnedTask?

    init(page: PageWebView, store: DaemonStore) { (self.page, self.store) = (page, store) }

    func start() {
        guard let page, let store else { return }
        let (initial, later) = ObservationStream.current { [weak store] in store.map { Self.isConnected($0.connectionState) } }
        page.setConnected(initial ?? false)
        page.connectionWatch = self
        // task-owner: owned by `page.connectionWatch`; `OwnedTask` cancels on close or release
        observation = Task { [weak self] in
            for await connected in later {
                guard let self, let page = self.page, let connected else { return }
                page.setConnected(connected)
            }
        }.owned()
    }

    static func isConnected(_ state: DaemonConnectionState) -> Bool { if case .connected = state { true } else { false } }
}
