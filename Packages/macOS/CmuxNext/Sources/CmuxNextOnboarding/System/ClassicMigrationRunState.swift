public import CmuxNextDaemon
import Foundation

/// What `workspace.importClassic` opened and what it left in classic.
public struct ClassicImportSummary: Equatable, Sendable {
    public var opened = 0
    public var settingsOnly = false
    /// Cloud VM workspaces: cmux-next cannot reach a classic VM.
    public var leftCloudVMs = false
    /// SSH workspaces whose host did not connect.
    public var leftSSH = false
    /// Scrollback of SSH terminals: their shells run on the host, where this Mac's replay file is not.
    public var leftSSHScrollback = false
    /// Markdown and file preview tabs: nothing here shows them.
    public var leftTabs = false
    /// Classic workspaces an earlier run brought over that are still open here.
    public var alreadyHere = 0
    /// The workspaces joined a sidebar that already held the person's own, below them (a launch that did not
    /// land on an empty tree, or Settings › Import): the toast says where they went.
    public var besideOwn = false

    public init(opened: Int = 0, settingsOnly: Bool = false, leftCloudVMs: Bool = false,
                leftSSH: Bool = false, leftSSHScrollback: Bool = false, leftTabs: Bool = false,
                alreadyHere: Int = 0, besideOwn: Bool = false) {
        self.opened = opened
        self.settingsOnly = settingsOnly
        self.leftCloudVMs = leftCloudVMs
        self.leftSSH = leftSSH
        self.leftSSHScrollback = leftSSHScrollback
        self.leftTabs = leftTabs
        self.alreadyHere = alreadyHere
        self.besideOwn = besideOwn
    }

    /// Adds what `other` (one workspace's import) opened and left.
    public mutating func merge(_ other: ClassicImportSummary) {
        opened += other.opened
        leftCloudVMs = leftCloudVMs || other.leftCloudVMs
        leftSSH = leftSSH || other.leftSSH
        leftSSHScrollback = leftSSHScrollback || other.leftSSHScrollback
        leftTabs = leftTabs || other.leftTabs
        alreadyHere += other.alreadyHere
        besideOwn = besideOwn || other.besideOwn
    }
}

/// A run brought classic's workspaces and not its settings: the next run tries those again.
public struct ClassicSettingsNotImported: Error, CustomStringConvertible {
    private let cause: any Error

    public init(_ cause: any Error) { self.cause = cause }

    public var description: String { "settings: \(cause)" }
}

/// What one classic migration run did.
public struct ClassicMigrationOutcome: Equatable, Sendable {
    /// The daemon's decision for a launch's run; nil for a manual run.
    public var decision: ClassicImportReply.Decision?
    public var summary = ClassicImportSummary()
    /// False when the person declined the import or left the prompt unanswered.
    public var confirmed = true
    /// What the launch's run tells the person when it made nothing (a declined preview, a classic still open).
    public var notice: String?
    /// The cmux-next workspaces it made, in order.
    public var opened: [String] = []
    /// Why classic workspaces did not open, by classic key (the next manual run tries them again).
    public var failures: [String: String] = [:]

    public init(decision: ClassicImportReply.Decision? = nil, summary: ClassicImportSummary = ClassicImportSummary(),
                confirmed: Bool = true, notice: String? = nil, opened: [String] = [],
                failures: [String: String] = [:]) {
        self.decision = decision
        self.summary = summary
        self.confirmed = confirmed
        self.notice = notice
        self.opened = opened
        self.failures = failures
    }
}

/// A classic workspace and the index of the classic window it belongs to.
public struct ClassicWorkspaceTurn: Sendable {
    public var index: Int
    public var saved: ClassicSessionWorkspace

    public init(index: Int, saved: ClassicSessionWorkspace) {
        self.index = index
        self.saved = saved
    }
}

