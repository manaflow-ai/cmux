import CmuxNextActions
import CmuxNextCompat
import CmuxNextDaemon
import CmuxNextDesign
import CmuxNextSidebar
import Foundation
import Observation
import os

/// The user's sidebar section layout as this app shows it
/// (plans/cmux-next/sidebar-sections.md 5). The workspace store owns the
/// document (`sidebar-layout-v1`). The service keeps the confirmed mirror,
/// written only by the owner's replies and fetches, and one ordered log of
/// pending intents; the visible `document` is the mirror with the pending
/// intents applied by the same reducer (OWNERSHIP-PRINCIPLES "clients are
/// projections"). Intents go to the owner one at a time in log order (an
/// op can depend on the one before it: a section add, then an item add into
/// it; Add Home, then its undo), so the owner applies them in the order the
/// person made them. An intent leaves the log on its reply or reject; a
/// disconnect keeps it, and it is resent with its key on reconnect. While
/// the owner is unreachable, edits are refused (nothing queues), except in
/// DEV with Debug Settings `sidebar.sections.localPrototype`, which edits an
/// in-memory copy that is never saved. A stored layout that still equals
/// the pre-rail default migrates to the rail default once per session, and
/// one equal to a default from before Recents gains it once per Mac.
@Observable @MainActor
final class SidebarLayoutService {
    /// The capability the store serves the layout under.
    static let capability = "sidebar-layout-v1"

