public import AppKit
public import CmuxNextAgentActivity
public import CmuxNextBridge
public import CmuxNextDesign
public import CmuxNextSidebar
public import Foundation
import os

extension AgentPriorityChats {
    private static let triageLogger = Logger(subsystem: "com.cmuxterm.app.next", category: "sidebar.priority.triage")

    /// Snoozes `id` using `choice` (1h, tonight, tomorrow, next week, until-needed, or custom date):
    /// applies optimistically in local marks and persists to the owning acpmux daemon via `_acpmux/snooze`.
    @discardableResult
    public func snooze(_ id: String, choice: SnoozeChoice, now: Date = Date()) -> Bool {
        guard let lane = lane(id) else { return false }
        let target = choice.resolve(now: now)
        marks.snooze(lane, target: target)
        if let socketPath = socketPath(of: id), let snoozeRequest {
            // task-owner: one snooze RPC; ends when acpmux answers or its deadline passes
            Task {
                do { try await snoozeRequest(socketPath, id, target) } catch {
                    Self.triageLogger.error("priority snooze failed: \(String(describing: error), privacy: .public)")
                }
            }
        }
        return true
    }

    /// Wakes a snoozed chat immediately and clears its snooze tags in acpmux.
    @discardableResult
    public func wake(_ id: String, now: Date = Date()) -> Bool {
        guard isSnoozed(id, now: now) else { return false }
        marks.wake(id)
        let owner = socketPath(of: id)
        let sockets = owner.map { [$0] } ?? stores.compactMap(\.socketPath)
        guard !sockets.isEmpty, let snoozeRequest else { return true }
        let marks = marks
        // task-owner: one unsnooze RPC per watched acpmux at most
        Task {
            for socket in sockets {
                do {
                    try await snoozeRequest(socket, id, nil)
                    marks.clearWoken(id)
                    return
                } catch {}
            }
            marks.clearWoken(id)
        }
        return true
    }

    /// Whether `id` is currently snoozed (locally or in acpmux).
    public func isSnoozed(_ id: String, now: Date = Date()) -> Bool {
        guard let lane = lane(id), !isArchived(id) else { return false }
        return marks.state.isLaneSnoozed(lane, now: now)
    }

    /// The snoozed chats (excluding archived/done chats), soonest wake deadline first (`untilNeeded` last).
    public func snoozedEntries(snapshot: Snapshot? = nil, now: Date = Date()) -> [SidebarSnoozedChat] {
        let lanes = (snapshot ?? self.snapshot()).lanes
        let archived = archivedChats
        return lanes.compactMap { lane -> SidebarSnoozedChat? in
            guard !archived.contains(lane.id), !marks.state.archived.contains(lane.id),
                  marks.state.isLaneSnoozed(lane, now: now) else { return nil }
            let local = marks.state.snoozed[lane.id]
            let untilNeeded = local?.untilNeeded ?? lane.snoozedUntilNeeded
            let until: Date? = untilNeeded ? nil : (local?.until ?? lane.snoozedUntil)
            return SidebarSnoozedChat(id: lane.id, title: lane.title, project: lane.project,
                                      until: until, untilNeeded: untilNeeded)
        }.sorted { a, b in
            if a.untilNeeded != b.untilNeeded { return !a.untilNeeded }
            let da = a.until ?? .distantFuture, db = b.until ?? .distantFuture
            if da != db { return da < db }
            return a.title.localizedStandardCompare(b.title) == .orderedAscending
        }
    }

    /// Whether `id` is settled (Done fold).
    public func isSettled(_ id: String) -> Bool { archivedChats.isSettled(id) }

    /// Whether `id` currently has Never Auto-Settle enabled.
    public func isNeverSettle(_ id: String) -> Bool {
        if let override = marks.state.neverSettle[id] { return override }
        return lane(id)?.neverSettle ?? false
    }

    /// Settles (marks done) a chat: hides it from active rows, moves it to Done, clears snooze, and
    /// calls `_acpmux/settle {settled: true}`. Rolls back on error.
    @discardableResult
    public func settle(_ id: String) -> Bool {
        guard let store = stores.first(where: { $0.lanes[id] != nil }), let socketPath = store.socketPath,
              let lane = store.lanes[id] else { return false }
        let previousSnooze = marks.state.snoozed[id]
        marks.wake(id)
        marks.clearWoken(id)
        marks.archive(id)
        let listed = archivedChats.byID[id]
        archivedChats.set(id, AgentTurnStateStore.ArchivedChat(
            id: id, title: lane.title, cwd: lane.cwd,
            archivedAtMs: UInt64(max(0, Date().timeIntervalSince1970 * 1000)),
            settledReason: "manual"
        ))
        let settleRPC = settleRequest, marks = marks, archived = archivedChats
        // task-owner: one settle RPC; ends when acpmux answers or its deadline passes
        Task {
            do {
                if let settleRPC { try await settleRPC(socketPath, id, true) }
            } catch {
                Self.triageLogger.error("priority settle failed: \(String(describing: error), privacy: .public)")
                marks.unarchive(id)
                archived.set(id, listed)
                if let previousSnooze {
                    marks.snooze(lane, target: previousSnooze.untilNeeded ? .untilNeeded : .until(previousSnooze.until))
                }
            }
        }
        return true
    }

