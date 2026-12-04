import Foundation

/// Where a new tab lands in its pane's strip (`tab-create-place-v1`).
///
/// Sent on `new-tab`, `new-conversation-tab` and `new-frontend-browser-tab`
/// (with `pane`, never with `workspace` or `split`) so the daemon spawns the
/// tab directly in its final slot with no post-create `move-tab`.
///
/// Wire invariant (cmux-tui `tab_place.rs`): exactly one of `after`,
/// `after_creation`, `before` or `start: true`; `joins: true` is only valid
/// with `after`, `after_creation` or `before`.
public struct TabPlace: Sendable, Hashable, Codable {
    /// Right after this daemon tab of the pane.
    public var after: SurfaceID?
    /// Right after the tab created by this earlier transaction on the same connection.
    public var afterCreation: ClientTransactionID?
    /// Right before this daemon tab of the pane.
    public var before: SurfaceID?
    /// `true`: first tab after any pinned tabs.
    public var start: Bool?
    /// `true`: join the tab group of the anchor named by `after`, `after_creation` or `before`.
    public var joins: Bool?

    private init(after: SurfaceID? = nil, afterCreation: ClientTransactionID? = nil,
                 before: SurfaceID? = nil, start: Bool? = nil, joins: Bool? = nil) {
        self.after = after
        self.afterCreation = afterCreation
        self.before = before
        self.start = start
        self.joins = joins
    }

    /// Right after daemon tab `surface` (after its tab group unless `joins` is true).
    public static func after(_ surface: SurfaceID, joins: Bool = false) -> TabPlace {
        TabPlace(after: surface, joins: joins ? true : nil)
    }

    /// Right after the tab created by `transaction` on this connection (after its group unless `joins` is true).
    public static func afterCreation(_ transaction: ClientTransactionID, joins: Bool = false) -> TabPlace {
        TabPlace(afterCreation: transaction, joins: joins ? true : nil)
    }

    /// Right before daemon tab `surface` (before its tab group unless `joins` is true).
    public static func before(_ surface: SurfaceID, joins: Bool = false) -> TabPlace {
        TabPlace(before: surface, joins: joins ? true : nil)
    }

    /// First slot after the pane's pinned tabs.
    public static var start: TabPlace { TabPlace(start: true) }

    enum CodingKeys: String, CodingKey {
        case after, before, start, joins
        case afterCreation = "after_creation"
    }
}
