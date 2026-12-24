import CmuxNextCompat
import Foundation
public import CmuxNextDaemon
public import Observation

/// Publishes the name each workspace's sidebar row shows to the workspace's daemon (`set-workspace-label`,
/// `workspace-label-v1`), so every other client names it the same way. The iPhone app showed the daemon's
/// `workspace-83` for a workspace the sidebar named after its terminal, page or CLI agent (Aziz, 2026-12-18:
/// "workspace titles on iOS should show exactly what the sidebar workspace title shows, even in cases of
/// auto-renaming"). The row's name needs this app's live state (chat titles, rendered pages, the window's tab
/// selection, the auto-name setting), so the app resolves it once (`AppServices.shownWorkspaceName`, the name the
/// row and the titlebar show) and the daemon only carries the answer; no other client keeps a copy of the rule.
///
/// Event-driven like `WorkspaceAutoNamer`: one observation of which workspaces are shown (the list, never a
/// workspace's fields) and one per workspace of its shown name and the label its daemon holds
/// (`WorkspaceModel.label`). A label equal to the daemon's is never sent, so a relaunch against a running daemon
/// sends nothing, a daemon restart (labels are in memory there) sends each once, and a change sends one request
/// for that workspace alone. The daemon keeps one publisher per workspace (the first, until it disconnects); a
/// label it refused because another Mac holds the row is sent again only once the label the daemon holds changes.
@Observable @MainActor
public final class WorkspaceLabelPublisher {
    /// A shown daemon workspace whose daemon serves `workspace-label-v1`.
    public struct Shown {
        public let machineID: String
        public let workspace: WorkspaceModel
        public let daemonGeneration: DaemonGeneration?

        public init(machineID: String, workspace: WorkspaceModel, daemonGeneration: DaemonGeneration?) {
            self.machineID = machineID
            self.workspace = workspace
            self.daemonGeneration = daemonGeneration
        }

        var slot: Slot { Slot(machineID: machineID, workspaceID: workspace.id) }

        /// The same workspace object on the same daemon run, so its observation still holds.
        func isSame(as other: Shown) -> Bool {
            other.workspace === workspace && other.daemonGeneration == daemonGeneration
        }
    }

    /// One label to send.
    public struct Publish: Equatable, Sendable {
        public var machineID: String
        public var workspaceID: String
        public var key: WorkspaceKey
        public var label: String
    }

    struct Slot: Hashable, Sendable {
        var machineID: String
        var workspaceID: String
    }

    /// Each label sent and not yet confirmed by the daemon's copy, with the label the daemon held then, so one
    /// change sends one request and a refused label waits for the daemon's label to change.
    private struct Sent: Equatable {
        var label: String
        var held: String?
        var daemonGeneration: DaemonGeneration?
    }

    /// The longest label the daemon keeps, in characters (`MAX_WORKSPACE_LABEL_CHARS`).
    nonisolated static let maxLabelCharacters = 512

    /// `name` as the daemon stores it (`clean_workspace_label`): its first non-blank line, trimmed, at most
    /// `maxLabelCharacters`. Compared in that form, a name the daemon trims still matches its copy.
    nonisolated static func wireLabel(_ name: String) -> String {
        // Rust's `lines()` splits at "\n" (dropping a "\r" before it) and counts `char`s, Unicode scalars.
        // Scalars here too: as a `Character`, "\r\n" is one grapheme and never equals "\n". It reads up to the
        // first non-blank line only: a terminal can set a title of any length.
        var rest = name.unicodeScalars[...]
        while !rest.isEmpty {
            let end = rest.firstIndex(of: "\n") ?? rest.endIndex
            let line = String(rest[..<end]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !line.isEmpty { return String(String.UnicodeScalarView(line.unicodeScalars.prefix(maxLabelCharacters))) }
            rest = rest[end...].dropFirst()
        }
        return ""
    }

    private let workspaces: @MainActor () -> [Shown]
    /// The name `workspace`'s sidebar row shows now.
    private let label: @MainActor (WorkspaceModel) -> String
    /// Sends the label; false when it cannot be queued. Calls its argument when a queued send fails.
    private let send: @MainActor (Shown, Publish, @escaping @MainActor @Sendable () -> Void) -> Bool
    @ObservationIgnored private var sent: [Slot: Sent] = [:]

    /// - Parameters:
    ///   - workspaces: every shown workspace whose daemon serves `workspace-label-v1`. It must not read a
    ///     workspace's fields: its observation wakes on list changes only.
    ///   - label: the name the workspace's sidebar row shows (`AppServices.shownWorkspaceName`).
    ///   - send: queues `set-workspace-label`; false if it cannot be queued.
    public init(workspaces: @escaping @MainActor () -> [Shown], label: @escaping @MainActor (WorkspaceModel) -> String,
                send: @escaping @MainActor (Shown, Publish, @escaping @MainActor @Sendable () -> Void) -> Bool) {
        self.workspaces = workspaces
        self.label = label
        self.send = send
    }

    /// Follows the stores until the task is cancelled; the app runs it for its lifetime.
    public func run() async {
        var watches: [Slot: (shown: Shown, task: Task<Void, Never>)] = [:]
        defer { for watch in watches.values { watch.task.cancel() } }
        for await trigger in ObservationStream({ ObservationTrigger(self.workspaces()) }) {
            let listed = trigger.value
            var next: [Slot: (shown: Shown, task: Task<Void, Never>)] = [:]
            for item in listed where next[item.slot] == nil {
                if let watch = watches.removeValue(forKey: item.slot) {
                    if watch.shown.isSame(as: item) { next[item.slot] = watch; continue }
                    watch.task.cancel()
                }
                next[item.slot] = (item, observe(item))
            }
            for watch in watches.values { watch.task.cancel() }
            sent = sent.filter { next[$0.key] != nil }
            watches = next
        }
    }

    /// Plans `shown` now and again whenever what its plan read changes.
    private func observe(_ shown: Shown) -> Task<Void, Never> {
        let (first, later) = ObservationStream.current({ [weak self] in ObservationTrigger(self?.plan(shown)) })
        apply(first.value, to: shown)
        return Task { [weak self] in
            for await next in later {
                guard let self else { return }
                apply(next.value, to: shown)
            }
        }
    }

    /// The labels to send now, across every listed workspace. `run()` plans one workspace per change instead.
    func pending() -> [(Shown, Publish)] {
        workspaces().compactMap { shown in plan(shown).map { (shown, $0) } }
    }

    /// The label `shown`'s daemon should hold, when it holds another. Reads that workspace's fields only.
    func plan(_ shown: Shown) -> Publish? {
        let workspace = shown.workspace
        guard let key = workspace.key else { return nil }
        let name = Self.wireLabel(label(workspace))
        guard !name.isEmpty, name != workspace.label else { return nil }
        return Publish(machineID: shown.machineID, workspaceID: workspace.id, key: key, label: name)
    }

    /// Sends `publish` unless the same label is already on its way to the same daemon run.
    func apply(_ publish: Publish?, to shown: Shown) {
        let slot = shown.slot
        guard let publish else {
            sent[slot] = nil
            return
        }
        let mark = Sent(label: publish.label, held: shown.workspace.label, daemonGeneration: shown.daemonGeneration)
        guard sent[slot] != mark else { return }
        sent[slot] = mark
        let queued = send(shown, publish) { [weak self] in
            guard let self, sent[slot] == mark else { return }
            sent[slot] = nil
        }
        if !queued, sent[slot] == mark { sent[slot] = nil }
    }
}