    /// Reopens a settled chat: moves it back to the active list and calls `_acpmux/settle {settled: false}`.
    @discardableResult
    public func reopen(_ id: String) -> Bool {
        guard isSettled(id) || isArchived(id) else { return false }
        let listed = archivedChats.byID[id]
        let wasMarked = marks.state.archived.contains(id)
        marks.unarchive(id)
        archivedChats.set(id, nil)
        let owner = stores.first(where: { $0.lanes[id] != nil })?.socketPath
        let sockets = owner.map { [$0] } ?? stores.compactMap(\.socketPath)
        guard !sockets.isEmpty else { return true }
        let reopenRPC = settleRequest, fallbackUnarchive = unarchiveRequest
        let marks = marks, archived = archivedChats
        // task-owner: one reopen RPC per watched acpmux at most
        Task {
            var lastError: (any Error)?
            for socket in sockets {
                do {
                    if let reopenRPC { try await reopenRPC(socket, id, false) }
                    else if let fallbackUnarchive { try await fallbackUnarchive(socket, id) }
                    return
                } catch { lastError = error }
            }
            Self.triageLogger.error("priority reopen failed: \(String(describing: lastError), privacy: .public)")
            if wasMarked { marks.archive(id) }
            if let listed, archived.byID[id] == nil { archived.set(id, listed) }
        }
        return true
    }

    /// Toggles per-chat Never Auto-Settle (`_acpmux/auto_settle`).
    @discardableResult
    public func toggleNeverSettle(_ id: String) -> Bool {
        let next = !isNeverSettle(id)
        let previous = marks.state.neverSettle[id]
        marks.setNeverSettle(id, never: next)
        let owner = socketPath(of: id)
        let sockets = owner.map { [$0] } ?? stores.compactMap(\.socketPath)
        guard !sockets.isEmpty, let autoSettleRequest else { return true }
        let marks = marks
        // task-owner: one auto_settle RPC per watched acpmux at most
        Task {
            var lastError: (any Error)?
            for socket in sockets {
                do { try await autoSettleRequest(socket, id, next); return }
                catch { lastError = error }
            }
            Self.triageLogger.error("priority auto-settle toggle failed: \(String(describing: lastError), privacy: .public)")
            marks.setNeverSettle(id, never: previous)
        }
        return true
    }

    /// The Done fold's rows: the `limit` newest settled chats.
    public func doneEntries(limit: Int) -> [SidebarArchivedChat] {
        archivedChats.newestSettled(limit: limit).map(Self.sidebarFoldChat)
    }

    /// The Archived fold's rows: plain archived chats (`settledReason == nil`).
    public func plainArchivedEntries(limit: Int) -> [SidebarArchivedChat] {
        archivedChats.newestPlainArchived(limit: limit).map(Self.sidebarFoldChat)
    }

    private static func sidebarFoldChat(_ chat: AgentTurnStateStore.ArchivedChat) -> SidebarArchivedChat {
        let folder = chat.cwd.map { ($0 as NSString).lastPathComponent }.flatMap { $0.isEmpty || $0 == "/" ? nil : $0 }
        return SidebarArchivedChat(
            id: chat.id, title: chat.title, project: folder,
            archivedAt: chat.archivedAtMs.map { Date(timeIntervalSince1970: Double($0) / 1000) },
            settledReason: chat.settledReason
        )
    }

    /// A settled chat's Undo toast id.
    public static let settledToastID = "chat-settled"
    /// A snoozed chat's Undo toast id.
    public static let snoozedToastID = "chat-snoozed"

    /// ``settle(_:)`` with an Undo toast that reopens the chat.
    @discardableResult
    public func settle(_ id: String, undo toasts: CmuxToastCenter, in window: NSWindow?, message: (String) -> String) -> Bool {
        let title = entry(id)?.title ?? lane(id)?.title ?? id
        guard settle(id) else { return false }
        toasts.showUndo(message(title), id: Self.settledToastID, in: window) { [weak self] in _ = self?.reopen(id) }
        return true
    }

    /// ``snooze(_:choice:now:)`` with an Undo toast that wakes the chat.
    @discardableResult
    public func snooze(_ id: String, choice: SnoozeChoice, now: Date = Date(),
                       undo toasts: CmuxToastCenter, in window: NSWindow?, message: (String) -> String) -> Bool {
        let title = entry(id)?.title ?? lane(id)?.title ?? id
        guard snooze(id, choice: choice, now: now) else { return false }
        toasts.showUndo(message(title), id: Self.snoozedToastID, in: window) { [weak self] in _ = self?.wake(id) }
        return true
    }
}
