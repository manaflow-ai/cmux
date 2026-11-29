public import Foundation
public import OSLog
import CmuxNextWakeups

/// Who in this app may hold a Cloud machine's desktop host (cmux issue 66880).
///
/// The machine's `cmux-rd` host on its systemd socket serves one viewer at a time, in the order they
/// connected (cmux-rd-host `host.rs`, `run_systemd`): a second viewer of the same machine waits, with
/// its hello unread, until the first one's session ends. The app watches one machine from several
/// places (the Chief chat's popup, the profile's Computer tab, the Cloud Machine desktop tab and its
/// session kept through a short hide), so whichever opened second sat on "Connecting…" for as long
/// as the first one streamed. Here each machine has one holder: an open desktop tab first (the person
/// asked for that view; a watcher has polled stills to fall back on), else the newest watcher. Every
/// other watcher lets go of the host until it is its turn again.
@MainActor
public final class RemoteDesktopHostLeases {
    static let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "chief.computer")

    /// One watcher of a machine: told whether it holds the host now.
    public final class Watcher {
        public let machine: String
        fileprivate let hold: (Bool) -> Void
        fileprivate(set) public var holds = false

        fileprivate init(machine: String, hold: @escaping (Bool) -> Void) {
            self.machine = machine
            self.hold = hold
        }
    }

    /// Open desktop-tab links per machine (each dial of a tab's session, from its start to its close).
    private var tabLinks: [String: Int] = [:]
    /// Watchers per machine, oldest first.
    private var watchers: [String: [Watcher]] = [:]

    public init() {}

    /// Which watcher of `count` (oldest first) holds the host while `tabLinks` desktop-tab links are
    /// open; nil for none.
    public nonisolated static func holder(tabLinks: Int, watchers count: Int) -> Int? {
        tabLinks > 0 || count == 0 ? nil : count - 1
    }

    /// A watcher of `machine`, which starts not holding the host; `hold` runs with true when it may
    /// stream (at once, before this returns, when it is the holder) and false when it must let go.
    /// End it with ``remove(_:)``.
    public func add(machine: String, hold: @escaping (Bool) -> Void) -> Watcher {
        let watcher = Watcher(machine: Self.key(machine), hold: hold)
        watchers[watcher.machine, default: []].append(watcher)
        settle(watcher.machine, reason: "a watcher opened")
        return watcher
    }

    public func remove(_ watcher: Watcher) {
        guard var list = watchers[watcher.machine], let index = list.firstIndex(where: { $0 === watcher }) else { return }
        list.remove(at: index)
        watchers[watcher.machine] = list.isEmpty ? nil : list
        watcher.holds = false
        settle(watcher.machine, reason: "a watcher closed")
    }

    /// A desktop tab's hold on `machine`'s host, for its carrier (``RemoteRdStreamCarrier/init(holding:reportingOpen:)``):
    /// each session holds it from before its dial to its end.
    public nonisolated func link(machine: String) -> TabLink { TabLink(leases: self, machine: machine) }

    /// One desktop tab's sessions of a machine, as their carrier opens and ends them.
    public nonisolated struct TabLink: Sendable {
        let leases: RemoteDesktopHostLeases
        let machine: String

        /// Before the dial: every watcher lets go first, so the host serves this session next.
        func opened() async { await leases.tabLinkOpened(machine: machine) }

        /// The session's path ended (a failed dial, the host's end, this side's close).
        func closed() {
            let (leases, machine) = (leases, machine)
            MainDelivery().run { leases.tabLinkClosed(machine: machine) }
        }
    }

    /// A desktop tab of `machine` starts dialing its host: every watcher lets go first.
    public func tabLinkOpened(machine: String) {
        let key = Self.key(machine)
        tabLinks[key, default: 0] += 1
        settle(key, reason: "the desktop tab connects")
    }

    /// That dial's link closed (or never opened).
    public func tabLinkClosed(machine: String) {
        let key = Self.key(machine)
        guard let open = tabLinks[key] else { return }
        tabLinks[key] = open > 1 ? open - 1 : nil
        settle(key, reason: "the desktop tab's session ended")
    }

    /// The host's holder for `machine` now (tests, diagnostics): "tab", "watcher <n>" or "none".
    public func holderDescription(machine: String) -> String {
        let key = Self.key(machine)
        if (tabLinks[key] ?? 0) > 0 { return "tab" }
        return Self.holder(tabLinks: 0, watchers: watchers[key]?.count ?? 0).map { "watcher \($0)" } ?? "none"
    }

    private func settle(_ machine: String, reason: String) {
        let list = watchers[machine] ?? []
        let holder = Self.holder(tabLinks: tabLinks[machine] ?? 0, watchers: list.count)
        for (index, watcher) in list.enumerated() {
            let holds = index == holder
            guard holds != watcher.holds else { continue }
            watcher.holds = holds
            Self.logger.notice("computer live: \(holds ? "holds" : "lets go of", privacy: .public) the desktop host (\(reason, privacy: .public))")
            watcher.hold(holds)
        }
    }

    private static func key(_ machine: String) -> String { machine.lowercased() }
}
