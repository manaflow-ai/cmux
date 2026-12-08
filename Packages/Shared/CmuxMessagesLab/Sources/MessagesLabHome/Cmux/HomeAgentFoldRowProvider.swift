import AppKit
import CmuxHomeCore
import CoreGraphics
import CoreText
import Foundation

/// cmux: an agents row as one pill per agent (``HomeAgentPills``, user 2026-11-03, msg 19960), and a status
/// note or Feed row as a small muted caption line. Before the pills, every row was that line (user
/// 2026-10-31, msg 19414: the "▸ Agent messages (3) · a957" header, a blue underlined link in a gray
/// pill, "is bad"), and each status note of an opened agents row. A drawn custom row (CustomRows.swift, `.fullWidth`) like the table cards
/// (``HomeTableRowProvider``): a chevron, the label ("Agent messages (3)", "Disconnected (5)") and
/// the agents as plain chips, at the bubbles' left edge. A click anywhere on the line opens or closes
/// the fold (`ChatIntents.agentRowClicked`); the provider takes no click itself.
final class HomeAgentFoldRowProvider: TranscriptCustomRowProvider {
    static let kind = "cmux.agentFold"
    /// The line's height.
    static let height: CGFloat = 22
    /// Chevron box, gaps and chip metrics.
    static let chevronWidth: CGFloat = 10
    static let gap: CGFloat = 6
    static let chipHeight: CGFloat = 16
    static let chipPadX: CGFloat = 6
    static let chipGap: CGFloat = 4

    struct Payload: Codable, Hashable {
        var open: Bool
        var label: String
        var chips: [String]
        /// False for an opened note's line: no chevron, the text indented under the fold's label.
        var chevron = true
        /// The header style that draws it (`HomeAgentFoldStyle` raw value in DEBUG); 0, the shipped look, elsewhere.
        var style = 0
        /// What the row is: `fold` (an agents row), `note` or `feed` (a Feed row always draws the shipped look).
        var role = "fold"
        /// An agents row's message count.
        var count = 0
        /// An agents row's agents (all of them; `chips` is what the shipped look names).
        var peers: [String] = []
        /// Each agent's state, in `peers` order: `told`, `reported` or `stopped`.
        var states: [String] = []
        /// The newest message's words (a one-line preview).
        var latest: String?
        /// Each agent's title, in `peers` order (``HomeAgentMessageRow/peerTitles``).
        var titles: [String] = []
        /// Each agent's unread dot, in `peers` order (``HomeAgentMessageRow/peerUnread``); empty: a report is unread.
        var unread: [Bool] = []
        /// Each agent's time, in `peers` order (``HomeAgentFoldRowProvider/time(_:at:now:)``): how long it has
        /// worked ("12m"), or its task's total once it reported or stopped ("1h 4m"); "" for none.
        var times: [String] = []
    }

    /// The header style this provider draws (DEBUG: the Agent Messages Playground registers another).
    let style: Int

    /// A click on an agent's pill (DEBUG pill styles): the agent's id and the row, on the main actor.
    let onPill: (@MainActor @Sendable (String, PartRef) -> Void)?

    /// - Parameters:
    ///   - style: The header style (`HomeAgentFoldStyle` raw value in DEBUG); 0, the shipped look.
    ///   - onPill: What a click on an agent's pill does (the Agent Messages Playground); nil: the click folds as before.
    init(style: Int = 0, onPill: (@MainActor @Sendable (String, PartRef) -> Void)? = nil) {
        self.style = style
        self.onPill = onPill
    }

    /// The registered provider (nil: fold rows stay text bubbles).
    static var installed: HomeAgentFoldRowProvider? { CustomRows.provider(kind) as? HomeAgentFoldRowProvider }

    /// Registers the provider (and the live Liquid Glass pill host on main) once per process.
    static func install() {
        if installed == nil { CustomRows.register(HomeAgentFoldRowProvider()) }
        if Thread.isMainThread, CustomRows.host == nil {
            CustomRows.host = HomeAgentPillGlassHost()
        }
    }

    /// The part for an agents row or a status note as of `now`; nil for a message row, or when not installed.
    static func part(_ row: HomeAgentMessageRow, now: Date = Date()) -> Part? { installed?.part(row, now: now) }

