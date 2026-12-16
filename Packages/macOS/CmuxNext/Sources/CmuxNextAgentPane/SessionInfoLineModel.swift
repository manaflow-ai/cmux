import AppKit
import CmuxNextDesign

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

/// The keys that press a focused line or button, as a push button's: Space and Return.
enum SessionInfoKeys {
    static func presses(_ event: NSEvent) -> Bool {
        guard event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting([.numericPad, .function, .capsLock]).isEmpty else { return false }
        return event.charactersIgnoringModifiers == " " || event.charactersIgnoringModifiers == "\r"
    }
}

/// One item of the panel's list.
enum SessionInfoItem: Equatable {
    case title(String, action: String?, label: String?)
    case separator
    case line(SessionInfoLine)
}

extension AgentPaneSessionInfoModel {
    /// The panel's list: its title, then each group's sections (where it runs, what it made, what
    /// it runs) with a hairline between groups.
    var items: [SessionInfoItem] {
        var items: [SessionInfoItem] = []
        if let title { items.append(.title(title, action: back, label: backLabel)) }
        var group: String?
        for section in sections {
            if let group, group != section.group { items.append(.separator) }
            group = section.group
            let bare = section.bare == true
            if !bare {
                items.append(.line(SessionInfoLine(
                    id: section.id, kind: .header, symbol: section.symbol, title: section.title, trailing: section.meta,
                    trailingTone: section.metaTone, unfolded: section.foldable ? section.open : nil, meter: section.meter, segments: section.segments,
                    reorderLabel: section.reorderLabel, reorderable: section.reorderable == true,
                    action: section.foldable ? "fold:\(section.id):\(section.open ? 0 : 1)" : nil)))
            }
            guard section.open || bare else { continue }
            for (index, row) in section.rows.enumerated() {
                items.append(.line(SessionInfoLine(
                    id: section.bare == true && index == 0 ? section.id : "row:\(section.id):\(row.id)", kind: .row, symbol: row.symbol, symbolColor: row.symbolColor, harness: row.harness, identityTone: row.identityTone,
                    working: row.working == true, wave: row.wave, spins: false, title: row.title,
                    titleInk: row.tone == .failed ? .danger : .primary, detail: row.detail, subtitle: row.subtitle, progress: row.progress,
                    trailing: row.trailing, trailingTone: row.tone, meter: row.meter, segments: row.segments, buttons: row.buttons ?? [],
                    menu: row.menu ?? [], menuLabel: row.menuLabel, reorderLabel: section.reorderLabel, toggle: row.toggle, reorderable: section.bare == true && index == 0 && section.reorderable == true,
                    hover: row.hover, marks: row.marks,
                    indent: min(3, max(0, Int((row.indent ?? 0).rounded()))), action: row.action, help: row.help)))
            }
            if let more = section.more {
                items.append(.line(SessionInfoLine(id: "more:\(section.id)", kind: .more, title: more.label, titleInk: .secondary, action: more.action)))
            }
        }
        return items
    }
}

/// The panel's content: a scroll view over the list, drawn again when the store's model or colors
/// change. AppKit, no SwiftUI (plans/cmux-next/no-swiftui-DESIGN.md).
