import AppKit
import CmuxNextDesign

/// The panel's grid, the web panel's (sessionInfo.css) on the shared layout grid (design/grid.md
/// section 3): a line's highlight sits `edge` in from the panel; inside it every header and row puts
/// its icon in one 16 box at `lead`, starts its title on `text` (lead + box + 8) whether or not it has
/// an icon, and ends its trailing value or control `trail` in from the highlight's right end.
enum SessionInfoMetrics {
    /// The panel's edge to a line's highlight (the web body's side padding).
    static let edge: CGFloat = LayoutGrid.sidebarHighlightInset
    /// The panel's edge to the icon column (`lead`).
    static let inset: CGFloat = edge + LayoutGrid.gap
    /// The icon column's box; every leading mark centers in it, whatever its glyph's size.
    static let iconBox: CGFloat = LayoutGrid.iconBox
    /// Chevrons, spinners and other small marks draw at this size, centered in the icon box.
    static let glyph: CGFloat = LayoutGrid.glyph
    /// A line's highlight to its title column (`text`): lead, the icon box, then one gap.
    static let text: CGFloat = LayoutGrid.gap + iconBox + LayoutGrid.gap
    /// A line's highlight's right end to its trailing column's right edge.
    static let trail: CGFloat = LayoutGrid.gap
    static let rowHeight: CGFloat = LayoutGrid.row
    static var rowRadius: CGFloat { Metrics.insetCornerRadius }
    static let indent: CGFloat = LayoutGrid.sidebarDepthIndent
    static let groupGap: CGFloat = LayoutGrid.gapInner
    static let padding: CGFloat = LayoutGrid.gap
}

/// One line of the panel, as values: a section's title row, a row, or a section's "View all".
struct SessionInfoLine: Equatable {
    enum Kind: Equatable { case title, header, row, more }
    var id: String?
    var kind: Kind
    var symbol: String?
    var symbolColor: String?
    var harness: String?
    var identityTone: Int?
    var working = false
    var wave: AgentPaneSessionInfoModel.Wave?
    var spins = false
    var title: String
    var titleInk: Ink = .primary
    var detail: String?
    var subtitle: String?
    var progress: String?
    var trailing: String?
    var trailingTone: AgentPaneSessionInfoModel.Tone?
    /// A foldable section's chevron: true while it is unfolded.
    var unfolded: Bool?
    var meter: Double?
    var segments: [AgentPaneSessionInfoModel.Segment]?
    var buttons: [AgentPaneSessionInfoModel.Button] = []
    var menu: [AgentPaneSessionInfoModel.Button] = []
    var menuLabel: String?
    var reorderLabel: String?
    var toggle: Bool?
    var reorderable = false
    var hover: AgentPaneSessionInfoModel.Hover?
    var marks: [AgentPaneSessionInfoModel.Tone]?
    var indent = 0
    var action: String?
    var help: String?

    enum Ink: Equatable { case primary, secondary, danger }

    /// A row that opens a fold under it ("7 done", "N finished", MCP tools): its chevron is its icon,
    /// drawn at the small glyph size in the icon column.
    var discloses: Bool { kind == .row && (symbol == "chevron.right" || symbol == "chevron.down") }

    var font: NSFont {
        switch kind {
        case .title: Typography.bodyEmphasized
        // A section's title is the rows' size at medium weight, the web panel's
        // `.acpmux-session-info-section__title` (font-weight 500), never the bold chrome header.
        case .header: Typography.bodyEmphasized
        case .row: Typography.body
        case .more: Typography.caption
        }
    }
}

