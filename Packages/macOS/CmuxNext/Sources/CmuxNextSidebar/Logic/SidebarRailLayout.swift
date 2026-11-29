import CmuxNextDesign
public import CoreGraphics

/// One mark on the sidebar rail (`sidebar.style` = rail,
/// plans/cmux-next/minimal-sidebar.md): a workspace, or a collapsed group
/// drawn as one mark.
public nonisolated struct SidebarRailMark: Hashable, Sendable {
    /// What the mark stands for (the Cmd-digit and click target).
    public enum Target: Hashable, Sendable {
        case workspace(WorkspaceID)
        case group(GroupID)
    }

    /// The state a mark shows, most urgent wins in a collapsed group.
    public enum State: Int, Hashable, Sendable, Comparable {
        case idle
        case working
        case unread

        public static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    public var target: Target
    public var isSelected: Bool
    public var state: State

    public init(target: Target, isSelected: Bool, state: State) {
        self.target = target
        self.isSelected = isSelected
        self.state = state
    }

    /// A workspace's mark: unread first, then a working agent or activity.
    public init(workspace: SidebarWorkspace, isSelected: Bool) {
        let busy: Bool = if case .busy = workspace.activity { true } else { false }
        let state: State = workspace.unread.isUnread ? .unread : workspace.agentWorking || busy ? .working : .idle
        self.init(target: .workspace(workspace.id), isSelected: isSelected, state: state)
    }
}

/// Where each rail mark sits: one short tick per mark, a larger gap between groups, shrinking in proportion when they
/// do not fit. Rust lays them out (cmux-layout-reducer sidebar_rail_layout.rs, the `sidebar_rail_layout` op).
public nonisolated struct SidebarRailLayout: Hashable, Sendable {
    public struct Tick: Hashable, Sendable {
        public var mark: SidebarRailMark
        public var rect: CGRect
        /// The top of the tick's row (`row(of:railWidth:)`).
        public var rowY: CGFloat = 0
    }

    /// The geometry, in points. Defaults are the shipped design (variant A,
    /// "Hairline ticks", in plans/cmux-next/minimal-sidebar-gallery).
    public struct Metrics: Hashable, Sendable, Encodable {
        public var railWidth: CGFloat = 6
        public var tickHeight: CGFloat = 2
        public var tickWidth: CGFloat = 4
        /// A selected tick spans the rail.
        public var selectedTickWidth: CGFloat = 6
        public var pitch: CGFloat = 6
        public var groupGap: CGFloat = 8

        public init() {}
    }

    public private(set) var ticks: [Tick] = []
    /// The share of the natural pitch the marks got (1 when they fit).
    public private(set) var scale: CGFloat = 1
    /// The distance between two ticks of a group now (the natural pitch times `scale`).
    public private(set) var pitch: CGFloat = 0

    private struct Request: Encodable { var groups: [[Bool]]; var top, available: CGFloat; var metrics: Metrics }
    private struct Reply: Decodable { var ticks: [Placed]; var scale, pitch: CGFloat }
    private struct Placed: Decodable { var y, width, height, rowY: CGFloat }

    /// - Parameters:
    ///   - groups: The marks in sidebar order, one array per group or loose run; empty groups are skipped.
    ///   - top: The first tick's top, in flipped coordinates (y grows down).
    ///   - available: The height the ticks may use from `top`.
    public init(groups: [[SidebarRailMark]], top: CGFloat, available: CGFloat, metrics: Metrics = Metrics()) {
        let request = Request(groups: groups.map { $0.map(\.isSelected) }, top: top, available: available, metrics: metrics)
        guard let reply = RustSidebarClient.call("sidebar_rail_layout", request, as: Reply.self) else { return }
        let marks = groups.joined()
        guard reply.ticks.count == marks.count else { return }
        (scale, pitch) = (reply.scale, reply.pitch)
        ticks = zip(marks, reply.ticks).map { Tick(mark: $0, rect: CGRect(x: 0, y: $1.y, width: $1.width, height: $1.height), rowY: $1.rowY) }
    }

    /// The row a tick stands for, in the rail's (flipped) coordinates: the rail's full width and one
    /// pitch tall around the tick, so a group's rows touch and the pointer never falls between two
    /// of them. A row's hover card puts its top on the row's top.
    public func row(of tick: Tick, railWidth: CGFloat) -> CGRect {
        CGRect(x: 0, y: tick.rowY, width: railWidth, height: pitch)
    }

    /// The tick nearest `y` (flipped), within half a pitch; a click aims at a 2 pt line.
    public func tick(near y: CGFloat) -> Tick? {
        guard let nearest = ticks.min(by: { abs($0.rect.midY - y) < abs($1.rect.midY - y) }) else { return nil }
        let reach = max(3, (ticks.count > 1 ? abs(ticks[1].rect.midY - ticks[0].rect.midY) : 6) / 2 + 1)
        return abs(nearest.rect.midY - y) <= reach ? nearest : nil
    }
}
