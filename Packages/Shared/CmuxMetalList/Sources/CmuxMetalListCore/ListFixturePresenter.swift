import CoreGraphics
import CoreText
import Foundation

public extension ListFixture {
    /// Row kinds of `snapshot()`.
    enum RowKind {
        public static let workspace = 0
        public static let groupHeader = 1
        public static let sectionHeader = 2
    }

    /// The fixture as a list: a "Pinned" section, one section per group (header row, collapsible), then the loose
    /// rows. Row content is the fixture's own `Workspace` / `Group` values.
    func snapshot(collapsed: Set<String>? = nil) -> ListSnapshot {
        var byGroup: [String: [Workspace]] = [:]
        var pinned: [Workspace] = [], loose: [Workspace] = []
        for workspace in workspaces {
            if workspace.pinned { pinned.append(workspace) } else if let group = workspace.groupID {
                byGroup[group, default: []].append(workspace)
            } else { loose.append(workspace) }
        }
        func row(_ workspace: Workspace, depth: Int) -> ListRow {
            ListRow(id: workspace.id, kind: RowKind.workspace, content: workspace, depth: depth)
        }
        var sections: [ListSection] = []
        if !pinned.isEmpty {
            sections.append(ListSection(id: "pinned", header: ListRow(id: "section:pinned", kind: RowKind.sectionHeader,
                                                                      content: "Pinned", isDraggable: false),
                                        rows: pinned.map { row($0, depth: 0) }))
        }
        for group in groups {
            let members = byGroup[group.id] ?? []
            let isCollapsed = collapsed?.contains(group.id) ?? group.collapsed
            var shown = group
            shown.collapsed = isCollapsed
            sections.append(ListSection(id: group.id,
                                        header: ListRow(id: "group:\(group.id)", kind: RowKind.groupHeader,
                                                        content: GroupHeader(group: shown, count: members.count),
                                                        acceptsInto: true),
                                        rows: members.map { row($0, depth: 1) }, isCollapsed: isCollapsed))
        }
        if !loose.isEmpty {
            sections.append(ListSection(id: "loose", rows: loose.map { row($0, depth: 0) }))
        }
        return ListSnapshot(sections: sections)
    }

    /// A group header row's content.
    struct GroupHeader: Hashable, Sendable {
        public var group: Group
        public var count: Int
    }

    /// The fixture with one tick of `ListUpdateScript` changes applied.
    mutating func apply(_ changes: [ListUpdateScript.Change]) {
        var index: [String: Int] = [:]
        for (offset, workspace) in workspaces.enumerated() { index[workspace.id] = offset }
        for change in changes {
            switch change {
            case let .title(id, title): if let i = index[id] { workspaces[i].title = title }
            case let .detail(id, detail): if let i = index[id] { workspaces[i].detail = detail }
            case let .status(id, status): if let i = index[id] { workspaces[i].status = status }
            case let .unread(id, unread): if let i = index[id] { workspaces[i].unread = unread }
            }
        }
    }
}

/// A sidebar-like presenter for `ListFixture.snapshot()`: the reference the tests, the API notes and the benches'
/// Metal path use. It shows every primitive: a group header with a turning chevron and a count, workspace rows with
/// a status spinner or dot, a symbol, a truncated title, a detail line, an unread badge, a trailing fade, and
/// selection and hover highlights. Thread safe (layout reads only its arguments and immutable fonts).
public final class ListFixturePresenter: ListRowPresenter, @unchecked Sendable {
    public let titleFont: CTFont
    public let detailFont: CTFont
    public let headerFont: CTFont
    public let badgeFont: CTFont
    public let rowHeight: CGFloat
    public let headerHeight: CGFloat

    public init(titleSize: CGFloat = 13, detailSize: CGFloat = 11) {
        titleFont = CTFontCreateUIFontForLanguage(.system, titleSize, nil)
            ?? CTFontCreateWithName("Helvetica" as CFString, titleSize, nil)
        detailFont = CTFontCreateUIFontForLanguage(.system, detailSize, nil)
            ?? CTFontCreateWithName("Helvetica" as CFString, detailSize, nil)
        headerFont = CTFontCreateUIFontForLanguage(.emphasizedSystem, detailSize, nil)
            ?? CTFontCreateWithName("Helvetica-Bold" as CFString, detailSize, nil)
        badgeFont = CTFontCreateUIFontForLanguage(.emphasizedSystem, 10, nil)
            ?? CTFontCreateWithName("Helvetica-Bold" as CFString, 10, nil)
        rowHeight = 44
        headerHeight = 28
    }

