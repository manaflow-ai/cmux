public import AppKit
public import CmuxNextCloud
public import CmuxNextDesign
import Foundation

/// Single-chat and batch move UI orchestration: auto-waking paused Cloud V3 machines on strictly
/// user-initiated moves, showing progress toasts, presenting turn/dirty confirmations, and
/// formatting actionable auth refusals.
@MainActor
public struct SSHChatMoveFlow {
    public init() {}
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

    public static func showToast(
        id: String,
        message: String,
        working: Bool,
        tone: CmuxToastTone = .neutral,
        in window: NSWindow?
    ) {
        guard let window else { return }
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
        _ = CmuxToastCenter.shared.show(toast, in: window)
    }

    public static func closeToast(id: String) {
        CmuxToastCenter.shared.close(id: id)
    }

    /// Presents the single running-turn or dirty-worktree confirmation dialog and returns updated
    /// move options, or nil when cancelled.
    public static func confirm(
        code: String,
        dirty: Bool?,
        options: CloudMoveTargetRules.MoveOptions,
        in window: NSWindow?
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
        let scope: CmuxDialogScope = window.map(CmuxDialogScope.window) ?? .app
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
    public static func runSingle(
        toastID: String,
        target: String,
        initialChat: CloudMoveTargetRules.Chat,
        initialPeers: [CloudMoveTargetRules.PeerState],
        cachedCloudRegistryIDs: [String: String?],
        options: CloudMoveTargetRules.MoveOptions,
        interactive: Bool,
        window: @escaping @MainActor () -> NSWindow?,
        appOps: @escaping CloudAppOp,
        readPeers: @escaping SSHChatMoveWake.ReadPeers,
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
                showToast(id: toastID, message: SSHChatMoveStrings.waking(target), working: true, in: window())
            }
            switch await SSHChatMoveWake().attach(
                target: target, cloudRegistryID: pausedInfo.cloudRegistryID,
                appOps: appOps, readPeers: readPeers
            ) {
            case .success(let refreshed):
                peers = refreshed
                woke = true
                if let updated = await refreshChatAfterWake() { chat = updated }
            case .failure(let error):
                let detail = error.message.isEmpty ? nil : error.message
                return SingleResult(errorMessage: SSHChatMoveStrings.wakeFailed(target, detail: detail))
            }
        }

        if interactive && !options.dryRun {
            showToast(id: toastID, message: SSHChatMoveStrings.moving(target), working: true, in: window())
        }

        let wirePeers = peers.map { CloudMoveTargetRules.Peer(name: $0.name, url: $0.url) }
        var outcome = await runMove(chat, target, wirePeers, options)
        if case .needsConfirmation(let code, let dirty) = outcome {
            if interactive { closeToast(id: toastID) }
            guard interactive else {
                return SingleResult(errorMessage: SSHChatMoveStrings.message(outcome, target: target), wokePausedTarget: woke)
            }
            guard let confirmed = await confirm(code: code, dirty: dirty, options: options, in: window()) else {
                return SingleResult(wokePausedTarget: woke, cancelled: true)
            }
            if !options.dryRun {
                showToast(id: toastID, message: SSHChatMoveStrings.moving(target), working: true, in: window())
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
    public static func runBatch(
        items: [SSHChatBatchMove.Item],
        to target: String,
        initialPeers: [CloudMoveTargetRules.PeerState],
        options: CloudMoveTargetRules.MoveOptions = .init(),
        interactive: Bool = true,
        window: @escaping @MainActor () -> NSWindow?,
        appOps: @escaping CloudAppOp,
        readPeers: @escaping SSHChatMoveWake.ReadPeers,
        runMove: @escaping SSHChatBatchMove.RunOne,
        onMoved: (@MainActor (SSHChatBatchMove.MovedItem) async -> Void)? = nil
    ) async -> SSHChatBatchMove.Report {
        let toastID = "chat.move.batch"
        guard !items.isEmpty else {
            if interactive { showToast(id: toastID, message: SSHChatMoveStrings.noMovableChats, working: false, in: window()) }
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
        let wake: SSHChatBatchMove.Wake?
        if pausedInfo.isPaused && !dryRun {
            wake = { @Sendable () async -> Result<[CloudMoveTargetRules.Peer], SSHMoveRefusal> in
                if interactive {
                    let message = await SSHChatMoveStrings.waking(target)
                    await showToast(id: toastID, message: message, working: true, in: await window())
                }
                switch await SSHChatMoveWake().attach(
                    target: target, cloudRegistryID: cloudRegistryID,
                    appOps: appOps, readPeers: readPeers
                ) {
                case .success(let refreshed):
                    return .success(refreshed.map { CloudMoveTargetRules.Peer(name: $0.name, url: $0.url) })
                case .failure(let error):
                    let detail = error.message.isEmpty ? nil : error.message
                    let message = await SSHChatMoveStrings.wakeFailed(target, detail: detail)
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
                await showToast(id: toastID, message: message, working: true, in: await window())
            },
            move: runMove
        )

        if !options.dryRun, let onMoved {
            for moved in report.moved { await onMoved(moved) }
        }
        if interactive && !options.dryRun && report.wakeError == nil && !report.moved.isEmpty {
            showToast(id: toastID, message: SSHChatMoveStrings.movedBatch(report.moved.count, of: report.attemptedCount, to: target),
                      working: false, tone: .success, in: window())
            toastFinished = true
        }
        return report
    }
}
