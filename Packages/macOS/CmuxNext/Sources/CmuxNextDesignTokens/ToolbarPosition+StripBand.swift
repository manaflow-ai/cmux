nonisolated extension ToolbarPosition {
    /// Whether a pane's tab strip goes between a browser's toolbar on this edge and its page (`tabs.barOrder`, R109):
    /// both on one edge, and the order puts the strip on the page's side (tab bar below a top toolbar, above a bottom
    /// one). The pane then pins its strip to the browser's header band. The rule is Rust's
    /// (cmux-design-core `tokens.layout_strip_band`); its eight answers are read once.
    ///
    /// ```swift
    /// ToolbarPosition.top.holdsStripBand(strip: .top, order: .belowToolbar)  // true
    /// ToolbarPosition.top.holdsStripBand(strip: .top, order: .aboveToolbar)  // false
    /// ```
    ///
    /// - Parameters:
    ///   - strip: The edge the tab strip sits on (`tabs.barPosition`).
    ///   - order: The strip's order beside the toolbar (`tabs.barOrder`).
    /// - Returns: True when the strip sits in the browser's band.
    public func holdsStripBand(strip: TabBarPosition, order: TabBarOrder) -> Bool {
        StripBandTable.holds.contains(StripBandTable.Key(toolbar: self, strip: strip, order: order))
    }
}

/// Every (toolbar, strip, order) the Rust rule says holds the strip, asked once.
private nonisolated struct StripBandTable {
    init() {}

    struct Key: Hashable, Sendable {
        let toolbar: ToolbarPosition
        let strip: TabBarPosition
        let order: TabBarOrder
    }

    private struct Request: Encodable {
        let toolbar: String
        let strip: String
        let order: String
    }

    private struct Reply: Decodable, Sendable {
        let holds: Bool
    }

    static let holds: Set<Key> = {
        var keys = Set<Key>()
        for toolbar in ToolbarPosition.allCases {
            for strip in TabBarPosition.allCases {
                for order in TabBarOrder.allCases {
                    let request = Request(toolbar: toolbar.rawValue, strip: strip.rawValue, order: order.rawValue)
                    if DesignCore.value("tokens.layout_strip_band", request, as: Reply.self, else: Reply(holds: false)).holds {
                        keys.insert(Key(toolbar: toolbar, strip: strip, order: order))
                    }
                }
            }
        }
        return keys
    }()
}
