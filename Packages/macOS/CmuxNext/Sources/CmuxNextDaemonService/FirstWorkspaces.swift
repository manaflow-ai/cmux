public import CmuxNextActions
public import CmuxNextDaemon
public import CmuxNextLayout
public import Foundation

/// Each window's first workspace of a Space while its create runs on a remote computer (``RemoteSpaceCoordinator``'s
/// ``RemoteSpaceCoordinator/firstWorkspaces``): made while the window showed none of the Space (entering it, the host's
/// ready, a new workspace there), and the create can sit out a link drop and land after the reconnect. One act makes
/// one workspace (R5-R7 in scripts/cmux-next/remote-space-ssh-live.py): the first plain new workspace asked for in that
/// window meanwhile takes the one the window started itself (``take(of:window:stillShown:show:again:)``), and the host's
/// ready waits for any of them (``ifFailed(of:window:then:)``). A record stays until the window lists its workspace
/// (``claimsChanged(awaits:)``), its create failed, or a close cancelled it.
@MainActor
public final class FirstWorkspaces {
    /// How a first workspace's create ended: its id, its failure, or a close that cancelled it before it started.
    private enum End { case made(String), failed(ActionWorkFailure), closed }

    private struct Slot: Hashable {
        let space: ProfileID
        let windowID: String
    }

    /// `takeable`: the window started it itself (``start(space:windowID:on:start:)``) and no new workspace took it yet. A
    /// person's or a script's own new workspace (``create(of:window:on:_:)``) is theirs: it only holds off the ready.
    private struct Record {
        let ended: Task<End, Never>
        let run: UUID
        var takeable: Bool
        /// The workspace its create made while the window still waits for it (the store does not list it yet).
        var landing: String?
    }

    private var records: [Slot: Record] = [:]
    /// Whether window `$1` still waits for workspace `$0` (`WindowManager.claims`, ``claimsChanged(awaits:)``).
    private var awaits: @MainActor (String, String) -> Bool = { _, _ in false }

    public init() {}

    /// Starts the first workspace of `space` in window `windowID` (`start` claims it and returns its create): the window
    /// entered the Space while it showed none, or its host came up for it. While one is on its way there, a second is
    /// never started (the window left the Space and came back, or the host's ready came meanwhile).
    public func start(space: ProfileID, windowID: String, on daemon: DaemonService, start: () -> () async throws -> String) {
        guard records[Slot(space: space, windowID: windowID)] == nil else { return }
        let create = kept(Slot(space: space, windowID: windowID), on: daemon, takeable: true, start())
        Task { _ = try? await create() } // task-owner: the create's own deadlines bound it; a failure releases the window's claim
    }

    /// `create`, a new workspace of `space` in window `window` (nil `space`: the window shows one of it already), kept
    /// until it ends as that window's first workspace of the Space when it runs on a remote computer, unless one is on
    /// its way there already. Never taken by a later new workspace: it is the asker's own.
    public func create(of space: ProfileID?, window: String?, on daemon: DaemonService?,
                       _ create: @escaping () async throws -> String) -> () async throws -> String {
        guard let space, let window, let daemon, records[Slot(space: space, windowID: window)] == nil else { return create }
        return kept(Slot(space: space, windowID: window), on: daemon, takeable: false, create)
    }

    /// The host's ready while a first workspace of `space` is on its way to window `windowID`: `then` (a re-check that
    /// makes one) runs only if that create failed. One that was made is the Space's first (still arriving, or closed
    /// by the person); one a close cancelled was the person's act. False when none is on its way.
    public func ifFailed(of space: ProfileID, window windowID: String, then: @escaping @MainActor () -> Void) -> Bool {
        guard let first = records[Slot(space: space, windowID: windowID)] else { return false }
        Task { if case .failed = await first.ended.value { then() } } // task-owner: ends with that create (its own deadlines bound it)
        return true
    }

    /// A plain new workspace in window `windowID` while `space` shows none there and the window's own first one is on
    /// its way: that one, never a second. Only one new workspace takes it. Once it ends, while `stillShown()` (the window
    /// still shows the Space), it `show`s it, or, if it failed, runs `again` (the new workspace itself) and answers its
    /// failure. A failure after the window left the Space (its failed claim gave the window back its earlier Space) is
    /// the answer itself: the act is never silent. Nil: none to take.
    public func take(of space: ProfileID, window windowID: String, stillShown: @escaping @MainActor () -> Bool,
                     show: @escaping @MainActor (String) -> Void, again: @escaping @MainActor () -> [ActionWork]) -> ActionWork? {
        let slot = Slot(space: space, windowID: windowID)
        guard let first = records[slot], first.takeable else { return nil }
        records[slot]?.takeable = false
        return Task { () -> ActionWorkFailure? in
            switch await first.ended.value {
            case .made(let id): if stillShown() { show(id) }
            case .failed(let failure):
                guard stillShown() else { return failure }
                for work in again() { if let failure = await work.value { return failure } }
            case .closed: break
            }
            return nil
        }
    }

    /// The windows' claims changed (`WindowManager.claims`; `awaits(id, window)` reads them): a record whose workspace
    /// its window no longer waits for (the window lists it now, or its claim went with a failure or a close) goes, in
    /// the same turn as that change.
    public func claimsChanged(awaits: @escaping @MainActor (String, String) -> Bool) {
        self.awaits = awaits
        for (slot, record) in records { if let id = record.landing, !awaits(id, slot.windowID) { records[slot] = nil } }
    }

    /// Forgets `space`'s records (it was deleted or bound to This Mac).
    public func forget(_ space: ProfileID) {
        records = records.filter { $0.key.space != space }
    }

    private func kept(_ slot: Slot, on daemon: DaemonService, takeable: Bool,
                      _ create: @escaping () async throws -> String) -> () async throws -> String {
        guard !daemon.isLocal else { return create }
        let run = UUID(), (ended, end) = AsyncStream<End>.makeStream(bufferingPolicy: .bufferingNewest(1))
        records[slot] = Record(ended: Task { for await made in ended { return made }; return .failed("new workspace") }, run: run, takeable: takeable) // task-owner: ends with the create
        return { [weak self] in
            var result = End.failed("new workspace")
            defer { end.yield(result); end.finish(); self?.ended(slot, run, result) }
            do {
                let id = try await create()
                result = .made(id)
                return id
            } catch is CancellationError {
                result = .closed
                throw CancellationError()
            } catch {
                result = .failed(ActionWorkFailure("new workspace", error))
                throw error
            }
        }
    }

    /// Run `run`'s create ended: its record goes, unless it made a workspace its window still waits for (that stays
    /// recorded until the window lists it, ``claimsChanged(awaits:)``).
    private func ended(_ slot: Slot, _ run: UUID, _ result: End) {
        guard records[slot]?.run == run else { return }
        if case .made(let id) = result, awaits(id, slot.windowID) { records[slot]?.landing = id } else { records[slot] = nil }
    }
}