    struct Palette {
        var text, secondary, accent, badge, badgeText, separator, selection, hover, working, needsYou, failed, done: ListColor
    }

    func palette(_ context: ListLayoutContext) -> Palette {
        if context.appearance.isDark {
            return Palette(text: ListColor(hex: 0xF2F2F7), secondary: ListColor(hex: 0x98989F),
                           accent: ListColor(hex: 0x0A84FF), badge: ListColor(hex: 0x0A84FF), badgeText: .white,
                           separator: ListColor(hex: 0xFFFFFF, alpha: 0.08), selection: ListColor(hex: 0xFFFFFF, alpha: 0.12),
                           hover: ListColor(hex: 0xFFFFFF, alpha: 0.06), working: ListColor(hex: 0x64D2FF),
                           needsYou: ListColor(hex: 0xFF9F0A), failed: ListColor(hex: 0xFF453A), done: ListColor(hex: 0x30D158))
        }
        return Palette(text: ListColor(hex: 0x1C1C1E), secondary: ListColor(hex: 0x6E6E73),
                       accent: ListColor(hex: 0x007AFF), badge: ListColor(hex: 0x007AFF), badgeText: .white,
                       separator: ListColor(hex: 0x000000, alpha: 0.08), selection: ListColor(hex: 0x000000, alpha: 0.08),
                       hover: ListColor(hex: 0x000000, alpha: 0.04), working: ListColor(hex: 0x0071E3),
                       needsYou: ListColor(hex: 0xC93400), failed: ListColor(hex: 0xD70015), done: ListColor(hex: 0x248A3D))
    }

    public func estimatedHeight(for row: ListRow, context: ListLayoutContext) -> CGFloat {
        row.kind == ListFixture.RowKind.workspace ? rowHeight : headerHeight
    }

    public func layout(_ row: ListRow, into builder: inout ListDisplayBuilder) -> CGFloat {
        let colors = palette(builder.context)
        let width = builder.width
        switch row.kind {
        case ListFixture.RowKind.sectionHeader:
            let title = row.content(as: String.self) ?? ""
            builder.text(title.uppercased(), font: headerFont, color: colors.secondary,
                         in: CGRect(x: 12, y: 8, width: width - 24, height: 16), name: "title")
            return headerHeight
        case ListFixture.RowKind.groupHeader:
            guard let header = row.content(as: ListFixture.GroupHeader.self) else { return headerHeight }
            // The chevron points down when expanded and turns a quarter to the right when collapsed.
            builder.symbol(ListSymbol("chevron.down", pointSize: 9, weight: 0.3), in: CGRect(x: 8, y: 9, width: 10, height: 10),
                           tint: colors.secondary, rotation: header.group.collapsed ? -.pi / 2 : 0, tag: "chevron")
            builder.rect(CGRect(x: 22, y: 10, width: 8, height: 8), fill: tintColor(header.group.tint), radius: 4)
            builder.text(header.group.name, font: headerFont, color: colors.text,
                         in: CGRect(x: 36, y: 6, width: width - 76, height: 16), name: "title")
            builder.text("\(header.count)", font: detailFont, color: colors.secondary,
                         in: CGRect(x: width - 40, y: 6, width: 28, height: 16), alignment: .right, tag: "count")
            builder.region("disclosure", CGRect(x: 0, y: 0, width: 22, height: headerHeight))
            return headerHeight
        default:
            guard let workspace = row.content(as: ListFixture.Workspace.self) else { return rowHeight }
            let indent: CGFloat = 12 + CGFloat(row.depth) * 10
            let midY: CGFloat = 22
            switch workspace.status {
            case .working:
                builder.spinner(in: CGRect(x: indent, y: midY - 7, width: 14, height: 14), color: colors.working,
                                lineWidth: 1.6, tag: "status")
            case .needsYou:
                builder.rect(CGRect(x: indent + 3, y: midY - 4, width: 8, height: 8), fill: colors.needsYou, radius: 4, tag: "status")
            case .failed:
                builder.rect(CGRect(x: indent + 3, y: midY - 4, width: 8, height: 8), fill: colors.failed, radius: 4, tag: "status")
            case .done:
                builder.symbol(ListSymbol("checkmark", pointSize: 10, weight: 0.3), in: CGRect(x: indent, y: midY - 7, width: 14, height: 14),
                               tint: colors.done, tag: "status")
            case .idle:
                builder.symbol(ListSymbol(workspace.symbol, pointSize: 11), in: CGRect(x: indent, y: midY - 7, width: 14, height: 14),
                               tint: colors.secondary, tag: "status")
            }
            let textX = indent + 22
            var trailing = width - 12
            if workspace.unread > 0 {
                let badge = builder.badge("\(workspace.unread)", font: badgeFont, textColor: colors.badgeText,
                                          fill: colors.badge, trailingX: trailing, centerY: 14, height: 16, tag: "unread")
                trailing = badge.minX - 6
            }
            let state = builder.context.state
            // Hover shows an action at the trailing edge; the text fades out under it.
            let fade: CGFloat = state.contains(.hovered) ? 18 : 0
            if state.contains(.hovered) {
                builder.symbol(ListSymbol("xmark", pointSize: 9, weight: 0.2), in: CGRect(x: width - 26, y: 22, width: 14, height: 14),
                               tint: colors.secondary, tag: "close")
                builder.region("close", CGRect(x: width - 30, y: 18, width: 22, height: 22))
            }
            builder.clip(CGRect(x: textX, y: 0, width: max(0, trailing - textX), height: rowHeight), fadeTrailing: fade) { b in
                b.text(workspace.title, font: titleFont, color: colors.text,
                       in: CGRect(x: textX, y: 5, width: max(0, trailing - textX), height: 17),
                       truncation: fade > 0 ? .none : .tail, name: "title")
                b.text(workspace.detail, font: detailFont, color: colors.secondary,
                       in: CGRect(x: textX, y: 23, width: max(0, width - 12 - textX), height: 15), name: "detail")
            }
            return rowHeight
        }
    }

