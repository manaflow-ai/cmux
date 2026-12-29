public import AppKit
public import CmuxNextCloud
public import CmuxNextDesign
import Foundation

/// Scoped UI coordinator for single-chat and batch moves: auto-waking paused Cloud V3 machines on
/// strictly user-initiated moves, showing progress toasts, presenting turn/dirty confirmations, and
/// formatting actionable auth refusals.
@MainActor
public struct SSHChatMoveFlow: Sendable {
    public struct SingleResult: Sendable, Equatable {
        public var movedSession: String?
        public var errorMessage: String?
        public var wokePausedTarget: Bool
        public var cancelled: Bool

        public init(movedSession: String? = nil, errorMessage: String? = nil,
                    wokePausedTarget: Bool = false, cancelled: Bool = false) {
            (self.movedSession, self.errorMessage, self.wokePausedTarget, self.cancelled) =
                (movedSession, errorMessage, wokePausedTarget, cancelled)
        }
    }

    private let window: @MainActor () -> NSWindow?
    private let appOps: CloudAppOp
    private let readPeers: SSHChatMoveWake.ReadPeers
    private let waitForReconnect: SSHChatMoveWake.WaitForReconnect?

    public init(
        window: @escaping @MainActor () -> NSWindow?,
        appOps: @escaping CloudAppOp,
        readPeers: @escaping SSHChatMoveWake.ReadPeers,
        waitForReconnect: SSHChatMoveWake.WaitForReconnect? = nil
    ) {
        (self.window, self.appOps, self.readPeers, self.waitForReconnect) =
            (window, appOps, readPeers, waitForReconnect)
    }

    public func showToast(
        id: String,
        message: String,
        working: Bool,
        tone: CmuxToastTone = .neutral
    ) {
        guard let hostWindow = window() else { return }
        let toast = CmuxToast(
            id: id,
            kind: "chat.move",
            message: message,
            duration: working ? CmuxToast.untilClosed : .seconds(4),
            tone: working ? .working : tone,
            oneWindow: true,
            working: working,
            cause: .person
        )
        _ = CmuxToastCenter.shared.show(toast, in: hostWindow)
    }

    public func closeToast(id: String) {
        CmuxToastCenter.shared.close(id: id)
    }

    /// Presents the single running-turn or dirty-worktree confirmation dialog and returns updated
    /// move options, or nil when cancelled.
    public func confirm(
        code: String,
        dirty: Bool?,
        options: CloudMoveTargetRules.MoveOptions
    ) async -> CloudMoveTargetRules.MoveOptions? {
        let running = code == "running_turn"
        let buttons: [CmuxDialogButton] = running
            ? [.cancel(), .init(id: "now", title: SSHChatMoveStrings.moveNow, key: "m"),
               .init(id: "after", title: SSHChatMoveStrings.afterTurn, role: .default)]
            : [.cancel(), .init(id: "carry", title: SSHChatMoveStrings.carryChanges, role: .default)]
        let spec = CmuxDialogSpec(
            title: SSHChatMoveStrings.moveTitle,
            lines: [dirty == true ? SSHChatMoveStrings.dirty : SSHChatMoveStrings.running],
            buttons: buttons,
            identifier: "chat.move.confirm"
        )
        let scope: CmuxDialogScope = window().map(CmuxDialogScope.window) ?? .app
        let answer = await CmuxDialogCenter.shared.present(spec, in: scope)
        guard !answer.isCancel, !answer.isDismissal else { return nil }
        var confirmed = options
        confirmed.afterTurn = answer.button == "after"
        confirmed.interrupt = answer.button == "now"
        confirmed.carryChanges = dirty == true && !confirmed.leaveDirty
        return confirmed
    }

