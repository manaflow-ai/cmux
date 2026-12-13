import Foundation

/// The terminal tabs this phone opened lately, by their Mac's durable terminal id: what a
/// relaunch needs to attach the tab it restores before the Mac's Workspaces list is read.
///
/// A terminal session is made from the Mac's tree (`LiveCoordinator.terminalSession`): the tab's
/// surface number and its terminal's id. On a cold launch the tree comes with the whole list, so
/// the tab on screen attached only after every page of it (1,002 workspaces on a shaped pair,
/// 2026-12-13: the terminal took its first key 1.0 to 1.3 s after the list's last page, about
/// 5 s after the link was up). With the id kept here the session is made at once and attaches
/// as soon as the link serves, beside the list's read.
///
/// What is kept can be stale (the tab closed, the Mac's daemon restarted and numbered its
/// surfaces again), so it is never trusted: a session made from it asks the Mac where that
/// terminal is first (`resolve-terminal`) and attaches only when the answer is the tab's own
/// surface (`DaemonTerminalSession`, `fromKept`). Anything else waits for the list, as before.
///
/// Bounded: the newest `limit` tabs, a few hundred bytes each.
public final class KeptTerminals: @unchecked Sendable {
    public struct Entry: Codable, Equatable, Sendable {
        public var account: String
        public var mac: String
        public var tab: String
        /// The terminal's durable id (`terminal_resource_id`, else `terminal_id`).
        public var terminal: String
        /// The tab's folder when it was last listed (relative file links resolve against it).
        public var directory: String?
    }

    public static let limit = 32

    private let lock = NSLock()
    private let read: () -> [Entry]
    private let write: ([Entry]) -> Void
    private var entries: [Entry]?

    public init(load: @escaping () -> [Entry], save: @escaping ([Entry]) -> Void) {
        read = load
        write = save
    }

    /// The kept terminal of a tab, or nil.
    public func entry(account: String, macID: String, tabID: String) -> Entry? {
        lock.withLock { loaded().last { $0.account == account && $0.mac == macID && $0.tab == tabID } }
    }

    /// The tab was listed by its Mac with this terminal: kept as the newest.
    public func note(account: String, macID: String, tabID: String, terminalID: String, directory: String?) {
        let entry = Entry(account: account, mac: macID, tab: tabID, terminal: terminalID, directory: directory)
        lock.withLock {
            var all = loaded()
            if all.last == entry { return }
            all.removeAll { $0.account == account && $0.mac == macID && $0.tab == tabID }
            all.append(entry)
            if all.count > Self.limit { all.removeFirst(all.count - Self.limit) }
            entries = all
            write(all)
        }
    }

    /// The Mac no longer has that terminal on that tab.
    public func forget(account: String, macID: String, tabID: String) {
        lock.withLock {
            var all = loaded()
            let before = all.count
            all.removeAll { $0.account == account && $0.mac == macID && $0.tab == tabID }
            guard all.count != before else { return }
            entries = all
            write(all)
        }
    }

    private func loaded() -> [Entry] {
        if let entries { return entries }
        let all = read()
        entries = all
        return all
    }

    /// JSON under `key` in `defaults`.
    public convenience init(defaults: UserDefaults, key: String = "cmuxMobile.keptTerminals") {
        self.init(
            load: { defaults.data(forKey: key).flatMap { try? JSONDecoder().decode([Entry].self, from: $0) } ?? [] },
            save: { entries in
                if let data = try? JSONEncoder().encode(entries) { defaults.set(data, forKey: key) }
            }
        )
    }

    /// The app's store: survives relaunches.
    public static let standard = KeptTerminals(defaults: .standard)

    public static func inMemory(_ initial: [Entry] = []) -> KeptTerminals {
        let box = Box(initial)
        return KeptTerminals(load: { box.value }, save: { box.value = $0 })
    }

    private final class Box: @unchecked Sendable {
        var value: [Entry]
        init(_ value: [Entry]) { self.value = value }
    }
}