    private(set) var document: SidebarLayoutDocument = .defaults
    /// The sidebar document's bands (`sidebar-doc-v1`, SidebarDocWiring):
    /// when set, the base the pending intents apply over, and no migration runs.
    @ObservationIgnored var docLayout: SidebarLayoutDocument? { didSet { recompute() } }
    /// The owner's confirmed layout.
    @ObservationIgnored private(set) var mirror: SidebarLayoutDocument = .defaults
    /// Ops to send in order, each with its idempotency key; at most the first is in flight.
    @ObservationIgnored private(set) var pending: [(key: String, op: SidebarLayoutOp, inFlight: Bool)] = []
    @ObservationIgnored private var prototype = SidebarLayoutMemoryOwner()
    @ObservationIgnored private let prototypeEnabled: @MainActor () -> Bool
    @ObservationIgnored let remote: (any SidebarLayoutRemote)?
    @ObservationIgnored private let onRefused: @MainActor (String) -> Void
    @ObservationIgnored private var observation: Task<Void, Never>?
    @ObservationIgnored private var legacyObservation: Task<Void, Never>?
    /// The owner's layout has been read once (migrations plan against it).
    @ObservationIgnored private var fetched = false
    /// The sections migration went out this session (at most once, so an
    /// owner that refuses it is not asked again on every fetch).
    @ObservationIgnored private var migrationSent = false
    /// Sessions whose legacy pins went out as tiles this run (`migrateLegacyPins`).
    @ObservationIgnored var legacyPinsSent: Set<String> = []
    /// Sessions whose legacy flags were cleared this run (`migrateLegacyPins`).
    @ObservationIgnored var legacyPinsCleared: Set<String> = []
    /// This Mac added Recents to the layout, or saw it there, once.
    @ObservationIgnored private let recentsOffered: UserDefaults
    static let recentsOfferedKey = "cmux.next.sidebar.recentsOffered"
    private static let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "sidebar-layout")

    init(remote: (any SidebarLayoutRemote)? = nil, onRefused: @escaping @MainActor (String) -> Void = { _ in },
         prototypeEnabled: @escaping @MainActor () -> Bool = {
             DevTools.isEnabled && SidebarSectionTunables.localPrototype.override == true
         }, recentsOffered: UserDefaults = .standard) {
        self.remote = remote
        self.onRefused = onRefused
        self.prototypeEnabled = prototypeEnabled
        self.recentsOffered = recentsOffered
    }

    // cx-t7hu: not an isolated deinit; its runtime hop traps when released inside an action's task-local scope.
    nonisolated deinit {
        guard Thread.isMainThread else { return } // main-proof: returns off the main thread
        MainActor.assumeIsolated {
            observation?.cancel()
            legacyObservation?.cancel()
        }
    }

    /// Follows the owner: fetch when it becomes reachable and after each
    /// personal change, and resend intents a disconnect interrupted.
    func start() {
        guard let remote, observation == nil else { return }
        // task-owner: the service (cancelled in deinit); event-driven (Observation)
        observation = Task { [weak self] in
            for await (available, _) in ObservationStream({ (remote.isAvailable, remote.changeToken) }) {
                guard let self, available else { continue }
                self.refresh()
                self.resendInterrupted()
            }
        }
        // task-owner: the service (cancelled in deinit); event-driven (Observation).
        // A session tree that loads, or a legacy pin that changes, re-runs the one-time pin move.
        legacyObservation = Task { [weak self] in
            for await _ in ObservationStream({ remote.legacyPins }) { self?.migrateIfNeeded() }
        }
    }

    var usesOwner: Bool { remote?.isAvailable ?? false }

    /// Why edits are refused now, or nil when they apply.
    var unavailableReason: String? {
        usesOwner || prototypeEnabled() ? nil : RefusalStrings.needsDaemonCapability(Self.capability)
    }

    /// Whether pins draw as the legacy Pinned list section (`workspace-pin-v1`): only with no owner, or one whose daemon
    /// answered without the layout. One that has not answered yet (a launch) or is unreachable keeps the layout's places.
    var showsLegacyPins: Bool { unavailableReason != nil && (remote.map { $0.servesLayout == false } ?? true) }

    /// Applies `op`: to the owner as an intent (visible at once, settled by
    /// its reply), or to the DEV prototype. Throws the refusal when edits
    /// are unavailable or the reducer rejects the op against the visible
    /// layout (the owner checks again).
    func send(_ op: SidebarLayoutOp) throws { try sendAll([op]) }

    /// `send` for each op in order, in one Rust fold over the log (`SidebarLayoutReducer.append`, RFD 0226 row 2).
    func sendAll(_ ops: [SidebarLayoutOp]) throws {
        guard usesOwner else { return try ops.forEach(sendToPrototype) }
        let (visible, accepted, reject) = SidebarLayoutReducer.append(ops, to: pending.map(\.op), over: docLayout ?? mirror)
        for op in ops.prefix(accepted) { pending.append(("sidebar-layout-" + UUID().uuidString.lowercased(), op, false)) }
        if let visible { if visible != document { document = visible } } else { recompute() }
        sendNext()
        if let reject { throw ActionFailure(message: SidebarSectionStrings.rejected(reject.rawValue)) }
    }

    private func sendToPrototype(_ op: SidebarLayoutOp) throws {
        guard prototypeEnabled() else { throw ActionFailure(message: RefusalStrings.needsDaemonCapability(Self.capability)) }
        switch prototype.apply(op, key: UUID().uuidString) {
        case .success(let next):
            if next != document { document = next }
        case .failure(let reject):
            throw ActionFailure(message: SidebarSectionStrings.rejected(reject.rawValue))
        }
    }

    private func dispatch(_ key: String, _ op: SidebarLayoutOp) {
        guard let remote else { return }
        // task-owner: one sidebar_layout.update; settles its intent
        Task { [weak self] in
            do {
                let confirmed = try await remote.update(op, key: key)
                self?.settle(key, confirmed: confirmed)
            } catch {
                guard let self else { return }
                if (error as? DaemonError)?.isDisconnect == true {
                    self.markInterrupted(key)
                } else {
                    self.settle(key, confirmed: nil)
                    Self.logger.info("sidebar layout: refused \(String(describing: op), privacy: .public): \(String(describing: error), privacy: .public)")
                    self.onRefused(RefusalStrings.describe(error))
                }
            }
        }
    }

    /// The intent's reply (or reject, with nil) arrived; the next one goes out.
    func settle(_ key: String, confirmed: SidebarLayoutDocument?) {
        pending.removeAll { $0.key == key }
        if let confirmed { adopt(confirmed) }
        recompute()
        sendNext()
    }

    /// Sends the oldest intent when none is in flight (one at a time, in log order).
    private func sendNext() {
        guard remote != nil, !pending.contains(where: \.inFlight), let first = pending.first else { return }
        pending[0].inFlight = true
        dispatch(first.key, first.op)
    }

    /// A disconnect: the intent stays first in the log and waits for the reconnect.
    private func markInterrupted(_ key: String) {
        guard let index = pending.firstIndex(where: { $0.key == key }) else { return }
        pending[index].inFlight = false
    }

    private func resendInterrupted() {
        sendNext()
    }

    /// Fetches the owner's layout.
    func refresh() {
        guard let remote else { return }
        // task-owner: one sidebar_layout.get
        Task { [weak self] in
            guard let confirmed = try? await remote.get() else { return }
            self?.fetched = true
            self?.adopt(confirmed)
            self?.recompute()
            self?.migrateIfNeeded()
        }
    }

    /// A stored layout that still equals the window rail's default (Leo,
    /// 2026-10-03, removed by R52) moves back to the sections default
    /// (`SidebarLayoutDocument.layoutMigrationOps`, the Rust planner) through
    /// ordinary intents, so the owner applies and syncs it like any edit. A
    /// layout the user changed is never touched. Waits for a quiet log, so
    /// it reads the owner's layout rather than one with the user's edits in
    /// flight.
    func migrateIfNeeded() {
        guard fetched, usesOwner, pending.isEmpty, docLayout == nil else { return }
        migrateSections()
        if pending.isEmpty { migrateLegacyPins() }
    }

    private func migrateSections() {
        guard !migrationSent else { return }
        // Recents is added once per Mac: a layout without it after that is one the user removed it from.
        let offered = recentsOffered.bool(forKey: Self.recentsOfferedKey)
        let ops = mirror.layoutMigrationOps(offeringRecents: !offered)
        let addsRecents = ops.contains { op in
            if case .sectionAdd(let section, _) = op { section.id == SidebarLayoutDocument.recentsSectionID } else { false }
        }
        if !offered, addsRecents || mirror.section(SidebarLayoutDocument.recentsSectionID) != nil {
            recentsOffered.set(true, forKey: Self.recentsOfferedKey)
        }
        guard !ops.isEmpty else { return }
        migrationSent = true
        try? sendAll(ops)
    }

    /// The mirror only moves forward (a late reply never rolls it back).
    private func adopt(_ confirmed: SidebarLayoutDocument) {
        if confirmed.revision >= mirror.revision { mirror = confirmed }
    }

    /// Visible = mirror + pending intents (a pending op the mirror now
    /// rejects shows nothing until its own reply settles it).
    private func recompute() { // one bridge call for the whole log (`reduceAll`)
        let visible = SidebarLayoutReducer.reduceAll(docLayout ?? mirror, pending.map(\.op)).document
        if visible != document { document = visible }
    }
}
