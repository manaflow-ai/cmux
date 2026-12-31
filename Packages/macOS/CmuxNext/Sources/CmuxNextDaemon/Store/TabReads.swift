public import CmuxNextCompat
public import CmuxNextWakeups
import Foundation

/// A read the person made on a tab (its unread notification, its Mark as Unread, an agent's mark), sent until the
/// tab's daemon answers it. The read shows at once (``TabModel/expectNotificationRead()`` and its kin) and stays while
/// the daemon is down, reconnecting or still restoring (Leo, 2026-11-09: "the other thing is that for some reason the
/// dot isn't disappearing in my case... but i guess the current nightly still hasn't fixed/restarted the service?"). A
/// daemon that is not connected, drops the connection or misses its deadline has not refused the read
/// (``PersonalWriteLedger/isUnanswered(_:)``): the write goes again, spaced by ``Backoff`` (0.25 s doubling to 5 s),
/// so it reaches the daemon within one spacing of its coming back. Only the daemon's refusal rolls the read back.
///
/// Each write stops at its answer, at a refusal, or once its read no longer stands (`stands`): the daemon's record
/// settled it (read, or a newer notification the person has not seen), the person changed it, or its daemon was
/// torn down (`alive`), which rolls it back too: the next daemon's record shows what it holds. A read also belongs to
/// the daemon it was made on (`current`): a daemon of another generation numbers
/// its notifications and surfaces anew, so the same number there may be a notification the person never saw, and a
/// removed tab's handle may be another tab's. Once `current` fails the write ends and the read rolls back: the new
/// record shows what it holds.
@MainActor public final class TabReads {
    /// Waits out one spacing between tries; tests replace it.
    public var pause: @MainActor (inout Backoff) async -> Void = { backoff in
        // concurrency-allow: an async Backoff wait suspends this task; it never blocks the main thread
        try? await backoff.wait(owner: "tab read retry")
    }

    /// The notification read being sent per tab (by tab id): its daemon generation and notification. A read of the
    /// same one stands for this one too; a write that ended (answered, refused, or no longer standing) leaves, so the
    /// next read sends again. A read on another generation takes the tab over: the old write, which a new daemon's
    /// reused numbers made look the same, neither absorbs it nor rolls it back.
    private var sending: [String: String] = [:]

    private struct MarkedUnreadDriver {
        var alive: @MainActor () -> Bool
        var current: @MainActor () -> Bool
        var write: @MainActor (Bool) async throws -> Void
    }

    private struct MarkedUnreadSlot {
        let token: UInt64
        weak var tab: TabModel?
        let task: Task<Void, Never>
        var driver: MarkedUnreadDriver
    }

    /// Active serialized `markedUnread` write loop per live `TabModel` instance, so rapid toggles
    /// send in order and never race out-of-order RPCs to the daemon.
    private var markedUnreadSlots: [ObjectIdentifier: MarkedUnreadSlot] = [:]
    private var nextMarkedUnreadSlotToken: UInt64 = 0

    public init() {}

    /// Sends `attempt` until it is answered while `stands()` holds; `refused` gets the daemon's refusal, `answered`
    /// its reply. Returns the task, which ends at the answer, the refusal or the read no longer standing.
    @discardableResult
    public func send<T: Sendable>(stands: @escaping @MainActor () -> Bool,
                                  current: @escaping @MainActor () -> Bool = { true },
                                  refused: @escaping @MainActor (any Error) -> Void,
                                  answered: @escaping @MainActor (T) -> Void = { _ in },
                                  ended: @escaping @MainActor () -> Void = {},
                                  _ attempt: @escaping @MainActor () async throws -> T) -> Task<Void, Never> {
        let pause = pause
        // task-owner: one read the person made, sent again while unanswered; ends on its answer, a refusal or the read
        // no longer standing (`stands`)
        return Task { @MainActor in
            defer { ended() }
            var backoff = Backoff(initial: .milliseconds(250), maximum: .seconds(5), jitter: 0.1)
            while stands(), !Task.isCancelled {
                guard current() else { return refused(CancellationError()) }
                do {
                    let reply = try await attempt()
                    // An answer from a daemon that is gone by now (torn down, or another generation that may number
                    // the record anew) settles nothing here: the read rolls back and the new record shows.
                    guard current() else { return stands() ? refused(CancellationError()) : () }
                    return answered(reply)
                } catch where PersonalWriteLedger.isUnanswered(error) {
                    await pause(&backoff)
                } catch {
                    if stands() { refused(error) }
                    return
                }
            }
        }
    }

