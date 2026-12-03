import CmuxDomain
import CmuxMobileChief
import CmuxMobileLive
import CmuxMobileModel
import Foundation
import Observation

/// `ChiefRepository` over the old Chief sources: the account's Cloud Chiefs
/// (`ChiefSources.shared.cloudChiefs`, with the open one's live session `ChiefSources.shared.cloud`)
/// and the Chiefs of the Mac the phone is focused on (`MacHomeFeed.shared`'s Chief rows, with the
/// Mac Chief's live session `ChiefSources.shared.mac`). The coordinator starts and feeds both.
///
/// The old layer talks to one Mac's Chiefs at a time (the focused Mac's link carries them), so
/// the Mac Chiefs here are that Mac's, not every connected Mac's.
///
/// Pins and the person's Mark as Unread are the Mac's (`MacHomeFeed.setPinned`,
/// `setMarkedUnread`), so only a Mac's Chiefs offer them. Delete from List is this phone's own
/// (`HiddenChiefs`): nothing in the old layer hides a Chief.
@MainActor
final class LiveChiefs: ChiefRepository {
    typealias Item = Chief

    private let store: AppStore
    private let coordinator: LiveCoordinator?
    private let sources = ChiefSources.shared
    private let home = MacHomeFeed.shared
    private let rows = LiveList<Chief>()
    private var tracking: Tracking?
    private let hidden: HiddenChiefs
    /// How many Chiefs the last projection kept off the list.
    private var hiddenNow = 0
    private var hiddenFollowers: [Int: AsyncStream<Int>.Continuation] = [:]
    private var nextFollower = 0

    init(store: AppStore, coordinator: LiveCoordinator?, accountID: String) {
        self.store = store
        self.coordinator = coordinator
        hidden = HiddenChiefs(accountID: accountID)
        tracking = Tracking { [weak self] in self?.project() }
    }

    func stop() {
        tracking?.cancel()
        tracking = nil
        for follower in hiddenFollowers.values { follower.finish() }
        hiddenFollowers = [:]
    }

    // MARK: Ids

    private static func cloudID(_ chief: String) -> String { "cloud:\(chief)" }
    private static func macID(_ mac: String, _ conversation: String) -> String { "mac:\(mac):\(conversation)" }

    /// What a Chief id names in the old layer.
    private enum Place {
        /// The Cloud Chief with this agent id; `session` when it is the one this phone has open.
        case cloud(CloudChief, session: ChiefSession?)
        /// A Chief row of the focused Mac's Home list; `session` when it is the Mac's own Chief.
        case mac(conversation: String, session: ChiefSession?)
    }

    private func place(_ id: Chief.ID) -> Place? {
        if id.hasPrefix("cloud:") {
            let chiefID = String(id.dropFirst("cloud:".count))
            guard let chief = sources.cloudChiefs.first(where: { $0.id == chiefID }) else { return nil }
            return .cloud(chief, session: sources.cloudChief?.id == chiefID ? sources.cloud : nil)
        }
        guard let mac = home.macID ?? sources.mac.macID, id.hasPrefix("mac:\(mac):") else { return nil }
        let conversation = String(id.dropFirst("mac:\(mac):".count))
        return .mac(conversation: conversation, session: isMacChief(conversation) ? sources.mac : nil)
    }

    /// Whether a conversation of the Mac's list is the Mac's own Chief (the one with a live session).
    private func isMacChief(_ conversation: String) -> Bool {
        conversation == sources.mac.conversationID || conversation == home.macChiefID
    }

    // MARK: The projection

