import CmuxMobileSurfaces
import Foundation
import SwiftUI

/// What every region of the activity reads from one state: its color, symbols, count and the
/// place a tap opens. A state the service pushed has no agent, detail or counts, so each field
/// here falls back to something that still reads well.
struct ActivityLook {
    let attributes: MacActivityAttributes
    let state: MacActivityAttributes.ContentState

    var phase: SurfacePhase { state.phase }
    var tint: Color { phase.activityTint }

    /// The agents this activity counts: asks waiting when it needs the person, else agents working.
    var count: Int {
        switch phase {
        case .needsYou: state.waiting
        case .working: state.working ?? 0
        case .done, .failed, .idle: 0
        }
    }

    /// The agent's name, else the Mac's (a state from the service names no agent).
    var title: String { state.agent ?? attributes.macName }

    /// The Mac, and the workspace when known: "Studio · cmux".
    var subtitle: String {
        guard let workspace = state.workspace, !workspace.isEmpty else { return attributes.macName }
        return "\(attributes.macName) · \(workspace)"
    }

    /// The headline the state carries, else the phase's own words.
    var headline: String { state.headline.isEmpty ? phase.activityLabel : state.headline }

    var detail: String? {
        guard let detail = state.detail?.trimmingCharacters(in: .whitespacesAndNewlines), !detail.isEmpty else { return nil }
        return detail
    }

    /// The agent's mark: its own symbol for Claude and Codex, cmux's buddy for any other.
    var agentImage: Image {
        let name = state.agent?.lowercased() ?? ""
        if name.hasPrefix("claude") { return Image("cmux.agent.claude") }
        if name.hasPrefix("codex") { return Image("cmux.agent.codex") }
        return Image("cmux.buddy")
    }

    /// The phase's SF Symbol (a needs-you state by the kind of ask). Each is a filled circle, so
    /// the palette badge (white mark on the tint) reads on any background.
    var phaseSymbol: String {
        switch phase {
        case .working: "ellipsis.circle.fill"
        case .needsYou: state.ask?.kind == .question ? "questionmark.circle.fill" : "hand.raised.circle.fill"
        case .done: "checkmark.circle.fill"
        case .failed: "xmark.circle.fill"
        case .idle: "moon.circle.fill"
        }
    }

    /// Elapsed time is shown only while the turn runs.
    var startedAt: Date? { phase == .working ? state.startedAt : nil }
    var progress: Double? { phase == .working ? state.progress : nil }

    /// The ask the buttons answer, only while the Mac waits on the person.
    var ask: ActivityAsk? { phase == .needsYou ? state.ask : nil }

    /// When the state was written, when it is a real date (a state decoded without one has 1970).
    var updatedAt: Date? { state.updatedAt.timeIntervalSince1970 > 1_600_000_000 ? state.updatedAt : nil }

    /// A tap on the activity: the ask it waits on, else the focused agent, else the app's home.
    var route: SurfaceRoute {
        if let ask { return .ask(eventID: ask.eventID) }
        if let session = state.sessionID, !session.isEmpty { return .agent(macID: attributes.macID, sessionID: session) }
        return .home
    }
}

extension SurfacePhase {
    /// working blue, needs-you orange, done green, failed red.
    var activityTint: Color {
        switch self {
        case .working: .blue
        case .needsYou: .orange
        case .done: .green
        case .failed: .red
        case .idle: .gray
        }
    }

    /// The phase in words, for VoiceOver and a state with no headline.
    var activityLabel: String {
        switch self {
        case .working: String(localized: "liveActivity.phase.working", defaultValue: "Working")
        case .needsYou: String(localized: "liveActivity.phase.needsYou", defaultValue: "Needs you")
        case .done: String(localized: "liveActivity.phase.done", defaultValue: "Finished")
        case .failed: String(localized: "liveActivity.phase.failed", defaultValue: "Stopped with an error")
        case .idle: String(localized: "liveActivity.phase.idle", defaultValue: "Idle")
        }
    }
}

enum ActivityStrings {
    static var stale: String { String(localized: "liveActivity.stale", defaultValue: "Not updated recently") }
    static var allow: String { String(localized: "liveActivity.action.allow", defaultValue: "Allow") }
    static var deny: String { String(localized: "liveActivity.action.deny", defaultValue: "Deny") }
    static var always: String { String(localized: "liveActivity.action.always", defaultValue: "Always") }
    static var answer: String { String(localized: "liveActivity.action.answer", defaultValue: "Answer") }
}
