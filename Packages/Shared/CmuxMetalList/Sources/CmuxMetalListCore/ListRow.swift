import Foundation

/// One row of a list: a stable id, the host's immutable content for it, and the hash of that content. The
/// presenter reads `content` (casting it to its own type); the renderer only compares `contentHash` to decide
/// whether a row must be laid out again.
///
/// `content` must be an immutable value (a struct of strings and numbers, no references into live model objects):
/// rows lay out off the main thread.
public struct ListRow: @unchecked Sendable {
    public var id: String
    /// The presenter's row kind (workspace, group header, folder, spacer...): any number the presenter switches on.
    public var kind: Int
    public var content: Any
    public var contentHash: Int
    /// Nesting level (0 at the top); VoiceOver's disclosure level and the presenter's indent.
    public var depth: Int
    /// Whether the person may pick this row up and drag it.
    public var isDraggable: Bool
    /// Whether a dragged row may be dropped *into* this row (a group header, a folder): its middle band is
    /// `ListDropRegion.into`.
    public var acceptsInto: Bool
    /// The height that opens and closes when the row comes or goes (`ListMotion.insertGrows`, `removeShrinks`), from
    /// the row's top: a host whose row stands in a taller slot (the sidebar's row view, short of the spacing below it)
    /// grows exactly what it grew before. Nil: the row's height.
    public var motionHeight: CGFloat?

    public init<Content: Hashable>(id: String, kind: Int = 0, content: Content, depth: Int = 0,
                                   isDraggable: Bool = true, acceptsInto: Bool = false) {
        self.id = id
        self.kind = kind
        self.content = content
        var hasher = Hasher()
        hasher.combine(kind)
        hasher.combine(content)
        contentHash = hasher.finalize()
        self.depth = depth
        self.isDraggable = isDraggable
        self.acceptsInto = acceptsInto
    }

    /// For content that is not `Hashable`: the host gives the hash.
    public init(id: String, kind: Int = 0, content: Any, contentHash: Int, depth: Int = 0, isDraggable: Bool = true,
                acceptsInto: Bool = false) {
        (self.id, self.kind, self.content, self.contentHash) = (id, kind, content, contentHash)
        (self.depth, self.isDraggable, self.acceptsInto) = (depth, isDraggable, acceptsInto)
    }

    /// The content as the presenter's type.
    public func content<T>(as type: T.Type) -> T? { content as? T }
}

/// A run of rows with an optional header row: a group, the pinned region, the loose rows. A collapsed section shows
/// only its header; its rows are animated out (and back in on expand) by the motion engine.
public struct ListSection: Sendable {
    public var id: String
    public var header: ListRow?
    public var rows: [ListRow]
    public var isCollapsed: Bool

    public init(id: String, header: ListRow? = nil, rows: [ListRow], isCollapsed: Bool = false) {
        (self.id, self.header, self.rows, self.isCollapsed) = (id, header, rows, isCollapsed)
    }
}

/// Everything the list shows, in order. Apply a new one for every change (`ListLayoutEngine.apply`); rows keep
/// their identity by id, so the engine animates what moved, appeared, disappeared or changed.
public struct ListSnapshot: Sendable {
    public var sections: [ListSection]
    public init(sections: [ListSection] = []) { self.sections = sections }

    /// The rows in display order, as `ListItem`s (headers, then the rows of expanded sections).
    public func flattened() -> [ListItem] {
        var items: [ListItem] = []
        items.reserveCapacity(sections.reduce(0) { $0 + $1.rows.count + 1 })
        for (sectionIndex, section) in sections.enumerated() {
            if let header = section.header {
                items.append(ListItem(row: header, sectionIndex: sectionIndex, sectionID: section.id, isHeader: true))
            }
            if section.isCollapsed { continue }
            for row in section.rows {
                items.append(ListItem(row: row, sectionIndex: sectionIndex, sectionID: section.id, isHeader: false))
            }
        }
        return items
    }
}

/// One shown row and where it sits.
public struct ListItem: Sendable {
    public var row: ListRow
    public var sectionIndex: Int
    public var sectionID: String
    /// The section's header row.
    public var isHeader: Bool
}

/// What the list knows about a row beyond its content, given to the presenter (`ListLayoutContext.state`) and part
/// of a row's layout key: a selected row may draw white text, a hovered row its action buttons.
public struct ListRowState: OptionSet, Hashable, Sendable {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }
    public static let selected = ListRowState(rawValue: 1)
    public static let hovered = ListRowState(rawValue: 2)
    public static let pressed = ListRowState(rawValue: 4)
    /// The row is lifted and follows the pointer.
    public static let lifted = ListRowState(rawValue: 8)
    /// The row is the target of an `into` drop.
    public static let dropTarget = ListRowState(rawValue: 16)
    /// The host overlays a native text field on the row (rename).
    public static let renaming = ListRowState(rawValue: 32)
    /// The list's window is not key (inactive selection colours).
    public static let inactive = ListRowState(rawValue: 64)
}

/// A row as VoiceOver sees it (one element per visible row).
public struct ListRowAccessibility: Sendable {
    public var label: String
    public var value: String?
    public var hint: String?
    /// Named actions (VoiceOver's Actions rotor): the host runs them through `onAccessibilityAction`.
    public var actions: [String]
    /// Custom rotors this row belongs to ("Groups", "Unread", "Needs you"): the host view builds one rotor per name
    /// over every row of the list, not only the visible ones.
    public var rotors: [String]
    /// Whether it expands and collapses (a group header) and whether it is expanded.
    public var isExpandable: Bool
    public var isExpanded: Bool
    /// A header (VoiceOver's headings rotor).
    public var isHeading: Bool
    /// Activating it does something (a row that opens, a header that folds): VoiceOver says "button". A section's
    /// title is only a header.
    public var isButton = true
    /// The element's accessibility identifier (UI tests find rows by it); nil: none.
    public var identifier: String?
    /// Points the element's frame stops short of the row's slot at its top and trailing edge (a header whose button
    /// is narrower than its row: the phone's group header, 4 and 20); zero: the whole slot.
    public var frameInsetTop: Double = 0
    public var frameInsetTrailing: Double = 0

    public init(label: String, value: String? = nil, hint: String? = nil, actions: [String] = [],
                rotors: [String] = [], isExpandable: Bool = false, isExpanded: Bool = false, isHeading: Bool = false) {
        (self.label, self.value, self.hint, self.actions, self.rotors) = (label, value, hint, actions, rotors)
        (self.isExpandable, self.isExpanded, self.isHeading) = (isExpandable, isExpanded, isHeading)
    }
}