/// Determinate progress for a Classic restore.
public struct ClassicImportProgress: Sendable {
    public let fraction: Double
    public let handled: Int
    public let total: Int

    public init(fraction: Double, handled: Int, total: Int) {
        self.fraction = fraction
        self.handled = handled
        self.total = total
    }
}

/// One run's state, which each workspace it makes writes.
@MainActor
public final class ClassicMigrationRunState<Host> {
    /// Records each step in the daemon's ledger.
    public let client: ClassicImportClient
    public var outcome: ClassicMigrationOutcome
    /// Who started the run.
    public let mode: ClassicImportMode
    /// Whether non-selected workspaces park their terminals right after creation (automatic runs,
    /// Stage 4 onboarding runs, and large manual imports > 8 workspaces) so macOS PTYs never exhaust.
    public let parksBackgroundTerminals: Bool
    public let plan: ClassicMigrationPlan
    /// cmux-next group ids by classic group id.
    public let groups: [String: WorkspaceGroupID]
    /// The daemon of each SSH destination, connecting since the run's start.
    public let hosts: [String: Host]
    /// The window each classic window's workspaces go to, by index.
    public let targets: [String]
    /// Every item the run handles, including per-window Docks.
    public let totalHandled: Int
    public var unreachable = Set<String>()
    public var lastError: (any Error)?
    public var reveal: String?
    public var openedInFirstWindow = false
    /// Hears the share of the plan's workspaces handled so far.
    public let progress: (@MainActor (ClassicImportProgress) -> Void)?
    private var handledCount = 0

    nonisolated deinit {}

    public init(client: ClassicImportClient, outcome: ClassicMigrationOutcome, mode: ClassicImportMode, plan: ClassicMigrationPlan,
                groups: [String: WorkspaceGroupID], hosts: [String: Host],
                parksBackgroundTerminals: Bool? = nil,
                progress: (@MainActor (ClassicImportProgress) -> Void)? = nil, targets: [String]) {
        self.client = client
        self.outcome = outcome
        self.mode = mode
        self.parksBackgroundTerminals = parksBackgroundTerminals ?? (mode == .automatic || plan.workspaces.count > 8)
        self.plan = plan
        self.groups = groups
        self.hosts = hosts
        self.targets = targets
        self.totalHandled = plan.windows.reduce(0) { $0 + $1.workspaces.count + ($1.dock == nil ? 0 : 1) }
        self.progress = progress
    }

    /// One more of the plan's workspaces was handled: opened, left in classic or failed.
    public func handled() {
        handledCount += 1
        progress?(ClassicImportProgress(fraction: Double(handledCount) / Double(max(totalHandled, 1)),
                                       handled: handledCount, total: totalHandled))
    }
}

public extension ImmersiveClassicImportResult {
    static func from(outcome: ClassicMigrationOutcome,
                     summaryNotice: (ClassicImportSummary) -> String,
                     settingsComplete: String) -> (result: Self, notice: String?) {
        if outcome.decision?.reason == "classic_running" {
            return (.classicRunning(notice: outcome.notice), nil)
        }
        if !outcome.opened.isEmpty {
            let base = summaryNotice(outcome.summary)
            let notice = outcome.failures.isEmpty ? base : "\(base) (\(outcome.failures.count) left for next launch)"
            return (.imported(workspaces: outcome.opened.count, settingsOnly: false, notice: notice), notice)
        }
        if outcome.summary.settingsOnly {
            return (.imported(workspaces: 0, settingsOnly: true, notice: settingsComplete), settingsComplete)
        }
        if outcome.summary.alreadyHere > 0 {
            return (.alreadyHere, nil)
        }
        if outcome.summary.leftCloudVMs || outcome.summary.leftSSH || outcome.summary.leftTabs {
            let notice = summaryNotice(outcome.summary)
            return (.imported(workspaces: 0, settingsOnly: false, notice: notice), notice)
        }
        return (.nothingSaved, nil)
    }
}
