public import CmuxHomeCore
public import CmuxNextDaemon
public import CmuxNextHome
public import CmuxNextHomeModel
public import Foundation
public import Observation
import CmuxNextCompat

/// Pins kept on this Mac per account (`cmux.home.pins.<account>` in the
/// app's defaults), for the conversations the local owner's `home-inbox` does
/// not list (Cloud ones, until it lists them) and for an owner without
/// `home-inbox-v1`. The owner keeps the pins and marks of the rows it lists
/// (`conversation-inbox-op`), so both Home views show the same ones.
@MainActor
public final class HomePinStore {
    private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    func pins(account: String) -> HomePins {
        guard let data = defaults.data(forKey: Self.key(account)), let pins = try? JSONCoders.decode(HomePins.self, from: data) else {
            return HomePins()
        }
        return pins
    }

    func save(_ pins: HomePins, account: String) {
        guard let data = try? JSONCoders.encode(pins) else { return }
        defaults.set(data, forKey: Self.key(account))
    }

    static func key(_ account: String) -> String { "cmux.home.pins.\(account)" }

    /// The conversations the user marked unread (Mark as Unread), per account
    /// (`cmux.home.unreadMarks.<account>`). The owner keeps unread as a read cursor that only
    /// moves forward and the daemon's proxy refuses `inbox.mark_unread`, so the mark lives here
    /// beside the pins until the proxy forwards it.
    func unreadMarks(account: String) -> Set<ConversationID> {
        guard let data = defaults.data(forKey: Self.marksKey(account)),
              let marks = try? JSONCoders.decode(Set<ConversationID>.self, from: data) else { return [] }
        return marks
    }

    func save(unreadMarks: Set<ConversationID>, account: String) {
        guard let data = try? JSONCoders.encode(unreadMarks) else { return }
        defaults.set(data, forKey: Self.marksKey(account))
    }

    static func marksKey(_ account: String) -> String { "cmux.home.unreadMarks.\(account)" }

    /// The conversations the user deleted from the list (Delete Conversation…, a swipe, `cmux home hide`),
    /// per account (`cmux.home.hidden.<account>`), each with its newest message then. As in Messages'
    /// Recently Deleted the conversation still exists: a newer message lists it again, and
    /// Show Hidden Conversations lists them all again.
    func hidden(account: String) -> [ConversationID: Seq] {
        guard let data = defaults.data(forKey: Self.hiddenKey(account)),
              let hidden = try? JSONCoders.decode([ConversationID: Seq].self, from: data) else { return [:] }
        return hidden
    }

    func save(hidden: [ConversationID: Seq], account: String) {
        guard let data = try? JSONCoders.encode(hidden) else { return }
        defaults.set(data, forKey: Self.hiddenKey(account))
    }

    static func hiddenKey(_ account: String) -> String { "cmux.home.hidden.\(account)" }
}

