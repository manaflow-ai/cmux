import Foundation

/// Messages a chat sent that the Mac had not recorded yet, kept on the phone so one is not lost
/// when the app is closed (or killed) under it.
///
/// Aziz, 2026-12-11, on sending from the phone: "it doesn't just wait for the mac to approve the
/// message". A message shows at once (`AcpmuxSessionSource.show`) and lives in the source's memory
/// until the Mac's record of it comes; before this, an app that closed in between lost its text.
/// The next time the chat opens (`AcpmuxSessionSource.resumePending`): a message the Mac did
/// record is dropped; one it did not goes again as a resend under its own prompt id (acpmux runs
/// an id once) while it is younger than `AcpmuxHub.pendingResendWindow`, and comes back to the
/// composer when older, so an agent is never started by a message from hours ago.
///
/// Text only: a message with attachments is not kept (their bytes are not written here).
public struct PendingPromptStore: Sendable {
    public struct Entry: Codable, Equatable, Sendable {
        public var promptID: String
        public var text: String
        public var steer: Bool
        public var at: Date
    }

    /// The defaults suite the messages are kept in (nil: the app's own).
    public var suite: String?
    static let key = "cmuxMobile.chat.pendingPrompts.v1"

    /// Set: the messages live in memory only (`inMemory`).
    private var memory: Memory?

    public init(suite: String? = nil) { self.suite = suite }

    /// A store that writes nothing to disk and shares nothing with another store.
    public static func inMemory() -> PendingPromptStore {
        var store = PendingPromptStore()
        store.memory = Memory()
        return store
    }

    /// The store a hub starts with: the app's defaults; in a test process, memory. Tests give
    /// every fake Mac and chat the same names, and one test's unrecorded message kept in the
    /// process's defaults was resent by the next test's chat. A test of the keeping itself sets
    /// its own suite.
    public static func appDefault() -> PendingPromptStore {
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
            || NSClassFromString("XCTestCase") != nil ? inMemory() : PendingPromptStore()
    }

    private final class Memory: @unchecked Sendable {
        private let lock = NSLock()
        private var kept: [String: [Entry]] = [:]
        func read() -> [String: [Entry]] { lock.withLock { kept } }
        func write(_ value: [String: [Entry]]) { lock.withLock { kept = value } }
    }

    private var defaults: UserDefaults { suite.flatMap { UserDefaults(suiteName: $0) } ?? .standard }

    private func all() -> [String: [Entry]] {
        if let memory { return memory.read() }
        guard let data = defaults.data(forKey: Self.key) else { return [:] }
        return (try? JSONDecoder().decode([String: [Entry]].self, from: data)) ?? [:]
    }

    /// How many messages are kept, over every chat.
    public var count: Int { all().values.reduce(0) { $0 + $1.count } }

    /// The messages kept for `chat`, oldest first.
    public func load(_ chat: String) -> [Entry] { all()[chat] ?? [] }

    public func save(_ chat: String, _ entries: [Entry]) {
        var kept = all()
        if entries.isEmpty { kept[chat] = nil } else { kept[chat] = entries }
        if let memory { return memory.write(kept) }
        if kept.isEmpty {
            defaults.removeObject(forKey: Self.key)
        } else if let data = try? JSONEncoder().encode(kept) {
            defaults.set(data, forKey: Self.key)
        }
    }
}
