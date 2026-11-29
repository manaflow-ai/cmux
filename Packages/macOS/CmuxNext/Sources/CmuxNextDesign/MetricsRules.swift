internal import CmuxNextDesignTokens
internal import CoreGraphics
internal import os

/// One `tokens.metrics_*` op of cmux-design-core (src/tokens/metrics.rs): the request is its
/// JSON, the reply its answer. ``MetricsRules/answer(_:)`` runs each distinct request once.
nonisolated protocol MetricsRule: Encodable, Hashable, Sendable {
    associatedtype Reply: Decodable & Sendable
    static var op: String { get }
    /// What a refused op draws (only a CCmuxAppFFI pin older than the Rust ops, 86854c3f): logged, never a crash.
    static var unavailable: Reply { get }
}

/// The metrics rules Rust owns (`tokens.metrics_*`), read from layout and drawing: each distinct
/// request runs once and its reply is kept, keyed by the request's own `Hashable` (a few points and
/// flags), so a hit is one hash and one lookup, no JSON and no FFI. One per ``DesignSettings``
/// (``TokenMemos/rules``), on the main actor with the layout that reads it.
final class MetricsRules {
    private var replies: [AnyHashable: any Sendable] = [:]
    private static let log = Logger(subsystem: "com.cmuxterm.app.next", category: "metrics-rules")

    /// The reply to `rule`, from the kept replies or one `cmux_design_call`.
    func answer<Rule: MetricsRule>(_ rule: Rule) -> Rule.Reply {
        let key = AnyHashable(rule)
        if let hit = replies[key] as? Rule.Reply { return hit }
        let reply: Rule.Reply
        do { reply = try DesignCore.call("tokens.\(Rule.op)", rule) } catch {
            Self.log.fault("tokens.\(Rule.op, privacy: .public) refused: \(String(describing: error), privacy: .public)")
            return Rule.unavailable
        }
        // A bound, for an animated input (a moving + center); the set is a few dozen at rest.
        if replies.count >= 2048 { replies.removeAll(keepingCapacity: true) }
        replies[key] = reply
        return reply
    }
}

/// A point or size on the wire (`{"x", "y"}`, `{"width", "height"}`; `CGPoint`/`CGSize` encode as arrays).
nonisolated struct RulePoint: Codable, Hashable, Sendable {
    var x: CGFloat
    var y: CGFloat
    init(_ point: CGPoint) { (x, y) = (point.x, point.y) }
    var point: CGPoint { CGPoint(x: x, y: y) }
}

nonisolated struct RuleSize: Codable, Hashable, Sendable {
    var width: CGFloat
    var height: CGFloat
    init(_ size: CGSize) { (width, height) = (size.width, size.height) }
}

/// A concentric container on the wire (`metrics_button_container`, `metrics_corner_control`).
nonisolated struct RuleContainer: Decodable, Sendable {
    var padding: CGFloat
    var childRadius: CGFloat
    var container: ConcentricContainer { ConcentricContainer(childRadius: childRadius, padding: padding) }
}

// MARK: - The ops (metrics.rs `call`)

nonisolated struct AddGlyphRule: MetricsRule {
    static let op = "metrics_add_glyph"
    static var unavailable: Reply { Reply(extent: 0, lineWidth: 0, chevronPointSize: 0) }
    nonisolated struct Reply: Decodable, Sendable { var extent, lineWidth, chevronPointSize: CGFloat }
    var smallIconSize, space1: CGFloat
}

nonisolated struct AddGlyphPathRule: MetricsRule {
    static let op = "metrics_add_glyph_path"
    static var unavailable: Reply { [] }
    typealias Reply = [[RulePoint]]
    var center: RulePoint
    var scale, smallIconSize: CGFloat
}

nonisolated struct ButtonContainerRule: MetricsRule {
    static let op = "metrics_button_container"
    static var unavailable: Reply { RuleContainer(padding: 0, childRadius: 0) }
    typealias Reply = RuleContainer
    var buttonCornerRadius, padding: CGFloat
}

nonisolated struct CornerControlRule: MetricsRule {
    static let op = "metrics_corner_control"
    static var unavailable: Reply { RuleContainer(padding: 0, childRadius: 0) }
    typealias Reply = RuleContainer
    var outerRadius, side, space1: CGFloat
}

/// One of `fitting`, `proportionalTo` (with `cornerRadiusIsSet`) or `inset` (with `nestedIn`).
nonisolated struct ButtonCornerRule: MetricsRule {
    static let op = "metrics_button_corner_radius"
    static var unavailable: Reply { 0 }
    typealias Reply = CGFloat
    var buttonCornerRadius: CGFloat
    var fitting: RuleSize?
    var proportionalTo: CGFloat?
    var cornerRadiusIsSet = false
    var nestedIn: CGFloat?
    var inset: CGFloat?
}

nonisolated struct ChromeRowCornerRule: MetricsRule {
    static let op = "metrics_chrome_row_corner_radius"
    static var unavailable: Reply { 0 }
    typealias Reply = CGFloat
    var height: CGFloat
}

nonisolated struct CornerSetRule: MetricsRule {
    static let op = "metrics_corner_radius_is_set"
    static var unavailable: Reply { Reply(cornerRadiusIsSet: false, usesChromeRowCorner: false) }
    nonisolated struct Reply: Decodable, Sendable { var cornerRadiusIsSet, usesChromeRowCorner: Bool }
    var paneChromeCornerRadius: CGFloat?
    var densityPaneCornerRadius: CGFloat?
    var floatingPanes: Bool
}

nonisolated struct DefaultRowHeightRule: MetricsRule {
    static let op = "metrics_default_density_row_height"
    static var unavailable: Reply { 0 }
    typealias Reply = CGFloat
    var space1Base: CGFloat
}

nonisolated struct TabsFollowRowsRule: MetricsRule {
    static let op = "metrics_tabs_follow_rows"
    static var unavailable: Reply { false }
    typealias Reply = Bool
    var tabHeightSet, tabStripHeightSet, compactTabs: Bool
}

nonisolated struct TabRowGrowthRule: MetricsRule {
    static let op = "metrics_tab_row_growth"
    static var unavailable: Reply { 0 }
    typealias Reply = CGFloat
    var tabsFollowRows: Bool
    var densityRowHeight, tabHeightValue: CGFloat
}

nonisolated struct TabBarControlRule: MetricsRule {
    static let op = "metrics_tab_bar_control"
    static var unavailable: Reply { Reply(side: 0, cornerRadius: 0) }
    nonisolated struct Reply: Decodable, Sendable { var side, cornerRadius: CGFloat }
    var tabHeight, tabCornerRadius: CGFloat
    var fitting: RuleSize?
}
