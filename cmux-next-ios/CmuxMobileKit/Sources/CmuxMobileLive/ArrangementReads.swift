import CmuxMobileModel
import Foundation
#if canImport(CmuxMobileLinkFFI)
import CmuxMobileLinkFFI
#endif

/// What one line holds of its Mac's arrangement replies (`list-personal`, `sidebar.get`), so a
/// change on the Mac costs the rows that changed and not both replies whole again.
///
/// Before, the list read `list-personal`, `sidebar_layout.get` and `sidebar.get` whole after
/// every coarse event (`WorkspaceSync.loadArrangementIfStale`). While a Mac with 1,200 to 1,400
/// workspaces added 100 in a minute over a slow link (1.5 Mbit/s, 150 ms; 2026-12-11), that was
/// 26 to 30 `list-personal` replies of 65 to 73 KB and 24 to 30 `sidebar.get` replies of 38 to
/// 41 KB on the wire: about 3 MB for 100 new rows.
///
/// Now, with a Mac that says it can:
/// - `sidebar-doc-deltas-v1`: the daemon sends the document's changed rows on the subscription
///   (`sidebar-doc-changed`), and `SidebarDocumentFollower` (Rust) merges them into the reply
///   held. The document is read whole only at a bind, after a lost subscription, after the
///   phone's own change, and when the rows do not follow what is held.
/// - `list-personal-known-v1`: the read names the reply held (`known`), and a Mac whose personal
///   state has not moved answers `unchanged` in a few bytes.
/// - `personal-deltas-v1`: `personal-changed` carries what changed in the order (rows removed,
///   rows placed after the row before them) and the revision it follows, and `PersonalRowsFollow`
///   (Rust) patches the `list-personal` reply held. Read whole at a bind, and whenever the event
///   does not follow the reply held or carries no change set (a group, profile or pin change, an
///   older Mac, a lost event): 100 workspaces added on a Mac with 1,204 were 100 whole replies,
///   3.48 MB, before (2026-12-14).
///
/// Swift holds the bytes and asks; which bytes are the Mac's is decided in Rust and on the Mac.
struct ArrangementReads {
    /// The client capability that asks for `sidebar-doc-changed` events, and the daemon's for sending them.
    nonisolated static let documentDeltasCapability = "sidebar-doc-deltas-v1"
    /// The daemon's capability for `known` on `list-personal`.
    nonisolated static let personalKnownCapability = "list-personal-known-v1"
    /// The client capability that asks for change sets on `personal-changed`, and the daemon's for sending them.
    nonisolated static let personalDeltasCapability = "personal-deltas-v1"

    /// What a `list-personal` reply says of itself: sent back as `known`. The phone only echoes it.
    struct PersonalKnown: Sendable, Equatable {
        var registryID: String
        var revision: Int

        /// From a whole reply to a request with `known`; nil when it names no registry or revision.
        init?(reply: Data) {
            guard let object = try? JSONSerialization.jsonObject(with: reply) as? [String: Any],
                  object["ok"] as? Bool != false else { return nil }
            let data = object["data"] as? [String: Any] ?? object
            guard let registryID = data["registry_id"] as? String, let revision = data["personal_revision"] as? Int else { return nil }
            self.registryID = registryID
            self.revision = revision
        }

        var params: [String: Any] { ["registry_id": registryID, "personal_revision": revision] }
    }

    /// The `list-personal` reply held, and what it says of itself.
    var personal: Data?
    var personalKnown: PersonalKnown?
    /// The follower of `personal`; nil until this line's first read, and when the reply is read
    /// whole after each change (an older Mac, the switch off, rows it does not follow).
    var personalFollower: PersonalRowsFollow?
    /// The `sidebar.get` reply held: as read, then as the follower wrote it after each event.
    var document: Data?
    /// The document's follower; nil when the document is read whole after each change (an older
    /// Mac, no document, a document this build does not read whole).
    var follower: SidebarDocumentFollower?
    /// The next arrangement read asks the document whole whatever the follower holds.
    var documentStale = true

    /// Whether a coarse event (`tree-changed`, `layout-changed`, a delta with no entity) asks for
    /// the arrangement again. Not while this line follows both replies: the Mac sends every change
    /// of the personal rows (`personal-changed`, chained by revision) and of the document
    /// (`sidebar-doc-changed`) to it, and an event that does not follow what is held asks by itself.
    ///
    /// It did ask, and that was two whole `list-personal` reads for each workspace the Mac app
    /// added (a fleet pair, 2026-12-15: 56 for 28 adds): the app's add is two personal events with
    /// a `tree-changed` between them, so the read found the Mac one revision past the reply held
    /// (not `unchanged`), and the second event did not follow the reply that read brought.
    var coarseEventReads: Bool {
        personalFollower == nil || follower == nil || documentStale
    }

    /// The line goes: the next one reads the document again. The personal reply stays for a line
    /// to the same Mac (its `known` gets `unchanged` when nothing moved).
    mutating func lineEnded(sameMac: Bool) {
        if !sameMac {
            personal = nil
            personalKnown = nil
        }
        // A new line is a new subscription: its first read makes the follower again.
        personalFollower = nil
        document = nil
        follower = nil
        documentStale = true
    }

