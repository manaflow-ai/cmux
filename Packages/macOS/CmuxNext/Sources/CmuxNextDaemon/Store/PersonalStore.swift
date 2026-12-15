import CmuxNextCompat
import Foundation
public import Observation

/// The home session's personal state besides rooms (`DaemonStore.profiles`):
/// follows, pins, personal groups, per-workspace organization and the
/// session registry (plans/cmux-next/data-model.md 3.3). Replaced as a whole
/// on each snapshot; `revision` is the daemon's `personal_revision`.
@Observable @MainActor
public final class PersonalStore {
    /// False on a daemon without `profiles-v1` (read-only fallback).
    public internal(set) var isLoaded = false
    public internal(set) var revision: UInt64 = 0
    /// Moves with `revision` except for a change the daemon said touched only `list-personal` rows (a
    /// `personal-changed` delta with rows): the signal to read state that lives beside them, such as the sidebar
    /// layout, which only a personal change without such rows can carry.
    public internal(set) var layoutRevision: UInt64 = 0
    public internal(set) var sessions: [SessionRecord] = [] {
        didSet {
            sessionIndex = Dictionary(sessions.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            let icons = sessions.map(SessionIcon.init)
            if icons != sessionIcons { sessionIcons = icons }
        }
    }
    /// `sessions` as a machine header draws them (id, transport, icon), set only when one of those changes: a record's
    /// other fields moving (`last_seen_ms`, names, capabilities) no longer wake the sidebar's pass, which walked and
    /// sorted every workspace on main for each `list-personal` that touched any session record.
    public private(set) var sessionIcons: [SessionIcon] = [] {
        didSet {
            sessionIconIndex = Dictionary(sessionIcons.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            sessionIDsByKey = nil
        }
    }
    /// `sessionIcons` by the key `sessionID(keyedBy:_:)` reads from each (the first record wins), built once per set
    /// of the list: hang-watch 371c4a73e0 (cmuxterm-hq#26883) was each sidebar pass scanning every record per machine.
    @ObservationIgnored private var sessionIDsByKey: [String: String]?
    /// How many times `sessionIDsByKey` was built (tests read it).
    @ObservationIgnored public private(set) var sessionIDsByKeyBuilds = 0
    /// Sessions each room follows.
    public internal(set) var follows: [ProfileID: Set<String>] = [:]
    public internal(set) var pins: [WorkspacePin] = [] {
        didSet {
            let pinned = personalPinIndex(pins)
            if !expectedPins.isEmpty { dropSettledExpectations(using: pinned) }
            rebuildPinIndex(from: pinned)
        }
    }
    /// Pins this client sent before a workspace's create that no snapshot carries yet, by session then key (client
    /// state, never from the daemon). The pin's reply comes before `personal-changed`'s refetch, and the workspace's own
    /// delta can come first: without these a new space's first workspace showed unpinned, so in `default`, and its window
    /// fell back to the space it came from, the row sliding over when the pin landed (Leo 2026-11-11, "it shouldn't just
    /// bounce you back"). A snapshot that pins the workspace, or its create failing, drops one.
    public private(set) var expectedPins: [String: [String: ProfileID]] = [:]
    /// Personal workspace groups in order, each in one room.
    public internal(set) var groups: [WorkspaceGroupModel] = [] {
        didSet { groupIndex = Dictionary(groups.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first }) }
    }
    /// Room of each personal group.
    public internal(set) var groupRooms: [WorkspaceGroupID: ProfileID] = [:]
    /// Personal organization per qualified workspace.
    public internal(set) var workspaces: [PersonalWorkspace] = [] {
        didSet {
            workspaceIndex = personalWorkspaceIndex(workspaces)
            // Keep the daemon's input order for equal positions. Swift's sort is not stable, and
            // `PersonalSidebar.order` uses this projection to avoid sorting every workspace on
            // every sidebar pass.
            workspaceOrder = workspaces.enumerated().sorted {
                $0.element.index == $1.element.index ? $0.offset < $1.offset : $0.element.index < $1.element.index
            }.map(\.element)
            var bySession: [String: [PersonalWorkspace]] = [:]
            var positions: [String: [Int]] = [:]
            for (position, row) in workspaceOrder.enumerated() {
                bySession[row.sessionID, default: []].append(row)
                positions[row.sessionID, default: []].append(position)
            }
            workspaceOrderBySession = bySession
            workspacePositionsBySession = positions
            orderMemos = [:]
            refreshChoices(workspaceIndex)
        }
    }
    /// Each workspace's choices besides its place, one observed cell per workspace (PersonalStore+Choices.swift).
    @ObservationIgnored let choiceCells = ObservedMap<PersonalWorkspaceAddress, PersonalWorkspaceChoices>()
    /// The workspaces `choiceCells` holds, and each one's own theme, as of the last list set.
    @ObservationIgnored var choiceAddresses: Set<PersonalWorkspaceAddress> = []
    @ObservationIgnored var workspaceThemes: [PersonalWorkspaceAddress: String] = [:]
    /// Moves only when some workspace's own theme was set, changed or cleared (PersonalStore+Choices.swift).
    public internal(set) var workspaceThemesRevision: UInt64 = 0
    /// Per-terminal themes, keyed `session_id` then terminal key.
    public internal(set) var terminalThemes: [String: [String: String]] = [:]
    /// Browser profile records (`browser-profiles-v1`), in order.
    public internal(set) var browserProfiles: [BrowserProfileSnapshot] = []
    /// Groups a client is deleting because they lost their last member
    /// (cx-rcby). Client state, never from the daemon: the sidebar hides an
    /// ending group that shows no member until the delete lands.
    public var endingGroups: Set<WorkspaceGroupID> = []
    /// The newest pending organization write per workspace or group field (client state): a newer write supersedes
    /// one still being sent again after a missed deadline (`PersonalWriteLedger`).
    @ObservationIgnored public let writes = PersonalWriteLedger()

    /// `workspaces` by session then key, rebuilt when the list is set: a lookup per row or per tab
    /// (sidebar rows, tab badges, themes) is O(1), not a scan of every workspace (space-switch-fast).
    @ObservationIgnored private var workspaceIndex: [String: [String: PersonalWorkspace]] = [:]
    /// `workspaces` by personal position, sorted once when the list is set: the sidebar's pass reads it on every run
    /// instead of sorting every personal row of every session each time.
    @ObservationIgnored private var workspaceOrder: [PersonalWorkspace] = []
    /// `workspaceOrder` split by session (each keeps its personal order), built with it: a machine's sidebar order walks its own
    /// rows, not every row of every machine (580 machines x every row was Leo's NIGHTLY main thread, 2026-11-29).
    @ObservationIgnored private var workspaceOrderBySession: [String: [PersonalWorkspace]] = [:]
    /// Each session's rows' positions in `workspaceOrder`, parallel to `workspaceOrderBySession`: the mixed sidebar
    /// places groups by those positions without walking every session's rows once per machine.
    @ObservationIgnored private var workspacePositionsBySession: [String: [Int]] = [:]
    /// Each session's last ``ordered(_:session:)`` answer, cleared when the list is set (PersonalStore+Order.swift).
    @ObservationIgnored var orderMemos: [String: PersonalOrderMemo] = [:]
    /// How many times ``ordered(_:session:)`` walked a list instead of answering from its memo (tests read it).
    @ObservationIgnored public internal(set) var orderBuilds = 0
    /// `sessions` by id, rebuilt when the list is set.
    @ObservationIgnored private var sessionIndex: [String: SessionRecord] = [:]
    /// `sessionIcons` by id, rebuilt when the list is set.
    @ObservationIgnored private var sessionIconIndex: [String: SessionIcon] = [:]
    /// `groups` by id, rebuilt when the list is set so `group(_:)` is O(1).
    @ObservationIgnored private var groupIndex: [WorkspaceGroupID: WorkspaceGroupModel] = [:]
    /// `pins` as session, then workspace key, to room, rebuilt when the list is set: a room lookup per switch or per
    /// row is O(1), never a pass over every pin (switch-scale: each workspace select and space switch built it).
    @ObservationIgnored private var pinIndex: [String: [String: ProfileID]] = [:]

    public init() {}

    /// The own theme of a session-qualified terminal.
    public func terminalTheme(session: String, terminal: String) -> String? { terminalThemes[session]?[terminal] }

    // Each lookup reads its list (observed as before), then answers from the index.
    public func session(_ id: String) -> SessionRecord? {
        _ = sessions
        return sessionIndex[id]
    }
    /// Session `id`'s icon record; observes `sessionIcons` only, never the rest of its record.
    public func sessionIcon(_ id: String) -> SessionIcon? {
        _ = sessionIcons
        return sessionIconIndex[id]
    }
    /// The id of the first session whose icon record `key` maps to `value`; observes `sessionIcons` only. `key` is
    /// one function for the store's life (the app's machine id of a transport): its index is kept until the list moves.
    public func sessionID(keyedBy key: (SessionIcon) -> String?, _ value: String) -> String? {
        let icons = sessionIcons
        if let built: [String: String] = sessionIDsByKey { return built[value] }
        var fresh: [String: String] = [:]
        for record in icons { if let k = key(record), fresh[k] == nil { fresh[k] = record.id } }
        sessionIDsByKey = fresh
        sessionIDsByKeyBuilds += 1
        return fresh[value]
    }
    public func group(_ id: WorkspaceGroupID) -> WorkspaceGroupModel? {
        _ = groups
        return groupIndex[id]
    }
    /// The group the sidebar-document group item `id` names, as the daemon reads it: `itm_g_<id>` first.
    public func group(item id: String) -> WorkspaceGroupModel? {
        Self.legacyGroupID(item: id).flatMap(group) ?? group(WorkspaceGroupID(rawValue: id))
    }
    /// The group a sidebar-document group item `itm_g_<id>` names (the daemon's `legacy_group_id`):
    /// a group migrated or synced from this store. A group the document made keeps its own id.
    public nonisolated static func legacyGroupID(item: String) -> WorkspaceGroupID? {
        item.hasPrefix("itm_g_") ? WorkspaceGroupID(rawValue: String(item.dropFirst(6))) : nil
    }

    /// Every pin as session, then workspace key, to its one room. Reads `pins` (observed as before), then returns the
    /// index kept with it: no work per call.
    public var pinnedRooms: [String: [String: ProfileID]] {
        _ = pins
        _ = expectedPins
        return pinIndex
    }

    /// Workspace `key` of `session` is in room `room` from now until a snapshot pins it (`expectedPins`). A key the
    /// daemon already pins needs none: its pin wins, and a pin that changes nothing brings no refetch to drop one.
    public func expectPin(session: String, key: WorkspaceKey, room: ProfileID) {
        guard pins.allSatisfy({ $0.sessionID != session || $0.workspaceKey != key }),
              expectedPins[session]?[key.rawValue] != room else { return }
        expectedPins[session, default: [:]][key.rawValue] = room
        rebuildPinIndex()
    }

    /// The create of workspace `key` ended without it: its expected pin goes, on whichever session it was.
    public func forgetExpectedPin(key: String) {
        guard expectedPins.values.contains(where: { $0[key] != nil }) else { return }
        for session in Array(expectedPins.keys) {
            expectedPins[session]?[key] = nil
            if expectedPins[session]?.isEmpty == true { expectedPins[session] = nil }
        }
        rebuildPinIndex()
    }

    /// Drops the expectations a snapshot now pins (to any room: the daemon's pin wins).
    private func dropSettledExpectations(using pinned: [String: [String: ProfileID]]) {
        var kept: [String: [String: ProfileID]] = [:]
        for (session, keys) in expectedPins {
            let open = keys.filter { pinned[session]?[$0.key] == nil }
            if !open.isEmpty { kept[session] = open }
        }
        if kept != expectedPins { expectedPins = kept }
    }

    /// `pins` as the index, with each expected pin no snapshot carries yet laid over it.
    private func rebuildPinIndex(from base: [String: [String: ProfileID]]? = nil) {
        var index = base ?? personalPinIndex(pins)
        for (session, keys) in expectedPins {
            for (key, room) in keys where index[session]?[key] == nil { index[session, default: [:]][key] = room }
        }
        pinIndex = index
    }

    public func workspace(session: String, key: String) -> PersonalWorkspace? {
        _ = workspaces
        return workspaceIndex[session]?[key]
    }

    /// `session`'s rows by workspace key (the first row of a key wins), from the index kept with the list.
    public func workspaces(session: String) -> [String: PersonalWorkspace] {
        _ = workspaces
        return workspaceIndex[session] ?? [:]
    }

    /// Every row by personal position (`index`), sorted when the list was set. Reads `workspaces` (observed as before).
    public var workspacesInOrder: [PersonalWorkspace] {
        _ = workspaces
        return workspaceOrder
    }

    /// `session`'s rows by personal position: `workspacesInOrder` filtered to that session, without walking the other sessions' rows.
    public func workspacesInOrder(session: String) -> [PersonalWorkspace] {
        _ = workspaces
        return workspaceOrderBySession[session] ?? []
    }

    /// Walks `session`'s rows in personal order with group anchors (each a ``workspacesInOrder`` index, as a
    /// group's `top_index`) placed among them: `group(i)` for every in-range anchor at or before a row's position, in
    /// `anchors` order, then `row`. Costs the session's rows plus the anchors, not every session's rows: the sidebar pass
    /// runs this once per machine (583 machines on Leo's NIGHTLY, cmux#67633's class). Out-of-range anchors are skipped.
    public func walkRows(session: String, anchors: [Int?], group: (Int) -> Void, row: (PersonalWorkspace) -> Void) {
        _ = workspaces
        let count = workspaceOrder.count
        var placed: [(Int, Int)] = []
        for (offset, anchor) in anchors.enumerated() {
            if let anchor, anchor >= 0, anchor < count { placed.append((offset, anchor)) }
        }
        placed.sort { (lhs: (Int, Int), rhs: (Int, Int)) -> Bool in lhs.1 == rhs.1 ? lhs.0 < rhs.0 : lhs.1 < rhs.1 }
        var pending = placed.makeIterator(), upcoming = pending.next()
        for (position, own) in zip(workspacePositionsBySession[session] ?? [], workspaceOrderBySession[session] ?? []) {
            while let anchor = upcoming, anchor.1 <= position { group(anchor.0); upcoming = pending.next() }
            row(own)
        }
        while let anchor = upcoming { group(anchor.0); upcoming = pending.next() }
    }

    /// The final personal index (`workspace.place`) that puts the row of `key` on `session` right after the last row of
    /// `group` in the personal order; nil when no other row is in the group. A row that joins a group by its personal
    /// state lands in the sidebar document right after its neighbor in this order, so it is placed after the group's
    /// last member rather than after whatever row it followed.
    public func index(afterLastMemberOf group: WorkspaceGroupID, moving key: String, session: String) -> Int? {
        let others = workspacesInOrder.filter { $0.sessionID != session || $0.workspaceKey.rawValue != key }
        return others.lastIndex { $0.group == group }.map { $0 + 1 }
    }
}

/// What a machine header draws from a session record: its id, how it is reached and its icon.
public struct SessionIcon: Sendable, Hashable, Identifiable {
    public var id: String
    public var transport: JSONValue?
    public var icon: String?

