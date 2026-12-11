public import CmuxNextActions
public import CmuxNextDaemon
public import Foundation
import os

/// Each window's first workspace of a Space while its create runs on a remote computer (``RemoteSpaceCoordinator``'s
/// ``RemoteSpaceCoordinator/firstWorkspaces``): made while the window showed none of the Space (entering it, the host's
/// ready, a new workspace there), and the create can sit out a link drop and land after the reconnect. One act makes
/// one workspace (R5-R8 in scripts/cmux-next/remote-space-ssh-live.py): the first plain new workspace asked for in that
/// window meanwhile takes the one the window started itself (``take(of:window:stillShown:show:listed:again:)``), and the host's
/// ready waits for any of them (``ifFailed(of:window:then:)``).
///
/// A record's life cycle (``Phase``), each transition in one method:
///
///     starting(takeable) --take--> taken
///     starting | taken --closed(key:)--> closing          a close pressed on its create; never taken after, and a
///                                                         new workspace's create or the window's next start replaces it
///     any --its create ends (ended)--> landing(id, takeable) made, and its window still waits for it
///                                    | gone               failed, closed, or made and listed (or its claim went)
///     landing(id, takeable) --take--> landing(id, false)   the act shows that workspace once it lists
///     landing(id) --claimsChanged(awaits:)--> gone        the window lists it, or its claim went (a failure, a close,
///                                                         a workspace closed on its host before this Mac listed it)
///
/// A take answers only once the store lists the workspace it took (``land(_:in:stillShown:show:listed:again:)``): its
/// claim gone unlisted runs the act again, so a take never answers success for a window left empty.
@MainActor
public final class FirstWorkspaces {
    /// How a first workspace's create ended, as its taker and the host's ready read it. `closed(byPress: true)`: a close
    /// was pressed on it (``closed(key:)``), whatever the lane returned; false: its create was cancelled otherwise.
    private enum End {
        case made(String), failed(ActionWorkFailure), closed(byPress: Bool)

        var logged: String {
            switch self {
            case .made(let id): "made \(id)"
            case .failed: "failed"
            case .closed(let byPress): byPress ? "closed by a press" : "cancelled"
            }
        }
    }

    private enum Phase: Equatable {
        /// Its create runs. `takeable`: the window started it itself (``start(space:windowID:on:reason:start:)``); a person's or
        /// a script's own new workspace (``create(of:window:on:_:)``) is theirs and only holds off the ready.
        case starting(takeable: Bool)
        /// A new workspace took it (``take(of:window:stillShown:show:listed:again:)``): that act's result.
        case taken
        /// A close was pressed on it: nobody takes it; a new workspace in the window makes its own and replaces it.
        case closing
        /// Made; the window waits for the store to list it. `takeable`: started by the window and not taken yet.
        case landing(String, takeable: Bool)
    }

    private struct Slot: Hashable {
        let space: ProfileID
        var windowID: String
    }

    private struct Record {
        /// Its create's key (a window-started one; nil for a new workspace's own create, which no close names here).
        let key: String?
        let run: UUID
        let ended: Task<End, Never>
        var phase: Phase
    }

