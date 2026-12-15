import Foundation

/// A terminal session that can attach before its page exists: the attach
/// (channel, identify, attach, the Mac's replay) runs with no screen and no
/// size claim, and what it brings waits, bounded, for the page's `start`,
/// which takes it in order and goes on live. The phone's half of the Mac's
/// warm ahead (plans/cmux-next/workspace-prewarm-DESIGN.md): a finger on a
/// workspace row or a tab card starts it, so the page built after the lift
/// shows the Mac's screen in its first frames instead of a stale frame and
/// then a replay.
@MainActor
public protocol TerminalAttachAheadSession: TerminalSession {
    /// Starts the attach with no screen. `spoiled` runs (on a later main-actor
    /// turn) if what waits outgrew its bound: the session is then of no use to
    /// a page and its owner stops it. False when it cannot (already started).
    func startAhead(spoiled: @escaping @MainActor () -> Void) -> Bool
}

/// Events a session started ahead keeps for the page that adopts it: the
/// replay and any output after it, up to `byteLimit` bytes of output. Past
/// that it is spoiled: it drops what it held and keeps nothing more, and the
/// page attaches on its own as before.
public struct TerminalAheadEvents: Sendable {
    /// One screen of replay is tens of KiB; a busy agent CLI for the whole
    /// grace stays well under this. The Mac's own per-client cap is 4 MiB.
    public static let defaultByteLimit = 512 * 1024

    public let byteLimit: Int
    public private(set) var events: [TerminalSessionEvent] = []
    public private(set) var outputBytes = 0
    public private(set) var spoiled = false

    public init(byteLimit: Int = TerminalAheadEvents.defaultByteLimit) {
        self.byteLimit = max(0, byteLimit)
    }

    /// Keeps `event`. Returns true when this event spoiled it.
    public mutating func append(_ event: TerminalSessionEvent) -> Bool {
        guard !spoiled else { return false }
        if case .output(let data) = event {
            outputBytes += data.count
            if outputBytes > byteLimit {
                spoiled = true
                events = []
                outputBytes = 0
                return true
            }
        }
        events.append(event)
        return false
    }
}

/// The attaches started ahead of a page, app-wide, all bounded:
///
/// - at most `limit` at once; a new one lets the oldest go;
/// - each is let go after `grace` if no page takes it;
/// - none starts while memory is low (`memoryLow`), and a memory warning
///   (``relieve()``) lets them all go and starts none for `holdAfterWarning`;
/// - a touch that became a scroll lets go of what it started (``letGo(_:)``).
///
/// They hold no surface and are not in the warm set of shown tabs
/// (`TerminalWarmSet`): a page that takes one (``take(_:)``) adopts its
/// session and the warm set counts it from then on. Every step is driven by an
/// event (a touch, a page, a warning) or a deadline; nothing polls.
@MainActor
public final class TerminalAttachAhead<Key: Hashable & Sendable> {
    public struct Limits: Sendable {
        public var limit: Int
        public var grace: Duration
        public var holdAfterWarning: Duration

        public init(limit: Int = 3, grace: Duration = .seconds(20), holdAfterWarning: Duration = .seconds(60)) {
            self.limit = max(0, limit)
            self.grace = grace
            self.holdAfterWarning = holdAfterWarning
        }
    }

    public typealias Schedule = TerminalAheadSchedule.Run

    private struct Entry {
        let session: any TerminalAttachAheadSession
        let cancelExpiry: @MainActor () -> Void
        let serial: UInt64
    }

    public let limits: Limits
    private let schedule: Schedule
    private let memoryLow: @MainActor () -> Bool
    private var entries: [Key: Entry] = [:]
    private var serial: UInt64 = 0
    private var holdCancel: (@MainActor () -> Void)?
    /// Attaches started ahead since launch, taken by a page, and let go untaken (Debug, tests).
    public private(set) var started = 0
    public private(set) var taken = 0
    public private(set) var letGoCount = 0

    public init(limits: Limits = Limits(), memoryLow: @escaping @MainActor () -> Bool = { false },
                schedule: @escaping Schedule = TerminalAheadSchedule.task) {
        self.limits = limits
        self.memoryLow = memoryLow
        self.schedule = schedule
    }

    /// Attaches waiting for a page now.
    public var count: Int { entries.count }
    public func contains(_ key: Key) -> Bool { entries[key] != nil }
    /// A memory warning holds new attaches off now.
    public var isHeld: Bool { holdCancel != nil }

    /// Starts an attach ahead for `key` with the session `make` returns, unless
    /// one waits already, memory is short, or `make` has none. Returns whether
    /// one waits for `key` now.
    @discardableResult
    public func warm(_ key: Key, make: () -> (any TerminalSession)?) -> Bool {
        if entries[key] != nil { return true }
        guard limits.limit > 0, holdCancel == nil, !memoryLow() else { return false }
        guard let made = make() else { return false }
        guard let session = made as? any TerminalAttachAheadSession else {
            made.stop()
            return false
        }
        // Room first: the oldest waiting attach goes before a new one opens.
        while entries.count >= limits.limit, let oldest = entries.min(by: { $0.value.serial < $1.value.serial })?.key {
            letGo(oldest)
        }
        serial &+= 1
        let mine = serial
        guard session.startAhead(spoiled: { [weak self] in self?.drop(key, serial: mine) }) else {
            session.stop()
            return false
        }
        let cancel = schedule(limits.grace) { [weak self] in self?.drop(key, serial: mine) }
        entries[key] = Entry(session: session, cancelExpiry: cancel, serial: mine)
        started += 1
        return true
    }

    /// The page for `key` is being built: it adopts the session started ahead, if any.
    public func take(_ key: Key) -> (any TerminalSession)? {
        guard let entry = entries.removeValue(forKey: key) else { return nil }
        entry.cancelExpiry()
        taken += 1
        return entry.session
    }

    /// The touch that started it became a scroll, or the tab went: stop it now.
    public func letGo(_ key: Key) {
        guard let entry = entries.removeValue(forKey: key) else { return }
        entry.cancelExpiry()
        entry.session.stop()
        letGoCount += 1
    }

    /// Lets go of every waiting attach whose key matches.
    public func letGo(where matches: (Key) -> Bool) {
        for key in entries.keys.filter(matches) { letGo(key) }
    }

    /// A memory warning: every waiting attach goes, and none starts for `holdAfterWarning`.
    public func relieve() {
        letGo { _ in true }
        holdCancel?()
        holdCancel = schedule(limits.holdAfterWarning) { [weak self] in self?.holdCancel = nil }
    }

    /// Another account, or live data stopped: everything goes (the hold stays).
    public func reset() {
        letGo { _ in true }
    }

    private func drop(_ key: Key, serial: UInt64) {
        guard entries[key]?.serial == serial else { return }
        letGo(key)
    }
}

/// The deadlines of ``TerminalAttachAhead`` (its grace, its hold after a memory warning).
@MainActor
public enum TerminalAheadSchedule {
    /// Runs `work` once after `delay` unless the returned cancel runs first.
    public typealias Run = @MainActor (_ delay: Duration, _ work: @escaping @MainActor () -> Void) -> (@MainActor () -> Void)

    /// A deadline on a task (an intentional, bounded delay, not a synchronization wait).
    public static func task(_ delay: Duration, _ work: @escaping @MainActor () -> Void) -> (@MainActor () -> Void) {
        let task = Task { @MainActor in
            do { try await Task.sleep(for: delay) } catch { return }
            guard !Task.isCancelled else { return }
            work()
        }
        return { task.cancel() }
    }
}