    private func project() {
        var chiefs: [Chief] = []
        // The person's pin order: the Mac numbers its pins; a lower number is an older pin.
        var pinOrder: [Chief.ID: UInt64] = [:]
        let open = sources.cloudChief?.id
        for chief in sources.cloudChiefs {
            let session = chief.id == open ? sources.cloud : nil
            chiefs.append(Chief(
                id: Self.cloudID(chief.id),
                name: chief.displayName.isEmpty ? "Chief" : chief.displayName,
                home: .cloud,
                // Only the open Cloud Chief has a live conversation; the others show their name.
                preview: session.flatMap(Self.preview),
                lastActivity: session?.lastMessage?.sentAt,
                unreadCount: session?.unreadCount ?? 0,
                needsYou: session?.needsYou ?? false,
                isTyping: session?.isWorking ?? false,
                isMuted: session?.isMuted ?? false,
                isMain: chief.isDefault,
                avatar: session?.avatar
            ))
        }
        if let mac = home.macID ?? sources.mac.macID {
            let name = store.activeTeam?.macs.first { $0.id == mac }?.name ?? sources.mac.macName ?? "Mac"
            let listed = (home.rows ?? []).filter { $0.kind == .chief }
            for row in listed {
                let session = isMacChief(row.id) ? sources.mac : nil
                chiefs.append(Chief(
                    id: Self.macID(mac, row.id),
                    name: row.title,
                    home: .mac(id: mac, name: name),
                    preview: row.preview.isEmpty ? nil : Self.reduced(row.preview),
                    lastActivity: row.activityAt,
                    unreadCount: row.unreadCount,
                    needsYou: row.chiefState == .waiting || (session?.needsYou ?? false),
                    isTyping: row.isWorking || (session?.isWorking ?? false),
                    isMuted: row.isMuted,
                    isPinned: row.isPinned,
                    // With no Cloud Chief, the Mac's own Chief is the account's main one.
                    isMain: session != nil && sources.cloudChiefs.isEmpty,
                    avatar: session?.avatar
                ))
                if row.isPinned { pinOrder[Self.macID(mac, row.id)] = row.pinPosition ?? .max }
            }
            // The Mac's list is not in yet: its own Chief is still reachable, as on the old Home.
            if home.rows == nil, let conversation = sources.mac.conversationID ?? home.macChiefID {
                let session = sources.mac
                chiefs.append(Chief(
                    id: Self.macID(mac, conversation),
                    name: session.title ?? "Chief",
                    home: .mac(id: mac, name: name),
                    preview: Self.preview(session),
                    lastActivity: session.lastMessage?.sentAt,
                    unreadCount: session.unreadCount,
                    needsYou: session.needsYou,
                    isTyping: session.isWorking,
                    isMuted: session.isMuted,
                    isMain: sources.cloudChiefs.isEmpty,
                    avatar: session.avatar
                ))
            }
        }
        var seen = Set<String>()
        let listed = chiefs.filter { seen.insert($0.id).inserted }
        // A hidden Chief lists again once it has a newer message than when it was hidden.
        let shown = listed.filter { !hidden.hides($0) }
        setHiddenCount(listed.count - shown.count)
        // The pinned ones first, in the person's pin order, then the others, newest activity first.
        rows.replace(with: shown.sorted { a, b in
            if a.isPinned != b.isPinned { return a.isPinned }
            if a.isPinned, pinOrder[a.id] != pinOrder[b.id] { return (pinOrder[a.id] ?? .max) < (pinOrder[b.id] ?? .max) }
            return Self.newestFirst(a, b)
        })
    }

    private func setHiddenCount(_ count: Int) {
        guard count != hiddenNow else { return }
        hiddenNow = count
        for follower in hiddenFollowers.values { follower.yield(count) }
    }

    /// Newest activity first; a Chief with no message yet after those, by name.
    private static func newestFirst(_ a: Chief, _ b: Chief) -> Bool {
        switch (a.lastActivity, b.lastActivity) {
        case let (x?, y?) where x != y: return x > y
        case (_?, nil): return true
        case (nil, _?): return false
        default:
            let order = a.name.localizedStandardCompare(b.name)
            return order == .orderedSame ? a.id < b.id : order == .orderedAscending
        }
    }

    /// A session's newest message as a preview; nil before the first message.
    private static func preview(_ session: ChiefSession) -> String? {
        session.lastMessage == nil ? nil : reduced(session.preview)
    }

    /// One short plain line of a message.
    private static func reduced(_ text: String) -> String {
        let line = text.split(whereSeparator: \.isNewline).first { !$0.allSatisfy(\.isWhitespace) }.map(String.init) ?? ""
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        return trimmed.count > 200 ? String(trimmed.prefix(200)) + "…" : trimmed
    }

    /// Whether the Chiefs are known: the Cloud list was read (or there is no Cloud), and the
    /// focused Mac, when a link to one is up, sent its list.
    private var isSettled: Bool {
        if !rows.rows.isEmpty { return true }
        if case .looking = sources.cloudState { return false }
        if let coordinator, let mac = coordinator.focusedMacID, store.macConnection[mac] == .connected, home.rows == nil {
            return false
        }
        return true
    }

    // MARK: PagedRepository

    func page(after cursor: String?) async throws -> Page<Chief> {
        if cursor == nil {
            // The Cloud list is read again, so a Chief archived on another device leaves here too.
            sources.recheck()
            _ = await waitUntil(timeout: .seconds(10)) { [weak self] in self?.isSettled ?? true }
            if rows.rows.isEmpty, case let .unavailable(reason, .retry?) = sources.cloudState {
                // The old layer's own sentence for why the Cloud did not answer.
                throw UserFacingError(title: "Couldn't load your Chiefs", message: reason)
            }
        }
        return rows.page(after: cursor)
    }

    func changes() -> AsyncStream<[ListChange<Chief>]> { rows.changes() }

    func cachedFirstPage() -> Page<Chief>? {
        rows.rows.isEmpty ? nil : rows.page(after: nil)
    }

    // MARK: ChiefRepository

