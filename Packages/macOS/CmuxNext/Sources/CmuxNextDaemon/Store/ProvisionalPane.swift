import Foundation

/// A pane a split intent shows before the daemon has it (`split-client-keys-v1`). Its handle and
/// its tab's surface live far above the daemon's numeric ids, so neither can name a daemon
/// object; its public pane, tab and terminal ids are the client-minted ones the split request
/// sends, so the daemon's pane is recognized by its public id when it arrives.
public struct ProvisionalPane: Sendable, Hashable {
    /// Daemon pane handles count up from 1; provisional ones live far above them.
    private static let handleBase: UInt64 = 1 << 62
    /// The lowest stand-in handle: a pane handle at or above it is a stand-in.
    static let firstHandle: UInt64 = handleBase

    /// Whether `handle` is a stand-in's: a pane the daemon has not made, whose commands it refuses (`PaneNotReady`).
    public static func isStandIn(_ handle: PaneID) -> Bool { handle.rawValue >= firstHandle }
    @MainActor private static var next: UInt64 = 0

    /// The provisional pane's handle in the store.
    public let handle: PaneID
    /// `pane_<32 hex>`, sent as the split's `pane_id`.
    public let paneID: String
    /// `tab_<32 hex>`, sent as the split's `tab_id`.
    public let tabID: String
    /// The new terminal's host id (UUIDv4, 32 hex), sent as `terminal_id`.
    public let terminalID: String
    /// The surface of its provisional tab.
    public let surface: SurfaceID
    /// The tab it shows when it is not a terminal: a conversation tab under a provisional id
    /// (`conversation-tab-split-v1`), which the daemon's tab replaces when its pane arrives
    /// (`ProvisionalTab.echoed`). Nil: a terminal tab under `tabID` and `terminalID`.
    public let tab: TabSnapshot?
    /// `split_<32 hex>`, sent as the split's `split_id` (`split-client-split-id-v1`): the public
    /// id of the split it shows under, which the daemon's split keeps, so the daemon's layout
    /// names the split already shown.
    public let splitID: String
    /// Set when the pane opens as a new scrolling column after the target's column (New Column,
    /// `new-pane-right`) instead of splitting the target.
    public private(set) var column: ProvisionalColumn?
    /// Set when the pane opens as a new row below the target's row (New Row, `new-row`).
    public private(set) var row: ProvisionalRow?
    /// The folder its terminal opens in, when the create names one (the folder it sends): its stand-in tab shows it
    /// as its title from the key's frame, as the daemon's tab will, so nothing renames the tab when that one arrives
    /// (RESIZE VIDEOS T1). Nil: the daemon picks the folder; the stand-in shows the placeholder.
    public private(set) var cwd: String?
    /// Set when the pane wraps a whole split (`split-around-v1`, Insert New at a divider): the split shows
    /// that split and the new pane after it, where the split request names the split's last pane.
    public private(set) var around: SplitID?
    /// Set when the pane opens before the target on the split axis (Split Left, Split Up; `split {before: true}`,
    /// `split-before-v1`): the split shows it as its first side, where the daemon's split puts it.
    public private(set) var before = false
    /// Atomic split sizing policy (`split-sizing-policy-v1`): when `.even`, the optimistic split projection
    /// equalizes the same-axis chain in the same tree mutation as inserting the provisional pane.
    public private(set) var sizing: SplitSizingPolicy?

    /// This pane, its terminal opening in `cwd` (the create's own folder, ``cwd``).
    public func opening(in cwd: String?) -> ProvisionalPane {
        var pane = self
        pane.cwd = cwd
        return pane
    }

    /// This pane, wrapping split `around` whole instead of splitting its target alone (``around``).
    public func wrapping(_ around: SplitID?) -> ProvisionalPane {
        var pane = self
        pane.around = around
        return pane
    }

    /// This pane, opening before the target on the split axis when `before` (``before``).
    public func placed(before: Bool) -> ProvisionalPane {
        var pane = self
        pane.before = before
        return pane
    }

    /// This pane, with atomic split sizing policy `sizing` (``sizing``).
    public func sized(_ sizing: SplitSizingPolicy?) -> ProvisionalPane {
        var pane = self
        pane.sizing = sizing
        return pane
    }

    /// A fresh provisional pane with new client-minted ids.
    @MainActor public init() {
        self.init(tab: nil)
    }

    /// A fresh provisional terminal pane that opens as a new column (New Column): `width` is its
    /// viewport fraction; `left` opens it before the target's column (New Column Left). The
    /// columns there keep their widths (R3b).
    @MainActor public init(columnWidth width: Double, left: Bool = false) {
        self.init(tab: nil)
        column = ProvisionalColumn(paneHandle: handle, width: width, left: left)
    }

    /// A fresh provisional terminal pane that opens as a new row of `height` permille (New Row).
    @MainActor public init(rowHeight height: Int) {
        self.init(tab: nil)
        row = ProvisionalRow(paneHandle: handle, height: height)
    }

    /// A provisional pane holding `tab`, a new conversation tab (an agent chat or the New Tab page)
    /// that `new-conversation-tab {split}` creates (``ProvisionalTab/conversation(_:)``).
    @MainActor public init(holding tab: TabSnapshot) {
        self.init(tab: tab)
    }

    @MainActor private init(tab: TabSnapshot?) {
        Self.next += 1
        handle = PaneID(rawValue: Self.handleBase + Self.next)
        surface = tab?.surface ?? ProvisionalTab().surface
        let hex = { UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased() }
        paneID = "pane_" + hex()
        tabID = "tab_" + hex()
        terminalID = hex()
        splitID = "split_" + hex()
        self.tab = tab
    }
}