/// The data source of the Home sidebar (the vendored MessagesLab sidebar
/// reads it): the model from HomeStore's rows, the pins, the search text,
/// and the user's choices (select a conversation, pin, start a DM). With an
/// owner that serves `home-inbox` (`inboxes`: the Chief home's local rows and
/// the build daemon's Cloud rows), the conversations take their kind, name,
/// unread, pins, marks, mute and order from the owners' rows; conversations no
/// owner lists keep this Mac's pins and marks.
@Observable @MainActor
public final class HomeSidebarSource: HomeUnreadConversationsProviding {
    @ObservationIgnored private let store: HomePinStore
    @ObservationIgnored private let inboxes: [HomeInboxSource]
    @ObservationIgnored private let account: @MainActor () -> String
    @ObservationIgnored private let rows: @MainActor () -> [InboxRow]
    @ObservationIgnored private let me: @MainActor () -> ParticipantID?
    @ObservationIgnored private let contacts: @MainActor () -> [HomeContact]
    /// Each local Chief's own avatar by participant id (`HomeChiefAvatars`), for its row alone.
    @ObservationIgnored private let chiefAvatars: @MainActor () -> [String: HomeChiefAvatar]
    /// The avatar a Chief that sets none draws (the bundled cat).
    @ObservationIgnored private let defaultChiefAvatar: @MainActor () -> HomeChiefAvatar?
    /// Each local Chief's engine by participant id (`HomeChiefHarnesses`), for the rows' badges.
    @ObservationIgnored private let chiefHarnesses: @MainActor () -> [String: String]
    /// The main Chief and where each Chief runs (``HomeChiefRoster``).
    @ObservationIgnored private let chiefRoster: @MainActor () -> HomeChiefRoster
    /// Each Chief's own name by its conversation (the user renamed it), over the title its row has.
    @ObservationIgnored private let chiefNames: @MainActor () -> [ConversationID: String]
    @ObservationIgnored private let timeFormatters = HomeListTimeFormatterCache()
    public var query = ""
    public private(set) var pins = HomePins() {
        didSet { pinsRevision &+= 1 }
    }
    /// Conversations shown unread by the user's Mark as Unread until they open or read them.
    public private(set) var unreadMarks: Set<ConversationID> = []
    /// Conversations deleted from the list, with their newest message then (``HomePinStore/hidden(account:)``).
    public private(set) var hidden: [ConversationID: Seq] = [:] {
        didSet { hiddenRevision &+= 1 }
    }
    @ObservationIgnored private var pinsRevision = 0
    @ObservationIgnored private var hiddenRevision = 0
    @ObservationIgnored private var debugRowsRevision = 0
    @ObservationIgnored private var pinnedCache: PinnedCache?
    @ObservationIgnored private var pinnedCacheCleanupScheduled = false
    @ObservationIgnored public var onSelect: (ConversationID) -> Void = { _ in }
    @ObservationIgnored public var onStart: (HomeContact) -> Void = { _ in }
    /// This Mac's marks changed here (a Mark as Unread or Read of a row no owner lists): other
    /// sources over the same account read them again (``reloadMarks()``).
    @ObservationIgnored public var onMarksChanged: () -> Void = {}
    #if DEBUG || CMUX_BENCH_HOOKS
    /// DEBUG: conversations listed besides the store's (`debug.home.sidebar_fixture`).
    @ObservationIgnored public var debugRows: [InboxRow] = [] {
        didSet { debugRowsRevision &+= 1 }
    }
    /// DEBUG: team members listed besides the directory's (`debug.home.sidebar_fixture` `team`).
    @ObservationIgnored public var debugTeam: [HomeContact] = []
    #endif

    @ObservationIgnored private let inboxKeys: [String]

    public init(store: HomePinStore, inboxes: [HomeInboxSource] = [], account: @escaping @MainActor () -> String,
         rows: @escaping @MainActor () -> [InboxRow],
         me: @escaping @MainActor () -> ParticipantID?, contacts: @escaping @MainActor () -> [HomeContact],
         chiefAvatars: @escaping @MainActor () -> [String: HomeChiefAvatar] = { [:] },
         defaultChiefAvatar: @escaping @MainActor () -> HomeChiefAvatar? = { nil },
         chiefHarnesses: @escaping @MainActor () -> [String: String] = { [:] },
         chiefRoster: @escaping @MainActor () -> HomeChiefRoster = { HomeChiefRoster() },
         chiefNames: @escaping @MainActor () -> [ConversationID: String] = { [:] }) {
        self.store = store
        self.inboxes = inboxes
        self.inboxKeys = inboxes.map(HomeSidebarLaunchSnapshot.key)
        self.account = account
        self.rows = rows
        self.me = me
        self.contacts = contacts
        self.chiefAvatars = chiefAvatars
        self.defaultChiefAvatar = defaultChiefAvatar
        self.chiefHarnesses = chiefHarnesses
        self.chiefRoster = chiefRoster
        self.chiefNames = chiefNames
    }

    /// The owners' replies (nil: that owner does not serve `home-inbox`), for observers of the list.
    public var ownerRows: [HomeInboxRequest.Response?] { inboxes.map(\.reply) }

