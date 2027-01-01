// DEBUG and Demo builds only, as the rest of the mock content.
#if DEBUG
import Foundation

/// How much sample content setup's intro pictures show: what fits whole between the bars of a display
/// `height` points tall (`CMUX_MOBILE_DEMO_TOUR`), so no line is caught half under one.
public struct DemoTour: Sendable {
    public let height: Double

    /// Nil outside the captures: the demo shows all it has.
    public static let current = ProcessInfo.processInfo.environment["CMUX_MOBILE_DEMO_TOUR"]
        .flatMap(Double.init).map(DemoTour.init)

    public init(height: Double) { self.height = height }

    /// The turn before the agent's waiting question.
    public enum AgentTurn: Sendable { case none, line, table, report }
    public var agentTurn: AgentTurn {
        switch height {
        case ..<950: .none
        case ..<1100: .line
        case ..<1250: .table
        default: .report
        }
    }

    /// The last messages of Chief's sample conversation, of its 8.
    public var chiefMessages: Int {
        switch height {
        case ..<700: 3
        case ..<800: 4
        case ..<900: 5
        case ..<1000: 6
        default: 8
        }
    }

    /// Sample workspaces that would sit behind the list's floating buttons.
    public var hiddenWorkspaces: Set<String> {
        switch height {
        case ..<760: ["ws-design", "ws-blog", "ws-release"]
        case ..<1000: ["ws-blog", "ws-release"]
        default: []
        }
    }
}
#endif
