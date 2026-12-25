public import Observation

/// A list of grants the person gives up front, in one place, so nothing waits on a macOS prompt
/// later: Settings > Mobile's "Allow Everything Your iPhone Needs" (``PermissionKind/phoneAccess``).
///
/// Each row reads its grant through the probe (never prompting) and re-reads on every
/// ``PermissionProbe/changes()`` element and after its own Allow. ``grant(_:)`` runs the App's
/// grant path: macOS's one prompt while the grant is undecided, System Settings once it is
/// refused or cannot be read.
///
/// ```swift
/// let checklist = PermissionChecklist(kinds: PermissionKind.phoneAccess, probe: probe, grant: { await opener.grant($0) })
/// checklist.start()
/// checklist.rows.first?.action // .ask while macOS has not asked
/// ```
@MainActor
@Observable
public final class PermissionChecklist {
    /// What a row's button does.
    public nonisolated enum Action: String, Sendable {
        /// Raise macOS's prompt from cmux (the grant is undecided).
        case ask
        /// Open the Files & Folders list in System Settings (refused, or unreadable).
        case openSettings = "open_settings"
    }

    /// One grant as the page draws it.
    public nonisolated struct Row: Equatable, Sendable {
        public let kind: PermissionKind
        public let title: String
        public let detail: String
        public let status: PermissionStatus
        public let statusText: String
        /// Nil once the grant is on.
        public let action: Action?
        public let actionTitle: String?
    }

    public let kinds: [PermissionKind]
    /// Each kind's grant as last read; a kind not read yet is absent.
    public private(set) var statuses: [PermissionKind: PermissionStatus] = [:]

    @ObservationIgnored private let probe: any PermissionProbe
    @ObservationIgnored private let grantAction: @MainActor (PermissionKind) async -> Void
    @ObservationIgnored private var watch: Task<Void, Never>?
    @ObservationIgnored private let strings = PermissionStrings()

    /// - Parameters:
    ///   - kinds: the grants, in the order they are listed.
    ///   - probe: reads grants without prompting.
    ///   - grant: asks macOS or opens System Settings for one grant; returns once that is done.
    public init(kinds: [PermissionKind], probe: any PermissionProbe, grant: @escaping @MainActor (PermissionKind) async -> Void) {
        self.kinds = kinds
        self.probe = probe
        self.grantAction = grant
    }

    // Task handles are Sendable and cancel from any thread.
    nonisolated deinit { watch?.cancel() }

    public var title: String { strings.checklistTitle }
    public var help: String { strings.checklistHelp }

    /// The rows in ``kinds`` order; a grant not read yet shows as unknown.
    public var rows: [Row] {
        kinds.map { kind in
            let status = statuses[kind] ?? .unknown
            let action: Action? = switch status {
            case .granted: nil
            case .notDetermined: .ask
            case .denied, .unknown: .openSettings
            }
            let statusText = switch status {
            case .granted: strings.statusAllowed
            case .denied: strings.statusDenied
            case .notDetermined: strings.statusNotAsked
            case .unknown: strings.statusUnknown
            }
            return Row(kind: kind, title: strings.rowTitle(kind), detail: strings.summary(kind), status: status, statusText: statusText,
                       action: action, actionTitle: action.map { $0 == .ask ? strings.allow : strings.openSettings })
        }
    }

    /// Reads every grant now and again on each probe change, until this list goes. Idempotent.
    public func start() {
        guard watch == nil else { return }
        let changes = probe.changes()
        // task-owner: follows the probe's changes while this list lives; deinit cancels it.
        watch = Task { [weak self] in
            await self?.refresh()
            for await _ in changes {
                guard let self else { return }
                await self.refresh()
            }
        }
    }

    /// Reads every grant once (never prompting).
    public func refresh() async {
        var read: [PermissionKind: PermissionStatus] = [:]
        for kind in kinds { read[kind] = await probe.status(kind, target: nil) }
        if read != statuses { statuses = read }
    }

    /// The person's Allow or Open System Settings on one row; re-reads when it is done.
    /// A kind this list does not hold is ignored.
    public func grant(_ kind: PermissionKind) async {
        guard kinds.contains(kind) else { return }
        await grantAction(kind)
        await refresh()
    }

    /// ``grant(_:)`` for the kind whose raw value is `name` (the Settings page's op); false, and
    /// nothing runs, when `name` names no kind this list holds.
    public func grant(named name: String) async -> Bool {
        guard let kind = PermissionKind(rawValue: name), kinds.contains(kind) else { return false }
        await grant(kind)
        return true
    }

    /// The card as the Settings page draws it: its title, help and each row's fields by wire name
    /// (nil reads as null), host-localized. Reading it starts the list's grant reads (no prompt).
    public func pageCard() -> (title: String, help: String, rows: [[String: String?]]) {
        start()
        return (title, help, rows.map { row -> [String: String?] in
            [
                "kind": row.kind.rawValue,
                "title": row.title,
                "detail": row.detail,
                "status": row.status.rawValue,
                "status_text": row.statusText,
                "action": row.action?.rawValue,
                "action_title": row.actionTitle,
            ]
        })
    }
}