    /// What the list shows now beyond the conversations, for the next launch's first frame
    /// (`HomeSidebarLaunchCache`). `archivedChiefs` is the directory's.
    public func launchSnapshot(archivedChiefs: Set<String>) -> HomeSidebarLaunchSnapshot {
        var replies: [String: HomeInboxRequest.Response] = [:]
        for (inbox, key) in zip(inboxes, inboxKeys) { if let reply = inbox.reply { replies[key] = reply } }
        return HomeSidebarLaunchSnapshot(account: account(), replies: replies, chiefAvatars: chiefAvatars(),
                                         chiefHarnesses: chiefHarnesses(), archivedChiefs: archivedChiefs, roster: chiefRoster())
    }

    /// The store's rows (plus DEBUG fixture rows).
    private func listed() -> [InboxRow] {
        #if DEBUG
        return debugRows.isEmpty ? rows() : rows() + debugRows
        #else
        return rows()
        #endif
    }

    public func model(now: Date = Date()) -> HomeSidebarModel { model(query: query, now: now) }

    /// The people the list offers (plus DEBUG fixture teammates).
    private func people() -> [HomeContact] {
        #if DEBUG
        return debugTeam.isEmpty ? contacts() : debugTeam + contacts()
        #else
        return contacts()
        #endif
    }

    /// Whether `row` stays listed: not deleted, or a message came after the delete.
    private func shows(_ row: InboxRow) -> Bool {
        guard let seq = hidden[row.id] else { return true }
        return row.summary.lastSeq > seq
    }

    private func model(query: String, now: Date) -> HomeSidebarModel {
        pinnedCache = nil
        let listed = listed().filter(shows)
        let replies = inboxes.compactMap(\.reply)
        guard !replies.isEmpty else {
            return HomeSidebarModel(rows: listed, pins: pins, me: me(), query: query, contacts: people(),
                                    unreadMarks: unreadMarks, chiefAvatars: chiefAvatars(), defaultChiefAvatar: defaultChiefAvatar(),
                                    chiefHarnesses: chiefHarnesses(), chiefRoster: chiefRoster(), chiefNames: chiefNames(), now: now,
                                    timeFormatters: timeFormatters)
        }
        let owned = HomeInboxMapping.ordered(replies.map(\.rows))
        let list = HomeInboxMapping(owned: owned, listed: listed, pins: pins, unreadMarks: unreadMarks)
        var model = HomeSidebarModel(ordered: list.rows.filter(shows), pinned: list.pinned, me: me(), query: query, contacts: people(),
                                     unreadMarks: list.unreadMarks, chiefAvatars: chiefAvatars(), defaultChiefAvatar: defaultChiefAvatar(),
                                     chiefHarnesses: chiefHarnesses(), chiefRoster: chiefRoster(), chiefNames: chiefNames(), now: now,
                                     timeFormatters: timeFormatters)
        model.cloudState = replies.compactMap(\.cloud).first { $0 != "not_asked" }
        return model
    }

    func select(_ id: ConversationID) { onSelect(id) }

    func start(with contact: HomeContact) { onStart(contact) }

    /// The owner whose rows list `id` (its pins and marks are that owner's).
    private func owner(of id: ConversationID) -> HomeInboxSource? {
        inboxes.first { $0.rows?.contains { $0.id == id.rawValue } == true }
    }

    private func pinnedCacheKey() -> PinnedCacheKey {
        PinnedCacheKey(
            inboxRevisions: inboxes.map(\.revision),
            pinsRevision: pinsRevision,
            hiddenRevision: hiddenRevision,
            debugRowsRevision: debugRowsRevision
        )
    }