    func create() async throws(UserFacingError) -> Chief {
        // The old layer makes Cloud Chiefs only, and only where the service runs their brains.
        guard sources.brainsAvailable, !sources.isChanging else { throw UserFacingError.notAvailableYet("A new Chief") }
        let before = Set(sources.cloudChiefs.map(\.id))
        await sources.createChief(named: "")
        if let reason = sources.changeError {
            throw UserFacingError(title: "Couldn't start a new Chief", message: reason)
        }
        // The create is followed by a read of the account's list; the new Chief is the one it adds.
        _ = await waitUntil(timeout: .seconds(15)) { [sources] in sources.cloudChiefs.contains { !before.contains($0.id) } }
        project()
        guard let made = sources.cloudChiefs.first(where: { !before.contains($0.id) }),
              let chief = rows.rows.first(where: { $0.id == Self.cloudID(made.id) }) else {
            throw UserFacingError(title: "Couldn't start a new Chief", message: "Try again.")
        }
        return chief
    }

    func rename(_ id: Chief.ID, to name: String) async throws(UserFacingError) {
        let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return }
        // Only the Mac's own Chief can be renamed from the old layer (its conversation's title).
        guard case let .mac(_, session?)? = place(id) else { throw UserFacingError.notAvailableYet("Renaming this Chief") }
        do {
            try await session.rename(title)
        } catch {
            throw UserFacingError(title: "Couldn't rename the Chief", message: OldErrorWords.message(error))
        }
        home.refresh()
    }

    func delete(_ id: Chief.ID) async throws(UserFacingError) {
        throw UserFacingError.notAvailableYet("Deleting a Chief")
    }

    func setMuted(_ muted: Bool, for id: Chief.ID) async throws(UserFacingError) {
        // Hide Alerts is the open conversation's setting: the Mac's own Chief, or the Cloud
        // Chief this phone has open.
        let session: ChiefSession
        switch place(id) {
        case let .cloud(_, open?)?: session = open
        case let .mac(_, open?)?: session = open
        default: throw UserFacingError.notAvailableYet("Muting this Chief")
        }
        guard session.isMuted != muted else { return }
        let outcome = MuteOutcome()
        session.setMuted(muted) { outcome.rejected = true }
        let saved = await waitUntil(timeout: .seconds(8)) { outcome.rejected || session.isMuted == muted }
        guard saved, !outcome.rejected else {
            throw UserFacingError(title: muted ? "Couldn't mute the Chief" : "Couldn't unmute the Chief", message: "Try again.")
        }
        home.refresh()
    }

    func markRead(_ id: Chief.ID) async {
        switch place(id) {
        case let .mac(conversation, session)?:
            session?.markSeen()
            // The Mac moves the read cursor to the newest message and clears the unread mark.
            home.markRead(conversation)
        case let .cloud(_, session?)?:
            session.markSeen()
            session.store.markNewestRead()
        case .cloud(_, nil)?, nil:
            break
        }
    }
}

extension LiveChiefs {
    /// The conversation of a Chief in the focused Mac's list, when the list has it (the Mac takes
    /// pins and marks only for rows it listed).
    private func listedMacConversation(_ id: Chief.ID) -> String? {
        guard case let .mac(conversation, _)? = place(id), home.rows?.contains(where: { $0.id == conversation }) == true else {
            return nil
        }
        return conversation
    }

    func offers(_ action: ChiefListAction, for chief: Chief) -> Bool {
        switch action {
        case .read, .pin:
            // The Mac keeps the person's pins and unread marks; the Cloud's list has neither.
            return listedMacConversation(chief.id) != nil
        case .alerts:
            // Hide Alerts is a setting of a conversation this phone has open.
            switch place(chief.id) {
            case .cloud(_, _?)?, .mac(_, _?)?: return true
            default: return false
            }
        case .hide:
            return true
        }
    }

    func markUnread(_ id: Chief.ID) async throws(UserFacingError) {
        guard let conversation = listedMacConversation(id) else { throw UserFacingError.notAvailableYet("Marking this Chief unread") }
        home.setMarkedUnread(true, conversation)
    }

    func setPinned(_ pinned: Bool, for id: Chief.ID) async throws(UserFacingError) {
        guard let conversation = listedMacConversation(id) else {
            throw UserFacingError.notAvailableYet(pinned ? "Pinning this Chief" : "Unpinning this Chief")
        }
        home.setPinned(pinned, conversation)
        project()
    }

    func hide(_ id: Chief.ID) async throws(UserFacingError) {
        guard let chief = rows.rows.first(where: { $0.id == id }) else { return }
        hidden.hide(chief)
        project()
    }

    func hiddenCount() -> AsyncStream<Int> {
        let (stream, continuation) = AsyncStream.makeStream(of: Int.self)
        nextFollower += 1
        let id = nextFollower
        hiddenFollowers[id] = continuation
        continuation.onTermination = { [weak self] _ in
            Task { @MainActor in self?.hiddenFollowers[id] = nil }
        }
        continuation.yield(hiddenNow)
        return stream
    }

    func showHidden() async {
        hidden.showAll()
        project()
    }
}

/// Whether the old layer refused a Hide Alerts change (it reports a refusal, never a success).
@MainActor
@Observable
private final class MuteOutcome {
    var rejected = false
}