    public init(_ record: SessionRecord) {
        id = record.id
        transport = record.transport
        icon = record.icon
    }
}

/// `workspaces` by session then key; the first row wins, as a scan would.
private func personalWorkspaceIndex(_ workspaces: [PersonalWorkspace]) -> [String: [String: PersonalWorkspace]] {
    var index: [String: [String: PersonalWorkspace]] = [:]
    for workspace in workspaces where index[workspace.sessionID]?[workspace.workspaceKey.rawValue] == nil {
        index[workspace.sessionID, default: [:]][workspace.workspaceKey.rawValue] = workspace
    }
    return index
}

/// `pins` by session then key; the last pin of a workspace wins, as building a dictionary from the list did.
private func personalPinIndex(_ pins: [WorkspacePin]) -> [String: [String: ProfileID]] {
    var index: [String: [String: ProfileID]] = [:]
    for pin in pins { index[pin.sessionID, default: [:]][pin.workspaceKey.rawValue] = pin.profile }
    return index
}

extension DaemonStore {
    /// Whether this daemon serves personal state (`profiles-v1`).
    public var supportsProfiles: Bool { identity?.supports(DaemonCapability.profiles.rawValue) ?? false }

    /// Whether personal groups carry a place among the loose workspaces
    /// (`personal-mixed-order-v1`).
    public var supportsPersonalMixedOrder: Bool { identity?.supports(DaemonCapability.personalMixedOrder.rawValue) ?? false }