    /// One id-to-pinned lookup for the current pass, cached until any input changes or the turn ends.
    private func currentPinnedIDs() -> Set<ConversationID> {
        // Touch observed inputs (O(1)) so SwiftUI callers track them even on a cache hit.
        _ = pins
        _ = hidden
        for inbox in inboxes { _ = inbox.reply }

        let key = pinnedCacheKey()
        if let cache = pinnedCache, cache.key == key {
            return cache.pinned
        }

        let visible = listed().filter(shows)
        let owned = inboxes.compactMap(\.rows).flatMap { $0 }
        let resolved = HomeInboxMapping.pinnedIDs(owned: owned, listed: visible, pins: pins)
        pinnedCache = PinnedCache(key: key, pinned: resolved)
        if !pinnedCacheCleanupScheduled {
            pinnedCacheCleanupScheduled = true
            // task-owner: one coalesced end-of-turn clear for the pinned-id lookup; ends after clearing
            // main-hop-allow: this source holds no scheduler; the hop only drops a derived lookup (O(1), no model or observed write), one per pass
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.pinnedCacheCleanupScheduled = false
                self.pinnedCache = nil
            }
        }
        return resolved
    }

    /// Whether `id` shows in the pinned grid: the same pinned set as ``model(now:)`` (via
    /// ``HomeInboxMapping/pinnedIDs(owned:listed:pins:)``), cached for the pass so each query is O(1)
    /// and never builds the display model (RFD 0226).
    public func isPinned(_ id: ConversationID) -> Bool {
        currentPinnedIDs().contains(id)
    }

    /// Pins or unpins `id`: with the owner when it lists `id`, else for this account on this Mac.
    /// Pinning a conversation that is already pinned changes nothing: it keeps its place.
    public func setPinned(_ on: Bool, _ id: ConversationID) {
        if let inbox = owner(of: id) { return inbox.setPinned(on, id.rawValue) }
        guard let row = listed().first(where: { $0.id == id }) else { return }
        // This Mac's pins as stored now: the one-time move (HomePinMigration) may have taken some since the last read.
        pins = store.pins(account: account())
        pins.setPinned(on, row)
        store.save(pins, account: account())
    }

    /// Puts `id` at `index` of the pinned grid (a drag: a new place, or a row pinned there). The whole
    /// grid in its new order gets one numbering (the owners' scale: now in milliseconds plus the tile's
    /// index), each pin kept by its own keeper: the owner that lists it, else this account on this Mac.
    /// So the drawn order holds across both owners and this Mac's pins, and after a relaunch.
    public func place(_ id: ConversationID, at index: Int) {
        let request = PlaceRequest(pinned: model(query: "", now: Date()).pinned.map(\.id.rawValue), id: id.rawValue, index: index,
                                   base: HomeInboxSource.now(), inboxes: inboxes.map { $0.rows?.map(\.id) })
        let plan: PlacePlan = dockRule("dock.sidebar_place", request, fallback: PlacePlan(inboxes: [], local: []))
        for (inbox, mine) in zip(inboxes, plan.inboxes) where !mine.isEmpty {
            inbox.place(mine.map { (id: $0.id, position: $0.position) })
        }
        // Only rows no owner lists are this Mac's to keep: an owner's pin kept here would move to it again.
        guard !plan.local.isEmpty else { return }
        pins = store.pins(account: account())
        pins.arrange(plan.local.map { ConversationID($0.id) }, positions: plan.local.map(\.position))
        store.save(pins, account: account())
    }

    /// Marks `id` unread (Mark as Unread) or clears the mark (Mark as Read, opening it): with the
    /// owner when it lists `id`, else for this account on this Mac.
    public func setMarkedUnread(_ on: Bool, _ id: ConversationID) {
        if let inbox = owner(of: id) { return inbox.setMarkedUnread(on, id.rawValue) }
        let marks: [String]? = dockRule("dock.sidebar_mark_unread", MarkRequest(on: on, id: id.rawValue, marks: unreadMarks.map(\.rawValue).sorted()),
                                        fallback: nil)
        guard let marks else { return }
        unreadMarks = Set(marks.map { ConversationID($0) })
        store.save(unreadMarks: unreadMarks, account: account())
        onMarksChanged()
    }

    /// The conversations the list dots, unfiltered by the search (``HomeSidebarModel/unreadConversations``), from the
    /// same rows, pins and marks as ``model(now:)`` but with none of its display work (the Dock badge reads it at launch).
    public var unreadConversationRawIDs: [String] { unreadConversations.map(\.rawValue) }

    public var unreadConversations: [ConversationID] {
        let listed = listed().filter(shows)
        let replies = inboxes.compactMap(\.reply)
        guard !replies.isEmpty else {
            let (pinned, rest) = pins.split(listed)
            return HomeSidebarModel.unreadConversations(pinned: pinned, rest: rest, unreadMarks: unreadMarks,
                                                        mainChief: pins.leading(chiefRoster().main))
        }
        let list = HomeInboxMapping(owned: HomeInboxMapping.ordered(replies.map(\.rows)), listed: listed, pins: pins, unreadMarks: unreadMarks)
        let rows = list.rows.filter(shows)
        return HomeSidebarModel.unreadConversations(pinned: rows.filter { list.pinned.contains($0.id) },
                                                    rest: rows.filter { !list.pinned.contains($0.id) },
                                                    unreadMarks: list.unreadMarks, mainChief: nil)
    }

    /// Reads this account's marks again (another source changed them).
    public func reloadMarks() {
        let marks = store.unreadMarks(account: account())
        if marks != unreadMarks { unreadMarks = marks }
    }

    /// Hide Alerts or Show Alerts for `id`, with the owner that lists it (Cloud conversations only).
    public func setMuted(_ on: Bool, _ id: ConversationID) {
        owner(of: id)?.setMuted(on, id.rawValue)
    }

    /// Whether `id` can be muted (a Cloud DM or group listed by its owner).
    public func canMute(_ id: ConversationID) -> Bool { owner(of: id)?.canMute(id.rawValue) == true }

    /// Whether `id`'s alerts are hidden, as its owner lists it (or this Mac's last Hide Alerts).
    public func isMuted(_ id: ConversationID) -> Bool {
        owner(of: id)?.rows?.first { $0.id == id.rawValue }?.muted ?? false
    }

    /// Deletes `id` from the list (it is hidden until a newer message or Show Hidden Conversations).
    /// False when no listed conversation is `id`.
    @discardableResult
    public func hide(_ id: ConversationID) -> Bool {
        let rows = listed().filter { $0.id == id }.map { SeqRow(id: $0.id.rawValue, lastSeq: $0.summary.lastSeq) }
        let stored = store.hidden(account: account())
        let request = HideRequest(id: id.rawValue, rows: rows,
                                  hidden: Dictionary(stored.map { ($0.key.rawValue, $0.value) }, uniquingKeysWith: { first, _ in first }))
        let next: [String: Seq]? = dockRule("dock.sidebar_hide", request, fallback: nil)
        guard let next else { return false }
        hidden = Dictionary(next.map { (ConversationID($0.key), $0.value) }, uniquingKeysWith: { first, _ in first })
        store.save(hidden: hidden, account: account())
        return true
    }

    /// Lists `id` again after ``hide(_:)`` (its toast's Undo), across launches too.
    public func unhide(_ id: ConversationID) {
        var next = store.hidden(account: account())
        guard next.removeValue(forKey: id) != nil else { if hidden != next { hidden = next }; return }
        hidden = next; store.save(hidden: hidden, account: account())
    }

    /// Lists every deleted conversation again; returns how many were hidden.
    @discardableResult
    public func unhideAll() -> Int {
        let count = store.hidden(account: account()).count
        hidden = [:]
        store.save(hidden: [:], account: account())
        return count
    }

    /// The signed-in account changed: its own pins, unread marks and deleted conversations.
    public func reloadPins() {
        pins = store.pins(account: account())
        unreadMarks = store.unreadMarks(account: account())
        hidden = store.hidden(account: account())
    }

    private nonisolated struct PinnedCacheKey: Equatable {
        var inboxRevisions: [Int]
        var pinsRevision: Int
        var hiddenRevision: Int
        var debugRowsRevision: Int
    }
    private nonisolated struct PinnedCache {
        var key: PinnedCacheKey
        var pinned: Set<ConversationID>
    }
    private nonisolated struct PlaceRequest: Encodable {
        var pinned: [String]
        var id: String
        var index: Int
        var base: UInt64
        var inboxes: [[String]?]
    }
    private nonisolated struct Placed: Decodable { var id: String; var position: UInt64 }
    private nonisolated struct PlacePlan: Decodable { var inboxes: [[Placed]]; var local: [Placed] }
    private nonisolated struct MarkRequest: Encodable { var on: Bool; var id: String; var marks: [String] }
    private nonisolated struct SeqRow: Encodable { var id: String; var lastSeq: Seq }
    private nonisolated struct HideRequest: Encodable { var id: String; var rows: [SeqRow]; var hidden: [String: Seq] }
}