    private var records: [Slot: Record] = [:]
    /// Runs whose create a close was pressed on (``closed(key:)``), read once when they end.
    private var pressedCloses: Set<UUID> = []
    /// Whether window `$1` still waits for workspace `$0` (`WindowManager.claims`, ``claimsChanged(awaits:)``).
    private var awaits: @MainActor (String, String) -> Bool = { _, _ in false }
    /// Takes waiting for a window's claim of a workspace to end (``land(_:in:stillShown:show:listed:again:)``).
    private var watches: [Watch: [AsyncStream<String>.Continuation]] = [:]
    /// Taken workspaces a close was pressed on while their take waited: that take answers nothing more.
    private var pressedLandings: Set<String> = []
    private let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "first-workspace")

    private struct Watch: Hashable {
        let id: String
        var windowID: String
        let space: ProfileID
    }

    public init() {}

    /// Starts the first workspace of `space` in window `windowID` (`start(key)` claims a workspace of that key, or of its
    /// own key for nil, and returns its create): the window entered the Space while it showed none, or its host came up
    /// for it. While one is on its way there, a second is never started (the window left the Space and came back, or the
    /// host's ready came meanwhile).
    public func start(space: ProfileID, windowID: String, on daemon: DaemonService, reason: String,
                      start: (WorkspaceKey?) -> () async throws -> String) {
        let slot = Slot(space: space, windowID: windowID)
        guard records[slot].map({ $0.phase == .closing }) ?? true else {
            return logger.info("start (\(reason, privacy: .public)) skipped: one is on its way space=\(space.rawValue, privacy: .public) window=\(windowID, privacy: .public)")
        }
        let key = daemon.isLocal ? nil : WorkspaceKey.generate()
        logger.info("start (\(reason, privacy: .public)) space=\(space.rawValue, privacy: .public) window=\(windowID, privacy: .public) key=\(key?.rawValue ?? "-", privacy: .public)")
        let create = kept(slot, key: key?.rawValue, on: daemon, phase: .starting(takeable: true), start(key))
        Task { _ = try? await create() } // task-owner: the create's own deadlines bound it; a failure releases the window's claim
    }

    /// `create`, a new workspace of `space` in window `window` (nil `space`: the window shows one of it already), kept
    /// until it ends as that window's first workspace of the Space when it runs on a remote computer, unless one is on
    /// its way there already (one a close was pressed on gives way to it).
    public func create(of space: ProfileID?, window: String?, on daemon: DaemonService?,
                       _ create: @escaping () async throws -> String) -> () async throws -> String {
        guard let space, let window, let daemon else { return create }
        let slot = Slot(space: space, windowID: window)
        guard records[slot].map({ $0.phase == .closing }) ?? true else { return create }
        if !daemon.isLocal { logger.info("new workspace kept as first space=\(space.rawValue, privacy: .public) window=\(window, privacy: .public)") }
        return kept(slot, key: nil, on: daemon, phase: .starting(takeable: false), create)
    }

    /// The host's ready while a first workspace of `space` is on its way to window `windowID`: `then` (a re-check that
    /// makes one) runs only if that create failed. One that was made is the Space's first (still arriving, or closed by
    /// the person); one a close cancelled was the person's act. False when none is on its way.
    public func ifFailed(of space: ProfileID, window windowID: String, then: @escaping @MainActor () -> Void) -> Bool {
        guard let first = records[Slot(space: space, windowID: windowID)] else { return false }
        Task { if case .failed = await first.ended.value { then() } } // task-owner: ends with that create (its own deadlines bound it)
        return true
    }

    /// A plain new workspace in window `windowID` while `space` shows none there and the window's own first one is on its
    /// way: that one, never a second (`starting(takeable: true)` -> `taken`). Once it ends: made, it `show`s it while
    /// `stillShown(window)` (the window, under its id then, still shows the Space); a close pressed on it after the take was the person's own, so
    /// nothing more. Else (it failed, was cancelled, or made a workspace `show` finds neither listed nor waited for) the
    /// act makes its own: `again` (the new workspace itself, in the window and the Space it was asked for) runs, and the
    /// take answers its first failure. Nil: none to take.
    public func take(of space: ProfileID, window windowID: String, stillShown: @escaping @MainActor (String) -> Bool,
                     show: @escaping @MainActor (String) -> Bool, listed: @escaping @MainActor (String) -> Bool,
                     again: @escaping @MainActor () -> [ActionWork]) -> ActionWork? {
        let slot = Slot(space: space, windowID: windowID)
        guard let first = records[slot] else { return nil }
        switch first.phase {
        case .starting(takeable: true): records[slot]?.phase = .taken
        case .landing(let id, takeable: true): // made already, not listed yet: that one
            records[slot]?.phase = .landing(id, takeable: false)
            logger.info("take of landing id=\(id, privacy: .public) window=\(windowID, privacy: .public)")
            return Task { [weak self] in await self?.land(id, in: windowID, of: space, stillShown: stillShown, show: show, listed: listed, again: again) }
        case .starting(takeable: false), .taken, .closing, .landing(_, takeable: false): return nil
        }
        logger.info("take of starting space=\(space.rawValue, privacy: .public) window=\(windowID, privacy: .public)")
        return Task { [weak self] () -> ActionWorkFailure? in
            switch await first.ended.value {
            case .closed(byPress: true): return nil
            case .made(let id): return await self?.land(id, in: windowID, of: space, stillShown: stillShown, show: show, listed: listed, again: again)
            case .closed(byPress: false), .failed: return await Self.failure(of: again())
            }
        }
    }

    /// The taken workspace `id` of `space` lands in window `windowID`: shown (``take(of:window:stillShown:show:listed:again:)``'s
    /// `show`), and the take answers once the window's claim of it ends. Listed then: done. Gone unlisted (its create
    /// failed, or its host closed it before this Mac listed it): the act runs `again`, unless a close was pressed on it or
    /// the window left the Space. One `show` refuses (neither listed nor waited for) runs `again` at once.
    private func land(_ id: String, in windowID: String, of space: ProfileID, stillShown: @MainActor (String) -> Bool, show: @MainActor (String) -> Bool,
                      listed: @MainActor (String) -> Bool, again: @MainActor () -> [ActionWork]) async -> ActionWorkFailure? {
        guard stillShown(windowID) else { return nil }
        let shown = show(id)
        var window = windowID
        if shown, awaits(id, windowID) { window = await claimEnds(id, in: windowID, of: space) }
        let pressed = pressedLandings.remove(id) != nil, isListed = listed(id)
        logger.info("take landed id=\(id, privacy: .public) listed=\(isListed, privacy: .public) pressed=\(pressed, privacy: .public)")
        if shown && isListed || pressed || !stillShown(window) { return nil }
        return await Self.failure(of: again())
    }

    /// Waits until window `windowID` no longer waits for workspace `id` (``claimsChanged(awaits:)``: listed, or its claim
    /// went) or `space` is forgotten, and returns the window's id then (``windowRenamed(from:to:)``). Event driven, no clock.
    private func claimEnds(_ id: String, in windowID: String, of space: ProfileID) async -> String {
        let (ended, end) = AsyncStream<String>.makeStream(bufferingPolicy: .bufferingNewest(1))
        watches[Watch(id: id, windowID: windowID, space: space), default: []].append(end)
        for await window in ended { return window }
        return windowID
    }

    /// Ends `watch`'s waits, each answered with the watch's window id.
    private func finish(_ watch: Watch) {
        watches.removeValue(forKey: watch)?.forEach { $0.yield(watch.windowID); $0.finish() }
    }

    /// The first failure of `work` (an act run again), nil when all of it succeeded.
    private static func failure(of work: [ActionWork]) async -> ActionWorkFailure? {
        for task in work { if let failure = await task.value { return failure } }
        return nil
    }

    /// A close was pressed on the create of key `key` (Cmd-W while it is on its way, `WorkspaceLanes.closeNewestCreate`):
    /// its record becomes `closing`, so no new workspace takes it.
    public func closed(key: String) {
        if watches.keys.contains(where: { $0.id == key }) { pressedLandings.insert(key) }
        guard let found = records.first(where: { $0.value.key == key }) else { return }
        switch found.value.phase {
        case .starting, .taken: records[found.key]?.phase = .closing; pressedCloses.insert(found.value.run)
        case .landing(let id, takeable: false): pressedLandings.insert(id) // taken (a keyed record is the window's own): its take may not wait yet
        case .closing, .landing: break
        }
    }

    /// The windows' claims changed (`WindowManager.claims`; `awaits(id, window)` reads them): a `landing` record whose
    /// workspace its window no longer waits for goes, in the same turn as that change.
    public func claimsChanged(awaits: @escaping @MainActor (String, String) -> Bool) {
        self.awaits = awaits
        for (slot, record) in records { if case .landing(let id, _) = record.phase, !awaits(id, slot.windowID) { records[slot] = nil } }
        for watch in watches.keys where !awaits(watch.id, watch.windowID) { finish(watch) }
    }

    /// Window `old` took the id `new` (the launch window adopted its saved window's): its records go with it.
    public func windowRenamed(from old: String, to new: String) {
        for (slot, record) in records where slot.windowID == old {
            records[slot] = nil
            records[Slot(space: slot.space, windowID: new)] = record
        }
        for (watch, ends) in watches where watch.windowID == old {
            watches[watch] = nil
            watches[Watch(id: watch.id, windowID: new, space: watch.space), default: []] += ends
        }
    }

    /// Logs the host's ready for window `window` (``RemoteSpaceCoordinator``): whether it may make a first workspace.
    public func noteReady(space: ProfileID, window: String?, makesWorkspace: Bool) {
        logger.info("host ready space=\(space.rawValue, privacy: .public) window=\(window ?? "-", privacy: .public) makes=\(makesWorkspace, privacy: .public)")
    }

    /// Forgets `space`'s records (it was deleted or bound to This Mac); a take waiting there answers now.
    public func forget(_ space: ProfileID) {
        records = records.filter { $0.key.space != space }
        for watch in watches.keys where watch.space == space { finish(watch) }
    }

    private func kept(_ slot: Slot, key: String?, on daemon: DaemonService, phase: Phase,
                      _ create: @escaping () async throws -> String) -> () async throws -> String {
        guard !daemon.isLocal else { return create }
        let run = UUID(), (ended, end) = AsyncStream<End>.makeStream(bufferingPolicy: .bufferingNewest(1))
        // task-owner: ends with the create.
        records[slot] = Record(key: key, run: run, ended: Task { for await made in ended { return made }; return .failed("new workspace") }, phase: phase)
        return { [weak self] in
            var result = End.failed("new workspace")
            defer { end.yield(self?.ended(run, result) ?? result); end.finish() }
            do {
                let id = try await create()
                result = .made(id)
                return id
            } catch is CancellationError {
                result = .closed(byPress: false)
                throw CancellationError()
            } catch {
                result = .failed(ActionWorkFailure("new workspace", error))
                throw error
            }
        }
    }

    /// Run `run`'s create ended with `raw`: what its taker and the ready read (a close pressed on it makes it
    /// `closed(byPress: true)`), and its record becomes `landing` while its window waits for the workspace, else goes.
    private func ended(_ run: UUID, _ raw: End) -> End {
        let end: End = pressedCloses.remove(run) != nil ? .closed(byPress: true) : raw
        guard let current = records.first(where: { $0.value.run == run })?.key else { return end } // replaced or forgotten
        if case .made(let id) = end, awaits(id, current.windowID) {
            let takeable = records[current]?.phase == .starting(takeable: true)
            records[current]?.phase = .landing(id, takeable: takeable)
        } else { records[current] = nil }
        logger.info("ended \(end.logged, privacy: .public) window=\(current.windowID, privacy: .public) kept=\(self.records[current] != nil, privacy: .public)")
        return end
    }
}