    /// Reads `tab`'s unread notification: it shows read at once, and `ack` (`ack-tab-notifications` for the surface it
    /// is given) goes until answered while `alive` holds. While the daemon is down or restoring the read stays; only
    /// its refusal shows the dot again. The tree's echo settles it: read, or a newer notification, which shows (the
    /// person has not seen it) and ends this write. Nil when the tab had no unread notification to read.
    @discardableResult
    public func readNotification<T: Sendable>(of tab: TabModel, generation: DaemonGeneration? = nil,
                                              alive: @escaping @MainActor () -> Bool = { true },
                                              current: @escaping @MainActor () -> Bool = { true },
                                              answered: @escaping @MainActor (T) -> Void = { _ in },
                                              _ ack: @escaping @MainActor (SurfaceID) async throws -> T) -> Task<Void, Never>? {
        tab.expectNotificationRead()
        guard let reading = tab.readingNotification else { return nil }
        // A read of this notification already on its way stands for this one too.
        let key = "\(generation?.rawValue ?? "")#\(reading.rawValue)"
        guard sending[tab.id] != key else { return nil }
        sending[tab.id] = key
        let owns = { [weak self] in self?.sending[tab.id] == key }
        return send(stands: { tab.readingNotification == reading && owns() }, current: { alive() && current() },
                    refused: { _ in if owns() { tab.dropExpectedNotificationRead() } }, answered: answered,
                    ended: { [weak self] in if owns() { self?.sending[tab.id] = nil } }) {
            // The tab's surface as it is at this try: a daemon that came back may number it anew.
            try await ack(tab.surface)
        }
    }

    /// Sets or clears `tab`'s Mark as Unread through one serialized writer per tab: shown at once,
    /// sent in order until answered, and rolled back only on a refusal or daemon change. A newer
    /// toggle while a write is in flight supersedes it without spawning a concurrent RPC.
    @discardableResult
    public func setMarkedUnread(_ marked: Bool, of tab: TabModel, alive: @escaping @MainActor () -> Bool = { true },
                                current: @escaping @MainActor () -> Bool = { true },
                                _ write: @escaping @MainActor (Bool) async throws -> Void) -> Task<Void, Never> {
        let key = ObjectIdentifier(tab)
        let seq = tab.expectMarkedUnread(marked)
        tab.beginMarkedUnreadWrite(seq: seq)
        let driver = MarkedUnreadDriver(alive: alive, current: current, write: write)
        if var existing = markedUnreadSlots[key], existing.tab === tab {
            existing.driver = driver
            markedUnreadSlots[key] = existing
            return existing.task
        }
        nextMarkedUnreadSlotToken &+= 1
        let token = nextMarkedUnreadSlotToken
        let pause = pause
        // task-owner: markedUnreadSlots[key]; ends once the latest pending write settles, refuses, or leaves the daemon
        let task = Task { @MainActor [weak self, weak tab] in
            var settled = false
            defer {
                if self?.markedUnreadSlots[key]?.token == token {
                    self?.markedUnreadSlots[key] = nil
                    tab?.endMarkedUnreadWrites()
                }
                if !settled, let tab, let pending = tab.currentPendingMarkedUnread {
                    tab.dropExpectedMarkedUnread(pending.marked, seq: pending.seq)
                }
            }
            while let self, let tab, let pending = tab.currentPendingMarkedUnread,
                  let slot = self.markedUnreadSlots[key], slot.token == token, !Task.isCancelled {
                var backoff = Backoff(initial: .milliseconds(250), maximum: .seconds(5), jitter: 0.1)
                while tab.currentPendingMarkedUnread?.seq == pending.seq, !Task.isCancelled {
                    let activeDriver = self.markedUnreadSlots[key]?.driver ?? slot.driver
                    guard activeDriver.alive(), activeDriver.current() else {
                        tab.dropExpectedMarkedUnread(pending.marked, seq: pending.seq)
                        settled = true
                        return
                    }
                    do {
                        tab.noteMarkedUnreadSending(pending.marked)
                        defer { if tab.currentPendingMarkedUnread?.seq != pending.seq { tab.noteMarkedUnreadSending(nil) } }
                        try await activeDriver.write(pending.marked)
                        let afterDriver = self.markedUnreadSlots[key]?.driver ?? activeDriver
                        guard afterDriver.alive(), afterDriver.current() else {
                            if tab.currentPendingMarkedUnread?.seq == pending.seq {
                                tab.dropExpectedMarkedUnread(pending.marked, seq: pending.seq)
                                settled = true
                                return
                            }
                            break
                        }
                        if tab.currentPendingMarkedUnread?.seq == pending.seq {
                            tab.finishMarkedUnreadWrite(seq: pending.seq)
                            settled = true
                            return
                        }
                        break
                    } catch where PersonalWriteLedger.isUnanswered(error) {
                        await pause(&backoff)
                    } catch {
                        tab.dropExpectedMarkedUnread(pending.marked, seq: pending.seq)
                        if tab.currentPendingMarkedUnread == nil {
                            settled = true
                            return
                        }
                        break
                    }
                }
            }
        }
        markedUnreadSlots[key] = MarkedUnreadSlot(token: token, tab: tab, task: task, driver: driver)
        return task
    }

