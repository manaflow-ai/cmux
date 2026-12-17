import CoreGraphics

/// Where the sidebar sample's rows and their parts go, for a width and a number of workspaces. Top-left origin, in
/// points. The width is whatever cmux gives (the person drags the sidebar from 160 to 360 points): nothing here has a
/// minimum width, the title takes what the other parts leave and is cut with an ellipsis when it does not fit.
struct SidebarLayout: Equatable {
    static let top: CGFloat = 6
    static let bottom: CGFloat = 6
    /// Between a row's highlight and the sidebar's edges.
    static let inset: CGFloat = 8
    /// Between a row's highlight and its content.
    static let padding: CGFloat = 8
    static let chiefHeight: CGFloat = 34
    /// Between Chief and the first workspace.
    static let gap: CGFloat = 6
    static let rowHeight: CGFloat = 30
    static let markSize: CGFloat = 8
    static let markGap: CGFloat = 8
    static let titleHeight: CGFloat = 16
    static let badgeHeight: CGFloat = 16
    static let partGap: CGFloat = 6
    static let statusWordWidth: CGFloat = 64
    static let statusWordHeight: CGFloat = 14
    /// From this width up a row also spells its status out (a helper has no tooltip to put it in).
    static let statusWordFrom: CGFloat = 260

    var width: CGFloat
    var workspaceCount: Int

    /// The parts of one row, in the row's own coordinates.
    struct Parts: Equatable {
        var mark: CGRect
        var title: CGRect
        var statusWord: CGRect?
        var badge: CGRect?
    }

    /// The height of all rows: the scrolling content's.
    var contentHeight: CGFloat {
        let list = workspaceCount > 0 ? Self.gap + CGFloat(workspaceCount) * Self.rowHeight : 0
        return Self.top + Self.chiefHeight + list + Self.bottom
    }

    var showsStatusWord: Bool { width >= Self.statusWordFrom }

    /// Row `index`'s frame: 0 is Chief, 1 the first workspace.
    func rowFrame(_ index: Int) -> CGRect {
        let rowWidth = max(width - Self.inset * 2, 0)
        guard index > 0 else { return CGRect(x: Self.inset, y: Self.top, width: rowWidth, height: Self.chiefHeight) }
        let y = Self.top + Self.chiefHeight + Self.gap + CGFloat(index - 1) * Self.rowHeight
        return CGRect(x: Self.inset, y: y, width: rowWidth, height: Self.rowHeight)
    }

    /// The row at height `y`, across the whole width (the margins beside a row count as the row), or nil between and
    /// past the rows.
    func index(atY y: CGFloat) -> Int? {
        guard y >= Self.top else { return nil }
        if y < Self.top + Self.chiefHeight { return 0 }
        let listTop = Self.top + Self.chiefHeight + Self.gap
        guard y >= listTop else { return nil }
        let index = Int((y - listTop) / Self.rowHeight)
        return index < workspaceCount ? index + 1 : nil
    }

    /// The unread badge's text: none at zero, "99+" past 99.
    func badgeText(_ unread: Int) -> String? {
        guard unread > 0 else { return nil }
        return unread > 99 ? "99+" : "\(unread)"
    }

    func badgeWidth(_ unread: Int) -> CGFloat {
        badgeText(unread).map { 12 + 6 * CGFloat($0.count) } ?? 0
    }

    /// A row's parts, left to right: the status mark, the title, the status word (wide sidebars, when the row has
    /// one) and the unread badge. The title gets the rest, never less than zero.
    func parts(rowSize: CGSize, unread: Int, statusWord: Bool) -> Parts {
        let height = rowSize.height
        let mark = CGRect(x: Self.padding, y: (height - Self.markSize) / 2, width: Self.markSize, height: Self.markSize)
        let left = mark.maxX + Self.markGap
        var right = rowSize.width - Self.padding
        var badge: CGRect?
        let badgeSpan = badgeWidth(unread)
        if badgeSpan > 0 {
            badge = CGRect(x: right - badgeSpan, y: (height - Self.badgeHeight) / 2, width: badgeSpan, height: Self.badgeHeight)
            right -= badgeSpan + Self.partGap
        }
        var word: CGRect?
        if statusWord, showsStatusWord {
            word = CGRect(x: right - Self.statusWordWidth, y: (height - Self.statusWordHeight) / 2,
                          width: Self.statusWordWidth, height: Self.statusWordHeight)
            right -= Self.statusWordWidth + Self.partGap
        }
        let title = CGRect(x: left, y: (height - Self.titleHeight) / 2, width: max(right - left, 0), height: Self.titleHeight)
        return Parts(mark: mark, title: title, statusWord: word, badge: badge)
    }
}