    /// Runs a single chat move: auto-wakes a paused Cloud V3 target via `cloud.machine.connect`,
    /// shows working progress toasts, prompts once for confirmation if needed, and formats failures.
    public func runSingle(
        toastID: String,
        target: String,
        initialChat: CloudMoveTargetRules.Chat,
        initialPeers: [CloudMoveTargetRules.PeerState],
        cachedCloudRegistryIDs: [String: String?],
        options: CloudMoveTargetRules.MoveOptions,
        interactive: Bool,
        refreshChatAfterWake: @escaping @MainActor () async -> CloudMoveTargetRules.Chat?,
        runMove: @escaping SSHChatBatchMove.RunOne
    ) async -> SingleResult {
        var chat = initialChat
        var peers = initialPeers
        var woke = false
        var keepToast = false
        defer {
            if interactive && !keepToast { closeToast(id: toastID) }
        }

        let pausedInfo = CloudMoveTargetRules.pausedCloudTarget(
            named: target, peers: peers, cachedCloudRegistryIDs: cachedCloudRegistryIDs
        )
        if pausedInfo.isPaused && !options.dryRun {
            if interactive {
                showToast(id: toastID, message: SSHChatMoveStrings.waking(target), working: true)
            }
            switch await SSHChatMoveWake(waitForReconnect: waitForReconnect).attach(
                target: target, cloudRegistryID: pausedInfo.cloudRegistryID,
                appOps: appOps, readPeers: readPeers
            ) {
            case .success(let refreshed):
                peers = refreshed
                woke = true
                if let updated = await refreshChatAfterWake() { chat = updated }
            case .failure:
                return SingleResult(errorMessage: SSHChatMoveStrings.wakeFailed(target))
            }
        }

        if interactive && !options.dryRun {
            showToast(id: toastID, message: SSHChatMoveStrings.moving(target), working: true)
        }

        let wirePeers = peers.map { CloudMoveTargetRules.Peer(name: $0.name, url: $0.url) }
        var outcome = await runMove(chat, target, wirePeers, options)
        if case .needsConfirmation(let code, let dirty) = outcome {
            if interactive { closeToast(id: toastID) }
            guard interactive else {
                return SingleResult(errorMessage: SSHChatMoveStrings.message(outcome, target: target), wokePausedTarget: woke)
            }
            guard let confirmed = await confirm(code: code, dirty: dirty, options: options) else {
                return SingleResult(wokePausedTarget: woke, cancelled: true)
            }
            if !options.dryRun {
                showToast(id: toastID, message: SSHChatMoveStrings.moving(target), working: true)
            }
            outcome = await runMove(chat, target, wirePeers, confirmed)
        }

        guard case .moved(let moved) = outcome else {
            return SingleResult(errorMessage: SSHChatMoveStrings.message(outcome, target: target), wokePausedTarget: woke)
        }
        keepToast = interactive && !options.dryRun
        return SingleResult(movedSession: moved, wokePausedTarget: woke)
    }

    /// Runs a workspace/pane batch move: wakes a paused Cloud V3 target once, updates progress
    /// toasts per chat, and shows a summary toast on completion.
    public func runBatch(
        items: [SSHChatBatchMove.Item],
        to target: String,
        initialPeers: [CloudMoveTargetRules.PeerState],
        options: CloudMoveTargetRules.MoveOptions = .init(),
        interactive: Bool = true,
        runMove: @escaping SSHChatBatchMove.RunOne,
        onMoved: (@MainActor (SSHChatBatchMove.MovedItem) async -> Void)? = nil
    ) async -> SSHChatBatchMove.Report {
        let toastID = "chat.move.batch"
        guard !items.isEmpty else {
            if interactive { showToast(id: toastID, message: SSHChatMoveStrings.noMovableChats, working: false) }
            return SSHChatBatchMove.Report()
        }

        var toastFinished = false
        defer {
            if interactive && !toastFinished { closeToast(id: toastID) }
        }

        let pausedInfo = CloudMoveTargetRules.pausedCloudTarget(
            named: target, peers: initialPeers, cachedCloudRegistryIDs: [:]
        )
        let cloudRegistryID = pausedInfo.cloudRegistryID
        let dryRun = options.dryRun
        let appOps = self.appOps
        let readPeers = self.readPeers
        let flow = self

        let wake: SSHChatBatchMove.Wake?
        if pausedInfo.isPaused && !dryRun {
            wake = { @Sendable () async -> Result<[CloudMoveTargetRules.Peer], SSHMoveRefusal> in
                if interactive {
                    let message = await SSHChatMoveStrings.waking(target)
                    await flow.showToast(id: toastID, message: message, working: true)
                }
                switch await SSHChatMoveWake(waitForReconnect: waitForReconnect).attach(
                    target: target, cloudRegistryID: cloudRegistryID,
                    appOps: appOps, readPeers: readPeers
                ) {
                case .success(let refreshed):
                    return .success(refreshed.map { CloudMoveTargetRules.Peer(name: $0.name, url: $0.url) })
                case .failure:
                    let message = await SSHChatMoveStrings.wakeFailed(target)
                    return .failure(SSHMoveRefusal(message: message))
                }
            }
        } else {
            wake = nil
        }

        let report = await SSHChatBatchMove().run(
            items: items,
            to: target,
            peers: initialPeers.map { CloudMoveTargetRules.Peer(name: $0.name, url: $0.url) },
            options: options,
            wake: wake,
            progress: { @Sendable current, total, _ in
                guard interactive, !dryRun else { return }
                let message = await SSHChatMoveStrings.movingBatch(current, of: total, to: target)
                await flow.showToast(id: toastID, message: message, working: true)
            },
            move: runMove
        )

        if !dryRun, let onMoved {
            for moved in report.moved { await onMoved(moved) }
        }
        if interactive && !dryRun && report.wakeError == nil && !report.moved.isEmpty {
            showToast(id: toastID, message: SSHChatMoveStrings.movedBatch(report.moved.count, of: report.attemptedCount, to: target),
                      working: false, tone: .success)
            toastFinished = true
        }
        return report
    }
}