    public func accessibility(for row: ListRow) -> ListRowAccessibility {
        switch row.kind {
        case ListFixture.RowKind.groupHeader:
            let header = row.content(as: ListFixture.GroupHeader.self)
            return ListRowAccessibility(label: header?.group.name ?? row.id, value: "\(header?.count ?? 0) workspaces",
                                        actions: ["Rename"], rotors: ["Groups"], isExpandable: true,
                                        isExpanded: !(header?.group.collapsed ?? false), isHeading: true)
        case ListFixture.RowKind.sectionHeader:
            return ListRowAccessibility(label: row.content(as: String.self) ?? row.id, isHeading: true)
        default:
            let workspace = row.content(as: ListFixture.Workspace.self)
            var rotors: [String] = []
            if (workspace?.unread ?? 0) > 0 { rotors.append("Unread") }
            if workspace?.status == .needsYou { rotors.append("Needs you") }
            return ListRowAccessibility(label: workspace?.title ?? row.id, value: workspace?.detail,
                                        actions: ["Rename", workspace?.pinned == true ? "Unpin" : "Pin", "Close"],
                                        rotors: rotors)
        }
    }

    public func highlight(_ kind: ListHighlightKind, for row: ListRow, size: CGSize, context: ListLayoutContext)
        -> ListHighlight? {
        let colors = palette(context)
        let frame = CGRect(x: 6, y: 1, width: size.width - 12, height: size.height - 2)
        switch kind {
        case .selection: return ListHighlight(frame: frame, fill: colors.selection, radius: 6)
        case .hover: return ListHighlight(frame: frame, fill: colors.hover, radius: 6)
        case .dropTarget: return ListHighlight(frame: frame, fill: colors.accent.withAlpha(0.12), radius: 6,
                                               stroke: ListStroke(width: 1.5, color: colors.accent))
        }
    }

    func tintColor(_ slot: Int) -> ListColor {
        let tints: [UInt32] = [0xFF453A, 0xFF9F0A, 0xFFD60A, 0x30D158, 0x64D2FF, 0x0A84FF, 0xBF5AF2, 0xFF375F]
        return ListColor(hex: tints[((slot % tints.count) + tints.count) % tints.count])
    }
}
