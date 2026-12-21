import Foundation

/// The Live Activity push tokens the service needs to update (and start) this phone's
/// activities (PROTOCOL.md "Live Activities"). The activity controller writes them as
/// ActivityKit hands them out; the push registration reads them and sends them with the
/// phone's push registration.
public struct LiveActivityTokens: Codable, Sendable, Equatable {
    /// iOS 17.2+: lets the service start a Mac's activity when an agent needs the person
    /// and no activity runs. Lowercase hex.
    public var pushToStart: String?
    /// Mac device id → that Mac's running activity's update token (lowercase hex).
    public var activities: [String: String]

    public init(pushToStart: String? = nil, activities: [String: String] = [:]) {
        self.pushToStart = pushToStart
        self.activities = activities
    }

    public var isEmpty: Bool { pushToStart == nil && activities.isEmpty }

    public static func hex(_ token: Data) -> String {
        token.map { String(format: "%02x", $0) }.joined()
    }
}

/// The one place the tokens live in the app's process. Thread-safe; `onChange` runs after
/// every change that alters the set, on the caller's thread.
public final class LiveActivityTokenBoard: @unchecked Sendable { // crash-allow: lock-guarded
    public static let shared = LiveActivityTokenBoard()

    private let lock = NSLock()
    private var tokens = LiveActivityTokens()
    private var observers: [UUID: @Sendable (LiveActivityTokens) -> Void] = [:]

    public init() {}

    public var current: LiveActivityTokens {
        lock.lock(); defer { lock.unlock() }
        return tokens
    }

    public func setPushToStart(_ token: Data?) {
        update { $0.pushToStart = token.map(LiveActivityTokens.hex) }
    }

    public func setActivity(macID: String, token: Data?) {
        update { $0.activities[macID] = token.map(LiveActivityTokens.hex) }
    }

    public func removeActivity(macID: String) {
        update { $0.activities[macID] = nil }
    }

    /// Sign-out: nothing of the old account's activities may be sent for the next one.
    public func reset() {
        update { $0 = LiveActivityTokens() }
    }

    /// Calls `observer` after each change; keep the token to stop.
    @discardableResult
    public func observe(_ observer: @escaping @Sendable (LiveActivityTokens) -> Void) -> UUID {
        let id = UUID()
        lock.lock(); observers[id] = observer; lock.unlock()
        return id
    }

    public func stopObserving(_ id: UUID) {
        lock.lock(); observers[id] = nil; lock.unlock()
    }

    private func update(_ change: (inout LiveActivityTokens) -> Void) {
        lock.lock()
        var next = tokens
        change(&next)
        guard next != tokens else { lock.unlock(); return }
        tokens = next
        let callbacks = Array(observers.values)
        lock.unlock()
        for callback in callbacks { callback(next) }
    }
}
