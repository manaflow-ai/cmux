public import CoreGraphics
import Foundation

/// The drag engine's per-mouse-move geometry (sidebar-v2 S5) over the slots the sidebar drew and the acceptance table
/// the reducer gave once at the drag's begin (`SidebarMirror.acceptance`). The rules (row, tile and header zones, the
/// group-block fallback, the outliner rule, the midpoint and hysteresis rule) live in Rust
/// (`cmux-layout-reducer/src/sidebar_drag_geometry.rs`, op `sidebar_drag_geometry`); this type keeps the drag's slots
/// as request JSON made once and asks one question per call. The drop is one move (`SidebarDocTarget`).
public nonisolated struct SidebarDragGeometry: Sendable {
    /// One place the pointer can be over.
    public struct Slot: Hashable, Sendable, Codable {
        public enum Kind: String, Hashable, Sendable, Codable {
            /// A list row (top half before, bottom half after).
            case row
            /// A group header: the middle band drops into the group.
            case group
            /// A tile or chip on a flowed line (left half before, right half after).
            case tile
            /// A section's header or its empty drop zone: the drop goes first in it.
            case section
            /// An open empty group's row (`SidebarRowKey.emptyGroup`): the drop goes into the group.
            case emptyGroup = "empty_group"
        }

        /// The acceptance table's key (the view row key).
        public var key: String
        /// The document item this slot draws; nil for a section slot.
        public var item: String?
        public var section: String
        /// The group the slot's item sits in.
        public var parent: String?
        public var frame: CGRect
        public var kind: Kind
        /// A group header's slot whose group is collapsed (it draws no member row under it).
        public var collapsed: Bool

        public init(key: String, item: String?, section: String, parent: String? = nil, frame: CGRect, kind: Kind,
                    collapsed: Bool = false) {
            self.key = key
            self.item = item
            self.section = section
            self.parent = parent
            self.frame = frame
            self.kind = kind
            self.collapsed = collapsed
        }

        private enum CodingKeys: String, CodingKey { case key, item, section, parent, frame, kind, collapsed }
        private struct Rect: Codable { var x, y, width, height: CGFloat }

        public init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            let rect = try c.decode(Rect.self, forKey: .frame)
            self.init(key: try c.decode(String.self, forKey: .key), item: try c.decodeIfPresent(String.self, forKey: .item),
                      section: try c.decode(String.self, forKey: .section), parent: try c.decodeIfPresent(String.self, forKey: .parent),
                      frame: CGRect(x: rect.x, y: rect.y, width: rect.width, height: rect.height),
                      kind: try c.decode(Kind.self, forKey: .kind), collapsed: try c.decodeIfPresent(Bool.self, forKey: .collapsed) ?? false)
        }

        public func encode(to encoder: any Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(key, forKey: .key)
            try c.encodeIfPresent(item, forKey: .item)
            try c.encode(section, forKey: .section)
            try c.encodeIfPresent(parent, forKey: .parent)
            try c.encode(Rect(x: frame.origin.x, y: frame.origin.y, width: frame.size.width, height: frame.size.height), forKey: .frame)
            try c.encode(kind, forKey: .kind)
            if collapsed { try c.encode(true, forKey: .collapsed) }
        }
    }

    public enum Zone: String, Hashable, Sendable, Decodable { case before, into, after }

    /// What the pointer is over and what a drop there does.
    public struct Hit: Hashable, Sendable {
        public var slot: Slot
        public var zone: Zone
        /// The move a drop makes; nil when the reducer refuses it.
        public var target: SidebarDocTarget?
        /// The reducer's refusal (`cross_machine`, ...), for the refused lift.
        public var refusal: String?
    }

    /// The middle band of a group header that drops into the group.
    public static let intoBand: ClosedRange<CGFloat> = 0.25...0.75

    /// The request's slots and acceptance table as JSON, made once per drag (the per-move call adds the question).
    private let slotsJSON: Data
    private let acceptanceJSON: Data
    /// The outliner rule's indent (nested-groups prototype): at the bottom edge of a nested block the
    /// pointer's x picks the level the drop goes to. Nil keeps the y-only rule.
    var outline: (indent: SidebarIndent, leading: CGFloat, width: CGFloat)?
    /// The drop that leaves the dragged rows where they are, when the drag found one (`SidebarListView.holdOrigin`):
    /// at a group's end a card back over the place it was lifted from reads that place (`Geometry::home` in Rust).
    /// Nil reads every card as one that came from elsewhere.
    var home: SidebarDocTarget?

    /// `slots` in any order; `acceptance` from the drag's begin (empty:
    /// every place is accepted, as for a mirror without the table).
    public init(slots: [Slot], acceptance: [String: SidebarDocAcceptance]) {
        let encoder = JSONEncoder()
        slotsJSON = (try? encoder.encode(slots)) ?? Data("[]".utf8)
        acceptanceJSON = (try? encoder.encode(acceptance.mapValues(Wire.Acceptance.init))) ?? Data("{}".utf8)
    }

    /// The slot under `point` (or the nearest one above or below the slots), its zone and the move a drop there makes.
    /// A drop a group's rows refuse goes before or after the whole group instead (`Geometry::hit` in Rust).
    public func hit(_ point: CGPoint) -> Hit? {
        answer(.hit(x: point.x, y: point.y))?.hit?.value
    }

    /// A drop right before or after the slot keyed `key` (a section's slot: first in it), if accepted there.
    ///
    /// A dragged group's slots use it (`SidebarListView+GroupDrag`): the drop goes beside a whole top-level block's
    /// first row, never into a group or beside one of its members, whatever the acceptance table would take there.
    public func beside(_ key: String, after: Bool) -> Hit? {
        answer(.beside(key: key, after: after))?.hit?.value
    }

    /// The base y a dragged list card's drop is hit-tested at, from the card's `top` and `bottom` (display
    /// coordinates, the gap open at `gapY`); nil keeps `current`. The midpoint rule (Lawrence 2026-10-20) with
    /// ``hysteresis(for:)`` for a drag that turns back (`Geometry::edge_y` in Rust).
    public func edgeY(top: CGFloat, bottom: CGFloat, x: CGFloat, movingUp: Bool, gapY: CGFloat?, gapHeight: CGFloat,
                      current: SidebarDocTarget?, reversing: Bool) -> CGFloat? {
        answer(.edgeY(top: top, bottom: bottom, x: x, movingUp: movingUp, gapY: gapY, gapHeight: gapHeight,
                      current: current, reversing: reversing))?.edgeY
    }

    /// The share of a row's height a turning-back row drag must pass its middle by (``edgeY``).
    static let hysteresisFraction: CGFloat = 0.2
    /// The most a turning-back row drag must pass a row's middle by, in points.
    static let maxHysteresis: CGFloat = 8

    /// The margin past a row's middle that turns a row drag back, for a row `height` tall.
    static func hysteresis(for height: CGFloat) -> CGFloat {
        min(maxHysteresis, max(0, height) * hysteresisFraction)
    }

    /// The display y of `y` in a layout drawn without the open gap
    /// (`gapY`, `gapHeight`): rows below the gap were pushed down by it.
    public static func baseY(displayY y: CGFloat, gapY: CGFloat?, gapHeight: CGFloat) -> CGFloat {
        guard let gapY, y >= gapY else { return y }
        return max(gapY, y - gapHeight)
    }

    /// One question's answer from the `sidebar_drag_geometry` op; nil when the reducer refuses the request.
    private func answer(_ query: Wire.Query) -> Wire.Answer? {
        let encoder = JSONEncoder()
        guard let queryJSON = try? encoder.encode(query) else { return nil }
        let outlineJSON = outline.flatMap { try? encoder.encode(Wire.Outline($0)) } ?? Data("null".utf8)
        var request = Data(#"{"slots":"#.utf8)
        request.append(slotsJSON)
        request.append(contentsOf: Data(#","acceptance":"#.utf8))
        request.append(acceptanceJSON)
        request.append(contentsOf: Data(#","outline":"#.utf8))
        request.append(outlineJSON)
        if let home, let homeJSON = try? encoder.encode(Wire.Target(home)) {
            request.append(contentsOf: Data(#","home":"#.utf8))
            request.append(homeJSON)
        }
        request.append(contentsOf: Data(#","queries":["#.utf8))
        request.append(queryJSON)
        request.append(contentsOf: Data("]}".utf8))
        return RustSidebarClient.call("sidebar_drag_geometry", json: request, as: Wire.Reply.self)?.answers.first
    }
}

/// The `sidebar_drag_geometry` op's JSON (snake_case, as `sidebar_drag_geometry.rs` reads and writes it).
private nonisolated enum Wire {
    struct Acceptance: Encodable {
        var before, into, after: Bool
        var clamped: Bool?
        var refusal: String?
        init(_ table: SidebarDocAcceptance) {
            before = table.before; into = table.into; after = table.after
            clamped = table.clamped ? true : nil
            refusal = table.refusal
        }
    }

    struct Target: Codable {
        var section: String
        var parent, before, after: String?
        var index: Int?
        init(_ target: SidebarDocTarget) {
            section = target.section; parent = target.parent; before = target.before; after = target.after; index = target.index
        }
        var value: SidebarDocTarget { SidebarDocTarget(section: section, parent: parent, before: before, after: after, index: index) }
    }

    struct Outline: Encodable {
        struct Indent: Encodable {
            var step, minimum_label_width: CGFloat
            var max_visual_levels: Int
            var indents_top_level: Bool
        }
        var indent: Indent
        var leading, width: CGFloat
        init(_ outline: (indent: SidebarIndent, leading: CGFloat, width: CGFloat)) {
            indent = Indent(step: outline.indent.step, minimum_label_width: outline.indent.minimumLabelWidth,
                            max_visual_levels: outline.indent.maxVisualLevels, indents_top_level: outline.indent.indentsTopLevel)
            leading = outline.leading; width = outline.width
        }
    }

    enum Query: Encodable {
        case hit(x: CGFloat, y: CGFloat)
        case beside(key: String, after: Bool)
        case edgeY(top: CGFloat, bottom: CGFloat, x: CGFloat, movingUp: Bool, gapY: CGFloat?, gapHeight: CGFloat,
                   current: SidebarDocTarget?, reversing: Bool)

        private enum CodingKeys: String, CodingKey {
            case ask, x, y, key, after, top, bottom, moving_up, gap_y, gap_height, current, reversing
        }

        func encode(to encoder: any Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            switch self {
            case let .hit(x, y):
                try c.encode("hit", forKey: .ask); try c.encode(x, forKey: .x); try c.encode(y, forKey: .y)
            case let .beside(key, after):
                try c.encode("beside", forKey: .ask); try c.encode(key, forKey: .key); try c.encode(after, forKey: .after)
            case let .edgeY(top, bottom, x, movingUp, gapY, gapHeight, current, reversing):
                try c.encode("edge_y", forKey: .ask)
                try c.encode(top, forKey: .top); try c.encode(bottom, forKey: .bottom); try c.encode(x, forKey: .x)
                try c.encode(movingUp, forKey: .moving_up); try c.encodeIfPresent(gapY, forKey: .gap_y)
                try c.encode(gapHeight, forKey: .gap_height); try c.encodeIfPresent(current.map(Target.init), forKey: .current)
                try c.encode(reversing, forKey: .reversing)
            }
        }
    }

    struct Hit: Decodable {
        var slot: SidebarDragGeometry.Slot
        var zone: SidebarDragGeometry.Zone
        var target: Target?
        var refusal: String?
        var value: SidebarDragGeometry.Hit { .init(slot: slot, zone: zone, target: target?.value, refusal: refusal) }
    }

    struct Answer: Decodable {
        var hit: Hit?
        var edgeY: CGFloat?
        private enum CodingKeys: String, CodingKey { case hit, edgeY = "edge_y" }
    }

    struct Reply: Decodable { var answers: [Answer] }
}