    /// The capabilities this phone adds to `set-client-info`: unless their developer switch is off
    /// (`workspaces.sidebarDeltas`), and only in a build that can merge the rows.
    nonisolated static func capabilities(_ defaults: UserDefaults = .standard) -> [String] {
        guard SidebarDocumentFollower.available, defaults.string(forKey: "devswitch.workspaces.sidebarDeltas") != "off" else { return [] }
        return [documentDeltasCapability, personalDeltasCapability]
    }

    /// The params of a `list-personal` read: `known` (what is held, `{}` when nothing) for a Mac
    /// that takes it, nothing for an older one.
    nonisolated static func personalParams(known: PersonalKnown?, takesKnown: Bool) -> [String: Any] {
        takesKnown ? ["known": known?.params ?? [:]] : [:]
    }

    /// Whether `reply` is a sidebar document (`sidebar.get` of a Mac that keeps one).
    nonisolated static func isDocument(_ reply: Data?) -> Bool {
        guard let reply, let object = try? WorkspaceSync.checkResource(reply) else { return false }
        return SidebarArrangement.document(object) != nil
    }

    /// `held` with the document's parts read from `document`; nil when it is not a document.
    /// What `WorkspaceSync.arrangement(personal:layout:document:)` answers for the personal reply
    /// `held` was read from and this document.
    nonisolated static func arrangement(_ held: SidebarArrangement, document: Data) -> SidebarArrangement? {
        guard let object = try? WorkspaceSync.checkResource(document), let doc = SidebarArrangement.document(object) else { return nil }
        var next = held
        next.pins = doc.pins
        next.documentItems = doc.items
        next.documentRows = doc.rows
        next.documentGroups = doc.groups
        return next
    }

    /// `held` with the personal parts read from `personal` (a `list-personal` reply); nil when it
    /// is not one. What `WorkspaceSync.arrangement(personal:layout:document:)` answers for this
    /// reply and the document and layout `held` was read from.
    nonisolated static func arrangement(_ held: SidebarArrangement, personal: Data) -> SidebarArrangement? {
        guard let reply = try? WorkspaceSync.check(personal), let rows = SidebarArrangement.rows(personal: reply) else { return nil }
        var next = held
        next.rows = rows
        next.groups = SidebarArrangement.groups(personal: reply)
        next.rooms = SidebarArrangement.rooms(personal: reply)
        next.roomPins = SidebarArrangement.roomPins(personal: reply)
        return next
    }
}

/// One Mac's `list-personal` reply, kept current by the change sets its daemon puts on
/// `personal-changed`: the Rust follower (`cmux-mobile-link-ffi` `personal_rows.rs`), which
/// patches the reply only when the event follows the revision held and the rows after it are in
/// the order the Mac says they are.
struct PersonalRowsFollow: Sendable {
    enum Step: Sendable, Equatable {
        /// The change set is in: the reply now, as `list-personal` would answer it.
        case applied(Data)
        /// The event is at or below the revision held.
        case held
        /// The reply held may not be the Mac's: read `list-personal` again.
        case reread
    }

    #if canImport(CmuxMobileLinkFFI)
    private let follower: PersonalRowsFollower

    /// The follower of a whole `list-personal` reply; nil when its rows are not ones a change set applies to.
    init?(reply: Data) {
        guard let follower = personalRowsFollower(reply: reply) else { return nil }
        self.follower = follower
    }

    /// Takes one `personal-changed` event line.
    func apply(_ event: Data) -> Step {
        switch follower.apply(event: event) {
        case .applied(let reply): .applied(reply)
        case .held: .held
        case .reread: .reread
        }
    }
    #else
    init?(reply: Data) { return nil }
    func apply(_ event: Data) -> Step { .reread }
    #endif
}

/// One Mac's sidebar document, kept current by the rows its daemon sends: the Rust follower
/// (`cmux-mobile-link-ffi` `sidebar_doc.rs`), which patches the document only when the rows
/// follow the revision held and read back as sent.
struct SidebarDocumentFollower: Sendable {
    enum Step: Sendable, Equatable {
        /// The rows are in: the document now, as a `sidebar.get` reply.
        case applied(Data)
        /// The event is at or below the revision held.
        case held
        /// The document held may not be the Mac's: read `sidebar.get` again.
        case reread
    }

    #if canImport(CmuxMobileLinkFFI)
    /// Whether this build can merge rows (the Rust library is linked: the phone, not the Mac test host).
    nonisolated static let available = true
    private let follower: SidebarDocFollower

    /// The follower of a whole `sidebar.get` reply; nil when this build does not read it whole.
    init?(reply: Data) {
        guard let follower = sidebarDocFollower(reply: reply) else { return nil }
        self.follower = follower
    }

    /// Takes one `sidebar-doc-changed` event line.
    func apply(_ event: Data) -> Step {
        switch follower.apply(event: event) {
        case .applied(let document): .applied(document)
        case .held: .held
        case .reread: .reread
        }
    }
    #else
    nonisolated static let available = false
    init?(reply: Data) { return nil }
    func apply(_ event: Data) -> Step { .reread }
    #endif
}
