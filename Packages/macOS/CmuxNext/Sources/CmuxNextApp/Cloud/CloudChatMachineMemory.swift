import Foundation

/// Which Cloud machine each Cloud chat of this Mac's acpmux runs on, kept across the machine's sleep and the
/// app's relaunch. This Mac's acpmux lists a peer's sessions only while the peer is up, so a paused machine's
/// chat has no lane and no peer: without this, a Cloud chat in a workspace of this Mac lost its machine exactly
/// when its machine slept, and its pane could neither wake it nor queue a send (``SidebarBridge/paneMachine``).
/// Written each time a lane names the chat's Cloud machine; the newest ``limit`` chats are kept.
@MainActor
final class CloudChatMachineMemory {
    static let shared = CloudChatMachineMemory()
    nonisolated static let key = "cloud.chatMachines.v1"
    nonisolated static let limit = 500

    private let defaults: UserDefaults
    /// Session id → machine id, oldest first (the order evicts).
    private var entries: [(session: String, machine: String)]

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let saved = defaults.array(forKey: Self.key) as? [[String]] ?? []
        entries = saved.compactMap { $0.count == 2 && !$0[0].isEmpty && !$0[1].isEmpty ? ($0[0], $0[1]) : nil }
    }

    func machine(of session: String) -> String? {
        entries.last { $0.session == session }?.machine
    }

    func remember(session: String, machine: String) {
        guard !session.isEmpty, !machine.isEmpty else { return }
        if entries.last?.session == session, entries.last?.machine == machine { return }
        entries.removeAll { $0.session == session }
        entries.append((session, machine))
        if entries.count > Self.limit { entries.removeFirst(entries.count - Self.limit) }
        defaults.set(entries.map { [$0.session, $0.machine] }, forKey: Self.key)
    }
}
