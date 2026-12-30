import Observation

/// One snapshot per visible Live button. A hover and a menu request can share a read,
/// and idle sidebars never wake the daemon. Its summary already contains the reduction.
@MainActor @Observable final class SidebarHereStatus {
    typealias Status = SidebarLiveState.Status
    private(set) var value: Status?
    @ObservationIgnored private var pending: Task<Void, Never>?
    private let read: @MainActor () async throws -> Status?

    init(read: @escaping @MainActor () async throws -> Status?) {
        self.read = read
    }

    @discardableResult
    func refresh() -> Task<Void, Never> {
        if let pending { return pending }
        // task-owner: one bounded _acpmux/here request, shared until it completes.
        let task = Task { [weak self, read] in
            defer { self?.pending = nil }
            do {
                let next = try await read()
                // Success without a summary (older daemon) clears a previous value.
                if let self, self.value != next { self.value = next }
            } catch {
                // A transport error says nothing about connectivity. Keep the last good read.
            }
        }
        pending = task
        return task
    }
}