    /// The part for an agents row or a status note, drawn in this provider's style as of `now` (each pill's
    /// time); nil for a message row.
    func part(_ row: HomeAgentMessageRow, now: Date = Date()) -> Part? {
        var payload: Payload
        switch row.kind {
        case let .fold(count, peers, expanded):
            payload = Payload(open: expanded, label: expanded ? CmuxStrings.hideAgentMessages(count) : CmuxStrings.showAgentMessages(count),
                              chips: expanded ? [] : peers)
            (payload.role, payload.count, payload.peers) = ("fold", count, peers)
        case let .note(peer, _, text):
            payload = Payload(open: false, label: "\(peer) · \(text)", chips: [], chevron: false)
            (payload.role, payload.count, payload.peers, payload.states) = ("note", 1, [peer], ["stopped"])
        case .message:
            return nil
        }
        if payload.role != "note" { payload.states = row.peerStates.map { "\($0)" } }
        payload.latest = row.latest
        payload.titles = row.peerTitles
        payload.unread = row.peerUnread
        if payload.role == "fold" { payload.times = payload.peers.indices.map { Self.time(row, at: $0, now: now) } }
        payload.style = style
        let key = [String(describing: payload.style), payload.role, "\(payload.chevron)", "\(payload.open)", payload.label,
                   payload.chips.joined(separator: ","), payload.peers.joined(separator: ","), payload.states.joined(separator: ","),
                   payload.latest ?? "", payload.titles.joined(separator: "\u{1}"),
                   payload.unread.map { $0 ? "1" : "0" }.joined(), payload.times.joined(separator: ",")].joined(separator: "\u{0}")
        guard let custom = try? CustomPart(kind: Self.kind, version: HomeDiagramRowProvider.version(key), value: payload) else { return nil }
        return .custom(custom)
    }

    // MARK: Each agent's time (user 2026-11-19: "would be useful to see how long it has been running for")

    /// Agent `index`'s time on its pill as of `now`: a working agent's time since its task began, from its
    /// first whole minute ("12m", "1h 4m"); a reported or stopped agent's task total (at least "1m"); "" for
    /// a queued agent (it has not started), one under a minute, or one with no dates.
    static func time(_ row: HomeAgentMessageRow, at index: Int, now: Date) -> String {
        guard let start = row.peerStarted[checked: index] ?? nil else { return "" }
        switch row.peerStates[checked: index] ?? .told {
        case .queued:
            return ""
        case .told:
            return minutes(now.timeIntervalSince(start)).map(text) ?? ""
        case .reported, .stopped:
            guard let end = row.peerEnded[checked: index] ?? nil else { return "" }
            return text(minutes(end.timeIntervalSince(start)) ?? 60)
        }
    }

    /// Whether `row` has an agent at work, so its pills' times move with the clock (``nextChange(_:now:)``).
    static func ticks(_ row: HomeAgentMessageRow) -> Bool {
        working(row).contains { _ in true }
    }

    /// When each agent at work on `row` was told its task.
    private static func working(_ row: HomeAgentMessageRow) -> some Sequence<Date> {
        zip(row.peerStates, row.peerStarted).lazy.compactMap { state, start in state == .told ? start : nil }
    }

    /// Seconds from `now` until a working agent's time on `row` next changes (its next whole minute); nil when none works.
    static func nextChange(_ row: HomeAgentMessageRow, now: Date) -> TimeInterval? {
        working(row).map { start in
            60 - max(0, now.timeIntervalSince(start)).truncatingRemainder(dividingBy: 60)
        }.min()
    }

    /// `interval` down to its whole minutes; nil under one.
    private static func minutes(_ interval: TimeInterval) -> TimeInterval? {
        guard interval.isFinite, interval >= 60 else { return nil }
        return interval - interval.truncatingRemainder(dividingBy: 60)
    }

    private static let durationFormatter: DateComponentsFormatter = {
        let formatter = DateComponentsFormatter()
        formatter.unitsStyle = .abbreviated
        formatter.allowedUnits = [.hour, .minute]
        formatter.maximumUnitCount = 2
        return formatter
    }()

    /// "12m", "1h 4m": the system's abbreviated units, in the person's language.
    private static func text(_ wholeMinutes: TimeInterval) -> String {
        durationFormatter.string(from: wholeMinutes) ?? ""
    }

    /// The caption part for a Feed row (``HomeFeedRow``): its source and title on one muted line with
    /// no chevron, like a status note; nil when not installed (the row's text shows instead).
    static func part(feed row: HomeFeedRow) -> Part? {
        guard installed != nil else { return nil }
        var payload = Payload(open: false, label: row.line, chips: [], chevron: false)
        payload.role = "feed"
        let key = "feed\u{0}\(payload.label)"
        guard let custom = try? CustomPart(kind: kind, version: HomeDiagramRowProvider.version(key), value: payload) else { return nil }
        return .custom(custom)
    }