    /// Clears `tab`'s Mark as Unread the same way: shown read at once, `write` goes until answered, and only the
    /// daemon's refusal rolls it back. The record's echo of the clear ends it.
    @discardableResult
    public func clearMarkedUnread(of tab: TabModel, alive: @escaping @MainActor () -> Bool = { true },
                                  current: @escaping @MainActor () -> Bool = { true },
                                  _ write: @escaping @MainActor () async throws -> Void) -> Task<Void, Never> {
        setMarkedUnread(false, of: tab, alive: alive, current: current) { _ in try await write() }
    }

    /// Clears the agent's mark `request` on `tab` (already shown cleared, ``TabModel/expectAttentionClear()``) the same
    /// way. The clear names its request, so a newer mark the agent made meanwhile stays, shows, and ends this write.
    @discardableResult
    public func clearAttention(_ request: TabAttention, of tab: TabModel, alive: @escaping @MainActor () -> Bool = { true },
                               current: @escaping @MainActor () -> Bool = { true },
                               _ write: @escaping @MainActor () async throws -> Void) -> Task<Void, Never> {
        send(stands: { tab.expectsAttentionClear(request) }, current: { alive() && current() },
             refused: { _ in tab.dropExpectedAttentionClear(request) }, write)
    }
}

extension DaemonStore {
    /// Whether `tab` still stands for the record the person read (``TabReads``' `current`): the daemon generation the
    /// read was made on, and the tab still in the tree (a removed tab's surface may be another tab's on the next
    /// daemon).
    public func holdsRead(of tab: TabModel) -> @MainActor () -> Bool {
        let made = generation
        return { [weak self] in
            guard let self else { return false }
            return generation == made && self.tab(id: tab.id) === tab
        }
    }

    /// The transport whose tree the store shows, for a read that names one of its surfaces
    /// (``DaemonConnection/acknowledgeNotifications(of:on:)``). Before a new connection's first tree lands the store
    /// still shows the last one's, and a daemon that numbers surfaces anew may answer: the read waits, as unanswered.
    /// Nil for a connection with no stamp (the read goes on whichever transport is up).
    public func liveTreeStamp() throws -> DaemonControlStamp? {
        guard liveTreeEpoch == connectionEpoch else { throw DaemonError.notConnected }
        return sideEvents.controlStamp
    }
}
