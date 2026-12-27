import Foundation

/// A count of handled entries includes skipped and failed workspaces. Only the
/// final migration result can confirm that everything was restored.
nonisolated struct ClassicRestoreDisplay: Equatable, Encodable, Sendable {
    let fraction: Double
    let handled: Int
    let total: Int
    let restored: Bool
    let notice: String?
}

/// Keeps Classic restore progress in the welcome and hands it to a dismissible
/// native continuation panel when the welcome closes.
@MainActor
public final class ClassicRestoreProgressCoordinator {
    private let modal: () -> SetupModalController?
    private let showPanel: (ClassicImportProgress) -> Void
    private let updatePanel: (ClassicImportProgress) -> Void
    private let dismissPanel: () -> Void
    private var progress: ClassicImportProgress?
    private var deferred: ClassicRestoreDisplay?
    public private(set) var waitingForWelcome: Bool
    /// A run is making classic's workspaces. They keep classic's order and groups meanwhile: a resumed agent that
    /// notified before its workspace was in its group moved it to the top, out of that group.
    public private(set) var isRestoring = false
    private var restoredAt: ContinuousClock.Instant?
    private let now: () -> ContinuousClock.Instant
    /// How long after a run its last rows may still reach a sidebar (a daemon round trip and a paced pass, on a busy Mac).
    static let lastRows: Duration = .seconds(10)
    /// Classic's workspaces are filling the sidebar: a run is on, or its last rows are still on their way.
    public var fillsSidebar: Bool { isRestoring || restoredAt.map { now() - $0 <= Self.lastRows } ?? false }

    public init(
        waitingForWelcome: Bool = false,
        modal: @escaping () -> SetupModalController?,
        showPanel: @escaping (ClassicImportProgress) -> Void,
        updatePanel: @escaping (ClassicImportProgress) -> Void,
        dismissPanel: @escaping () -> Void,
        now: @escaping () -> ContinuousClock.Instant = { .now }
    ) {
        self.now = now
        self.waitingForWelcome = waitingForWelcome
        self.modal = modal
        self.showPanel = showPanel
        self.updatePanel = updatePanel
        self.dismissPanel = dismissPanel
    }

    /// Runs `work`, which makes classic's workspaces, with ``isRestoring`` on. Runs never overlap (`migrateClassic`).
    public func restoring<Result>(_ work: @MainActor () async throws -> Result) async rethrows -> Result {
        isRestoring = true
        defer { (isRestoring, restoredAt) = (false, now()) }
        return try await work()
    }

    public func publish(_ update: ClassicImportProgress) {
        // The last tick precedes the ledger write, which can still fail. Keep
        // the previous count visible until finish confirms the outcome.
        guard update.total > 0, update.handled < update.total else { return }
        let pending = ClassicImportProgress(fraction: min(update.fraction, 0.99), handled: update.handled, total: update.total)
        progress = pending
        let display = ClassicRestoreDisplay(fraction: pending.fraction, handled: pending.handled,
                                            total: pending.total, restored: false, notice: nil)
        if waitingForWelcome {
            deferred = display
        } else if let modal = modal(), modal.isPresented, modal.state.upgradingClassic {
            modal.state.classicRestoreProgress = display
            dismissPanel()
        } else {
            showPanel(pending)
            updatePanel(pending)
        }
    }

    /// Return the same warning to the toast even when the welcome closed early.
    @discardableResult
    public func finish(_ outcome: ClassicMigrationOutcome?, failure: String,
                       summarize: (ClassicImportSummary) -> String) -> String? {
        let final = Self.conclusion(outcome, total: progress?.total ?? 0, failure: failure, summarize: summarize)
        progress = nil
        if waitingForWelcome {
            deferred = final
        } else if let modal = modal(), modal.isPresented, modal.state.upgradingClassic {
            modal.state.classicRestoreProgress = final
        }
        dismissPanel()
        return final?.notice
    }

    static func conclusion(_ outcome: ClassicMigrationOutcome?, total: Int, failure: String,
                           summarize: (ClassicImportSummary) -> String) -> ClassicRestoreDisplay? {
        func warning(_ notice: String) -> ClassicRestoreDisplay {
            ClassicRestoreDisplay(fraction: 0, handled: outcome?.opened.count ?? 0, total: total, restored: false, notice: notice)
        }
        guard let outcome else { return warning(failure) }
        let summary = outcome.summary
        let skipped = summary.leftCloudVMs || summary.leftSSH || summary.leftSSHScrollback || summary.leftTabs
        if !outcome.failures.isEmpty {
            return warning(skipped ? failure + " " + summarize(summary) : failure)
        }
        if skipped { return warning(summarize(summary)) }
        if outcome.decision?.reason == "classic_running" { return warning(outcome.notice ?? failure) }
        guard total > 0 else { return nil }
        guard outcome.confirmed, outcome.opened.count == total else { return warning(failure) }
        return ClassicRestoreDisplay(fraction: 1, handled: total, total: total, restored: true, notice: nil)
    }

    /// A silent update may have finished the restore before the user returns.
    public func welcomeDidOpen(in state: SetupModalState) {
        guard waitingForWelcome else { return }
        waitingForWelcome = false
        state.classicRestoreProgress = deferred
        deferred = nil
    }

    public func modalDidClose() {
        guard !waitingForWelcome, let progress else { return }
        showPanel(progress)
        updatePanel(progress)
    }
}