    static func payload(_ part: CustomPart) -> Payload? { part.decode(Payload.self) }

    // MARK: TranscriptCustomRowProvider

    var kind: String { Self.kind }
    var measuresOffMain: Bool { true }
    var drawsRow: Bool { true }
    func layout(for part: CustomPart) -> CustomRowLayout { .fullWidth }
    func makeView() -> CustomRowPlatformView { CustomRowPlatformView() }
    func configure(_ view: CustomRowPlatformView, part: CustomPart, context: CustomRowContext) {}
    func measure(_ part: CustomPart, maxWidth: CGFloat) -> CGSize { CGSize(width: maxWidth, height: Self.height(Self.payload(part))) }
    func estimate(_ part: CustomPart, maxWidth: CGFloat) -> CGSize { measure(part, maxWidth: maxWidth) }

    /// The row's height: an agents row's pills, a note's or Feed row's caption line, or in DEBUG its playground style's.
    private static func height(_ payload: Payload?) -> CGFloat {
        guard let payload else { return height }
        #if DEBUG
        if let style = HomeAgentFoldStyle.drawing(payload) { return style.height(payload) }
        #endif
        return drawsPills(payload) ? HomeAgentPills(payload, shape: .pill, width: .greatestFiniteMagnitude).height : height
    }

    /// The agent whose pill of the shipped agents row `part` holds `point` (the row's body coordinates,
    /// a body `width` wide), or nil: not an agents row, or between pills. The host opens that agent's chat.
    static func peer(_ part: CustomPart, at point: CGPoint, width: CGFloat) -> String? {
        pill(part, at: point, width: width)?.peer
    }

    /// The agent whose pill holds `point` with that pill's frame (the row's body coordinates), or nil.
    static func pill(_ part: CustomPart, at point: CGPoint, width: CGFloat) -> (peer: String, rect: CGRect)? {
        guard part.kind == kind, let payload = payload(part), drawsPills(payload) else { return nil }
        #if DEBUG
        if let style = HomeAgentFoldStyle.drawing(payload) {
            return style.pillShape.flatMap { HomeAgentPills(payload, shape: $0, width: width).pill(at: point) }.map { ($0.peer, $0.rect) }
        }
        #endif
        return HomeAgentPills(payload, shape: .pill, width: width).pill(at: point).map { ($0.peer, $0.rect) }
    }

    /// True for an agents row: the shipped look draws it as one pill per agent.
    static func drawsPills(_ payload: Payload) -> Bool { payload.role == "fold" }

    /// The pill shape for `payload` if it renders as pills, else nil (notes, feed rows, non-pill playground styles).
    static func pillShape(for payload: Payload) -> HomeAgentPills.Shape? {
        guard drawsPills(payload) else { return nil }
        #if DEBUG
        if let style = HomeAgentFoldStyle.drawing(payload) { return style.pillShape }
        #endif
        return .pill
    }

    func plainText(_ part: CustomPart) -> String? {
        guard let payload = Self.payload(part) else { return nil }
        return payload.chips.isEmpty ? payload.label : "\(payload.label) · \(payload.chips.joined(separator: ", "))"
    }

    func drawRow(_ part: CustomPart, in ctx: CGContext, rect: CGRect, context: CustomRowDrawContext) {
        guard let payload = Self.payload(part) else { return }
        #if DEBUG
        if let style = HomeAgentFoldStyle.drawing(payload) {
            style.draw(payload, in: ctx, rect: rect)
            return
        }
        #endif
        if Self.drawsPills(payload) {
            HomeAgentPills(payload, shape: .pill, width: rect.width).draw(ctx, origin: rect.origin)
        } else {
            HomeAgentFoldLine(payload, width: rect.width).draw(ctx, at: rect.origin)
        }
    }

    /// DEBUG pill styles: a click on a pill goes to ``onPill`` with that agent; elsewhere the row folds as before.
    func tapped(_ part: CustomPart, ref: PartRef, at point: CGPoint, width: CGFloat) -> Bool {
        #if DEBUG
        guard let onPill, let payload = Self.payload(part), payload.role != "note",
              let shape = HomeAgentFoldStyle.drawing(payload)?.pillShape,
              let peer = HomeAgentPills(payload, shape: shape, width: width).peer(at: point) else { return false }
        Task { @MainActor in onPill(peer, ref) }
        return true
        #else
        return false
        #endif
    }
}
