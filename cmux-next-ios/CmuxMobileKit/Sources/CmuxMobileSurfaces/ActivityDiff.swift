import Foundation

/// What the app does to the running activities so they show `ActivityPlan` (pure, tested).
/// The app's activity controller runs the steps with ActivityKit.
public enum ActivityStep: Sendable, Equatable {
    /// Start an activity for a Mac that has none.
    case request(ActivityPlan.Entry)
    /// Show a new state; `alert`: light the screen and sound (the phase changed to one worth it).
    case update(id: String, state: MacActivityAttributes.ContentState, alert: Bool)
    /// End it: with its last state, leaving the Lock Screen at `at` (nil: at once).
    case end(id: String, state: MacActivityAttributes.ContentState?, at: Date?)
}

public enum ActivityDiff {
    /// An activity that runs now (active or stale, not ended).
    public struct Running: Sendable, Equatable {
        public var id: String
        public var macID: String
        public var state: MacActivityAttributes.ContentState

        public init(id: String, macID: String, state: MacActivityAttributes.ContentState) {
            self.id = id
            self.macID = macID
            self.state = state
        }
    }

    /// - Parameters:
    ///   - running: the activities that run, in ActivityKit's order.
    ///   - knownMacs: Macs whose agents the app reads live now. A running activity of a Mac the
    ///     plan leaves out is ended only when the app knows that Mac: before its list arrives (a
    ///     launch, a link down) the service's pushes may be what keeps it current.
    public static func make(plan: ActivityPlan, running: [Running], knownMacs: Set<String>) -> [ActivityStep] {
        var steps: [ActivityStep] = []
        var byMac: [String: Running] = [:]
        for activity in running {
            if byMac[activity.macID] == nil {
                byMac[activity.macID] = activity
            } else {
                // One activity per Mac: a second one (a push-to-start that raced the app's own) goes.
                steps.append(.end(id: activity.id, state: nil, at: nil))
            }
        }
        var planned: Set<String> = []
        for entry in plan.entries {
            let mac = entry.attributes.macID
            planned.insert(mac)
            guard let current = byMac[mac] else {
                // A Mac that only finished starts nothing: its notification already said so.
                if entry.endsAt == nil { steps.append(.request(entry)) }
                continue
            }
            if let endsAt = entry.endsAt {
                steps.append(.end(id: current.id, state: entry.state, at: endsAt))
            } else if !sameShown(current.state, entry.state) {
                steps.append(.update(id: current.id, state: entry.state,
                                     alert: entry.alerts && current.state.phase != entry.state.phase))
            }
        }
        for activity in byMac.values.sorted(by: { $0.id < $1.id })
        where !planned.contains(activity.macID) && knownMacs.contains(activity.macID) {
            steps.append(.end(id: activity.id, state: nil, at: nil))
        }
        return steps
    }

    /// The two states draw the same: the clock of the last change alone is no update (an agent
    /// at work moves it every few seconds, and each update costs the Lock Screen a redraw).
    public static func sameShown(_ a: MacActivityAttributes.ContentState, _ b: MacActivityAttributes.ContentState) -> Bool {
        var a = a
        a.updatedAt = b.updatedAt
        return a == b
    }
}

extension MacActivityAttributes.ContentState {
    /// The state right after the person answered `ask` from the activity: the button leaves at
    /// once, the agent is back at work, one fewer waits. The next snapshot (or the service's
    /// push) says the rest.
    public func answered(now: Date) -> Self {
        var next = self
        next.ask = nil
        next.waiting = max(0, waiting - 1)
        next.phase = .working
        let working = (working ?? 0) + 1
        next.working = working
        next.headline = Headline.working(agent: agent, count: working)
        next.startedAt = now
        next.progress = nil
        next.updatedAt = now
        return next
    }
}