    /// `rowsOnly`: the daemon said this change touched only `list-personal` rows (``PersonalDelta/rowsOnly``).
    func applyPersonal(_ state: PersonalState?, rowsOnly: Bool = false) {
        personalRefetch.base = state
        guard let state else {
            if personal.isLoaded { personal = PersonalStore() }
            if !profiles.isEmpty { profiles = [] }
            return
        }
        if let reordered = reconcile(profiles, with: state.profiles, id: \.id, make: ProfileModel.init, update: { $0.update($1) }) {
            profiles = reordered
        }
        let store = personal
        if !store.isLoaded { store.isLoaded = true }
        if store.revision != state.revision { store.revision = state.revision }
        if store.layoutRevision != state.revision, !rowsOnly { store.layoutRevision = state.revision }
        if store.sessions != state.sessions { store.sessions = state.sessions }
        let follows = Dictionary(state.profiles.map { ($0.id, Set($0.follows)) }, uniquingKeysWith: { first, _ in first })
        if store.follows != follows { store.follows = follows }
        if store.pins != state.pins { store.pins = state.pins }
        if let reordered = reconcile(store.groups, with: state.groups, id: \.id, make: WorkspaceGroupModel.init, update: { $0.update($1) }) {
            store.groups = reordered
        }
        let rooms = Dictionary(state.groups.map { ($0.id, $0.profile ?? .defaultProfile) }, uniquingKeysWith: { first, _ in first })
        if store.groupRooms != rooms { store.groupRooms = rooms }
        if store.workspaces != state.workspaces { store.workspaces = state.workspaces }
        let terminals = Dictionary(grouping: state.terminals, by: \.sessionID).mapValues {
            Dictionary($0.map { ($0.terminalKey, $0.theme) }, uniquingKeysWith: { first, _ in first })
        }
        if store.terminalThemes != terminals { store.terminalThemes = terminals }
        if store.browserProfiles != state.browserProfiles { store.browserProfiles = state.browserProfiles }
    }
}
