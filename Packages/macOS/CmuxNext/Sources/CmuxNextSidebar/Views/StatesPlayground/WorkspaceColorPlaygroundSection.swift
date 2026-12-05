import AppKit
import CmuxNextDesign

/// The Sidebar States Playground's "Workspace colors" sheet: the real ``WorkspaceRowView`` in every tab and workspace
/// color style (``ColorStyle``, Debug Settings `appearance.colorStyle`; Lawrence 2026-12-04, "we need to come up with
/// better designs for tab/workspace colors, show me many variations and i will pick the best one"), at every density
/// and text size, in the light and dark sheets. Each style draws one row per state: at rest, hovered, selected,
/// unread, pinned, a long clipped title, and an uncolored row at rest and selected.
@MainActor
struct WorkspaceColorPlaygroundSection {
    /// One sample row: its color (nil for none), title and state.
    struct Sample {
        var color: GroupColor?
        var title: String
        var selected = false
        var hovered = false
        var unread = false
        var pinned = false
    }

    /// The rows each look shows, top to bottom.
    static let rows: [Sample] = [
        Sample(color: .blue, title: "Deploy staging"),
        Sample(color: .green, title: "Review the tooltip redesign", hovered: true),
        Sample(color: .purple, title: "Fix the bookmark popover", selected: true),
        Sample(color: .orange, title: "Flaky CI on main", unread: true),
        Sample(color: .red, title: "Release notes", pinned: true),
        Sample(color: .cyan, title: "workspace-1005 · fix the sidebar colors and the bookmark popover contrast"),
        Sample(color: .yellow, title: "Design review"),
        Sample(color: .pink, title: "Onboarding copy"),
        Sample(color: nil, title: "Hide Spaces by default"),
        Sample(color: nil, title: "Bookmark popover contrast", selected: true),
    ]
    /// The rows' width: the app's default sidebar width less its insets.
    static let width: CGFloat = 240

    /// The sheet: one look per treatment.
    /// Every style, then the two looks cmux.json picks apart from the Debug style: `workspaceColors.indicatorStyle` `fill`
    /// and `sidebar.showColors` off, so a change to either still shows here.
    func section() -> SidebarStatesPlaygroundSection {
        let styles = ColorStyle.allCases.map { look($0 == .current ? "\($0.title) (app)" : $0.title, style: $0) }
        let settings = [look("cmux.json: indicatorStyle fill", style: .current, indicator: .fill),
                        look("cmux.json: showColors off", style: .current, showsColors: false)]
        return SidebarStatesPlaygroundSection(title: Strings.title, looks: styles + settings)
    }

    private func look(_ title: String, style: ColorStyle, indicator: WorkspaceColorIndicatorStyle = .leftRail,
                      showsColors: Bool = true) -> SidebarStatesPlaygroundLook {
        SidebarStatesPlaygroundLook(title: title) { root in
            let height = SidebarDensityTokens.rowHeight, pitch = height + 2
            let total = pitch * CGFloat(Self.rows.count)
            let frame = NSRect(x: 0, y: root.bounds.height - total, width: Self.width, height: total)
            var options = SidebarLayoutOptions()
            (options.colorStyle, options.colorIndicator, options.showsColors) = (style, indicator, showsColors)
            for (index, sample) in Self.rows.enumerated() {
                var ws = SidebarWorkspace(id: WorkspaceID("ws_color_\(index)"), title: sample.title,
                                          icon: sample.color.map(WorkspaceIcon.swatch), color: sample.color)
                if sample.unread { ws.unread = .count(3) }
                ws.isPinnedInGroup = sample.pinned
                let content = options.rowContent(ws, machine: nil)
                let row = SidebarRow(key: .workspace(ws.id), y: 0, height: height, section: .pinned, group: nil, siblingIndex: index,
                                     parentIndex: nil, isLastInGroup: false, isCollapsed: false, childCount: 0, groupColor: nil,
                                     content: content)
                let view = WorkspaceRowView(key: row.key)
                view.frame = NSRect(x: 0, y: frame.maxY - pitch * CGFloat(index + 1) + 1, width: Self.width, height: height)
                root.addSubview(view)
                view.configure(ws, row: row)
                view.isSelected = sample.selected
                view.isHovered = sample.hovered
                view.layoutSubtreeIfNeeded()
                view.needsDisplay = true
            }
            return frame
        }
    }

    private enum Strings {
        static var title: String {
            String(localized: "sidebar.workspaceColorPlayground.title", defaultValue: "Workspace colors", bundle: .localizedModule)
        }
    }
}
