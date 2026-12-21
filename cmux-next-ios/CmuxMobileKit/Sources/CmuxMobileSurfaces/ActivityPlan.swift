import Foundation

/// Which Mac activities should exist and what each shows, from a snapshot (pure, tested).
/// The app's activity controller diffs this against the running activities.
public struct ActivityPlan: Sendable, Equatable {
    public struct Entry: Sendable, Equatable {
        public var attributes: MacActivityAttributes
        public var state: MacActivityAttributes.ContentState
        /// The activity should end (its agents are done) and leave the Lock Screen at this date.
        public var endsAt: Date?
        /// Worth an alert (sound and a lit screen) when the state changes to it.
        public var alerts: Bool
    }

    public var entries: [Entry]

    /// A finished Mac's activity stays on the Lock Screen this long.
    public static let doneLinger: TimeInterval = 15 * 60
    /// A turn older than this no longer starts an activity.
    public static let freshness: TimeInterval = 30 * 60
    /// iOS caps a person's activities; the most urgent Macs win.
    public static let maxActivities = 4

    /// - Parameter now: the clock (tests pass a fixed one).
    public static func make(from snapshot: SurfaceSnapshot, now: Date) -> ActivityPlan {
        guard snapshot.connection != .signedOut else { return ActivityPlan(entries: []) }
        let shown = snapshot.redacted()
        var entries: [Entry] = []
        let macIDs = Set(shown.agents.map(\.macID)).union(shown.asks.map(\.macID))
        for macID in macIDs {
            let agents = shown.agents(onMac: macID).filter { $0.phase != .idle }
            let asks = shown.asks(onMac: macID).sorted { ($0.postedAt, $0.eventID) < ($1.postedAt, $1.eventID) }
            let fresh = agents.filter { now.timeIntervalSince($0.updatedAt) < freshness || $0.phase == .working || $0.phase == .needsYou }
            guard !fresh.isEmpty || !asks.isEmpty else { continue }
            let name = shown.mac(macID)?.name ?? asks.first?.macName ?? String(localized: "Mac", bundle: .module)
            let attributes = MacActivityAttributes(macID: macID, macName: name)
            let state = contentState(agents: fresh, asks: asks, previews: shown.previews, now: now)
            let finished = asks.isEmpty && fresh.allSatisfy { $0.phase == .done || $0.phase == .failed }
            let lastUpdate = fresh.map(\.updatedAt).max() ?? now
            entries.append(Entry(attributes: attributes, state: state,
                                 endsAt: finished ? lastUpdate.addingTimeInterval(doneLinger) : nil,
                                 alerts: state.phase == .needsYou || state.phase == .failed))
        }
        entries.sort { ($0.state.phase.urgency, $0.state.updatedAt, $0.attributes.macID) > ($1.state.phase.urgency, $1.state.updatedAt, $1.attributes.macID) }
        return ActivityPlan(entries: Array(entries.prefix(maxActivities)))
    }

    static func contentState(agents: [SurfaceAgent], asks: [SurfaceAsk], previews: Bool, now: Date) -> MacActivityAttributes.ContentState {
        let working = agents.filter { $0.phase == .working }
        let updated = (agents.map(\.updatedAt) + asks.map(\.postedAt)).max() ?? now
        if let ask = asks.first {
            let agent = agents.first { $0.sessionID == ask.sessionID }
            let who = ask.agent ?? agent?.name
            return MacActivityAttributes.ContentState(
                phase: .needsYou,
                headline: Headline.needsYou(agent: who, count: asks.count),
                detail: previews ? nonEmpty(ask.prompt) : nil,
                agent: who,
                workspace: agent?.workspace,
                sessionID: ask.sessionID ?? agent?.sessionID,
                startedAt: agent?.startedAt,
                progress: agent?.progress,
                working: working.count,
                waiting: asks.count,
                ask: ActivityAsk(eventID: ask.eventID, kind: ask.kind, options: previews ? ask.options : [],
                                 allowsAlways: ask.allowsAlways),
                updatedAt: updated)
        }
        let focus = agents.sorted { ($0.phase.urgency, $0.updatedAt, $0.id) > ($1.phase.urgency, $1.updatedAt, $1.id) }.first
        let phase: SurfacePhase = focus?.phase ?? .idle
        let headline: String = switch phase {
        case .working: Headline.working(agent: focus?.name, count: working.count)
        case .failed: Headline.failed(agent: focus?.name)
        case .done: Headline.done(agent: focus?.name, count: agents.filter { $0.phase == .done }.count)
        case .needsYou: Headline.needsYou(agent: focus?.name, count: 1)
        case .idle: ""
        }
        return MacActivityAttributes.ContentState(
            phase: phase,
            headline: headline,
            detail: previews ? focus?.detail.flatMap(nonEmpty) : nil,
            agent: focus?.name,
            workspace: focus?.workspace,
            sessionID: focus?.sessionID,
            startedAt: phase == .working ? focus?.startedAt : nil,
            progress: phase == .working ? focus?.progress : (phase == .done ? 1 : nil),
            working: working.count,
            waiting: 0,
            updatedAt: updated)
    }

    private static func nonEmpty(_ text: String) -> String? {
        let line = text.split(whereSeparator: \.isNewline).first.map(String.init)?.trimmingCharacters(in: .whitespaces)
        return line?.isEmpty == false ? line : nil
    }
}

/// The activity's headline words. The service writes the same words for the same kinds
/// (backend `src/live-activity.ts`); keep them in step.
public enum Headline {
    public static func needsYou(agent: String?, count: Int) -> String {
        if count > 1 { return String(localized: "\(count) agents need you", bundle: .module) }
        if let agent { return String(localized: "\(agent) needs you", bundle: .module) }
        return String(localized: "An agent needs you", bundle: .module)
    }

    public static func working(agent: String?, count: Int) -> String {
        if count > 1 { return String(localized: "\(count) agents working", bundle: .module) }
        if let agent { return String(localized: "\(agent) is working", bundle: .module) }
        return String(localized: "An agent is working", bundle: .module)
    }

    public static func done(agent: String?, count: Int) -> String {
        if count > 1 { return String(localized: "\(count) agents finished", bundle: .module) }
        if let agent { return String(localized: "\(agent) finished", bundle: .module) }
        return String(localized: "Finished", bundle: .module)
    }

    public static func failed(agent: String?) -> String {
        if let agent { return String(localized: "\(agent) stopped with an error", bundle: .module) }
        return String(localized: "An agent stopped with an error", bundle: .module)
    }
}
