import Foundation
import MessagesLabHome
import SwiftUI

/// Burst-texting strategies compared live inside the Chief Thinking & Burst Lab.
enum LabBurstMode: Int, CaseIterable, Identifiable, Sendable {
    case typingAwareCoalesce = 0
    case instantStartMidTurnSteer = 1
    case immediateReplan = 2

    var id: Int { rawValue }

    var shortTitle: String {
        switch self {
        case .typingAwareCoalesce: "Coalesce (800ms)"
        case .instantStartMidTurnSteer: "Mid-Turn Steer"
        case .immediateReplan: "Immediate Replan"
        }
    }

    var title: String {
        switch self {
        case .typingAwareCoalesce: "Typing-Aware Coalesce (800ms)"
        case .instantStartMidTurnSteer: "Instant Start + Mid-Turn Steer"
        case .immediateReplan: "Immediate Replan"
        }
    }

    var summary: String {
        switch self {
        case .typingAwareCoalesce:
            "Holds turn launch for 800ms while you keep typing or send follow-ups, then starts one unified turn with zero wasted cancels."
        case .instantStartMidTurnSteer:
            "Starts immediately on message 1; rapid follow-ups steer into the running turn at safe tool boundaries with Folded into reply receipts."
        case .immediateReplan:
            "Starts immediately on message 1; follow-ups interrupt cleanly between tool boundaries, keeping finished tool results and pivoting the plan."
        }
    }
}

enum LabLayoutMode: Int, CaseIterable, Identifiable, Sendable {
    case sideBySide = 0
    case single = 1

    var id: Int { rawValue }

    var title: String {
        switch self {
        case .sideBySide: "Side-by-Side"
        case .single: "Single"
        }
    }
}

enum LabAppearanceMode: Int, CaseIterable, Identifiable, Sendable {
    case system = 0
    case light = 1
    case dark = 2

    var id: Int { rawValue }

    var title: String {
        switch self {
        case .system: "System"
        case .light: "Light"
        case .dark: "Dark"
        }
    }
}

enum LabStepKind: String, Sendable {
    case thought
    case memory
    case workspace
    case github
    case shell
    case codex
    case steer

    var sfSymbol: String {
        switch self {
        case .thought: "text.alignleft"
        case .memory: "doc.text"
        case .workspace: "square.grid.2x2"
        case .github: "arrow.triangle.branch"
        case .shell: "terminal"
        case .codex: "cpu"
        case .steer: "arrow.turn.down.right"
        }
    }

    var chipLabel: String {
        switch self {
        case .thought: "Thinking"
        case .memory: "Memory"
        case .workspace: "Workspaces"
        case .github: "GitHub"
        case .shell: "Shell"
        case .codex: "Codex"
        case .steer: "Steer"
        }
    }

    var isToolCall: Bool {
        self != .thought && self != .steer
    }
}

enum LabStepStatus: Equatable, Sendable {
    case running
    case completed
    case superseded
}

struct LabTraceStep: Identifiable, Equatable, Sendable {
    let id: UUID
    let kind: LabStepKind
    var title: String
    var target: String
    var toolName: String
    var thoughtDetail: String?
    var inputPreview: String
    var outputPreview: String
    var status: LabStepStatus
    var startedAt: Date
    var duration: TimeInterval

    init(
        id: UUID = UUID(),
        kind: LabStepKind,
        title: String,
        target: String,
        toolName: String,
        thoughtDetail: String? = nil,
        inputPreview: String,
        outputPreview: String,
        status: LabStepStatus,
        startedAt: Date = Date(),
        duration: TimeInterval = 0
    ) {
        self.id = id
        self.kind = kind
        self.title = title
        self.target = target
        self.toolName = toolName
        self.thoughtDetail = thoughtDetail
        self.inputPreview = inputPreview
        self.outputPreview = outputPreview
        self.status = status
        self.startedAt = startedAt
        self.duration = duration
    }
}

extension LabTraceStep {
    /// The step's short name in a strip or a rail ("Memory", "PR #78112", "Your note").
    var shortName: String {
        switch kind {
        case .github:
            if let hash = target.lastIndex(of: "#") {
                return "PR \(target[hash...])"
            }
            return "GitHub"
        case .steer:
            return "Your note"
        case .workspace:
            return "Workspaces"
        default:
            return kind.chipLabel
        }
    }

    /// "0.8s"; a running step shows its time so far.
    var durationText: String {
        String(format: "%.1fs", max(status == .running ? 0 : 0.1, duration))
    }
}

struct LabTurnTrace: Identifiable, Equatable, Sendable {
    let id: UUID
    var startedAt: Date
    var completedAt: Date?
    var steps: [LabTraceStep]
    var currentThought: String
    var ackLine: String
    var plannedStepCount: Int
    var foldedMessageCount: Int
    var isCompleted: Bool

    var toolSteps: [LabTraceStep] {
        steps.filter { $0.kind.isToolCall && $0.status != .superseded }
    }

    /// Messages the turn answers: the first plus every follow-up folded or replanned into it.
    var messageCount: Int { foldedMessageCount + 1 }

    var activeStep: LabTraceStep? {
        steps.last(where: { $0.status == .running }) ?? steps.last
    }

    var completedCount: Int {
        steps.filter { $0.status == .completed }.count
    }

    func totalElapsed(at now: Date) -> TimeInterval {
        if let completedAt {
            return max(0.1, completedAt.timeIntervalSince(startedAt))
        }
        return max(0.0, now.timeIntervalSince(startedAt))
    }

    func activeStepNumber() -> Int {
        let valid = steps.filter { $0.status != .superseded }
        return max(1, valid.count)
    }

    func formattedDuration(at now: Date) -> String {
        let seconds = totalElapsed(at: now)
        if seconds < 10 {
            return String(format: "%.1fs", seconds)
        }
        let whole = Int(seconds.rounded(.down))
        if whole >= 60 {
            return "\(whole / 60)m \(whole % 60)s"
        }
        return "\(whole)s"
    }
}

enum LabDeliveryState: Equatable, Sendable {
    case listening(count: Int)
    case delivered
    case foldedIntoReply
    case triggeredReplan

    var label: String {
        switch self {
        case .listening(let count):
            count > 1 ? "Held · \(count) together" : "Held"
        case .delivered:
            "Delivered"
        case .foldedIntoReply:
            "Read mid-turn"
        case .triggeredReplan:
            "Plan updated"
        }
    }
}

enum LabMessageRole: Equatable, Sendable {
    case user
    case chief
}

struct LabMessage: Identifiable, Equatable, Sendable {
    let id: UUID
    let role: LabMessageRole
    var text: String
    let timestamp: Date
    let burstGroupID: UUID?
    var deliveryState: LabDeliveryState?
    /// Preserved thinking + tool trace permanently attached to completed Chief replies.
    var completedTrace: LabTurnTrace?

    init(
        id: UUID = UUID(),
        role: LabMessageRole,
        text: String,
        timestamp: Date = Date(),
        burstGroupID: UUID? = nil,
        deliveryState: LabDeliveryState? = nil,
        completedTrace: LabTurnTrace? = nil
    ) {
        self.id = id
        self.role = role
        self.text = text
        self.timestamp = timestamp
        self.burstGroupID = burstGroupID
        self.deliveryState = deliveryState
        self.completedTrace = completedTrace
    }
}

enum LabPalette {
    // theme-fixed: iMessage outgoing bubble blue (matches HomeThemePalette.messagesBlue)
    static let iMessageBlue = Color(red: 2.0 / 255.0, green: 132.0 / 255.0, blue: 254.0 / 255.0)
    static let iMessageBlueNS = NSColor(srgbRed: 2.0 / 255.0, green: 132.0 / 255.0, blue: 254.0 / 255.0, alpha: 1) // theme-fixed: iMessage outgoing bubble blue

    static func incomingBubbleFill(for colorScheme: ColorScheme) -> Color {
        colorScheme == .dark ? Color.white.opacity(0.12) : Color.black.opacity(0.065)
    }

    static func subtleSurface(for colorScheme: ColorScheme) -> Color {
        colorScheme == .dark ? Color.white.opacity(0.06) : Color.black.opacity(0.04)
    }

    static func hairlineBorder(for colorScheme: ColorScheme) -> Color {
        colorScheme == .dark ? Color.white.opacity(0.11) : Color.black.opacity(0.08)
    }

    static func windowCanvas(for colorScheme: ColorScheme) -> Color {
        colorScheme == .dark ? Color(nsColor: NSColor(srgbRed: 0.105, green: 0.108, blue: 0.116, alpha: 1))
                             : Color(nsColor: NSColor(srgbRed: 0.978, green: 0.980, blue: 0.986, alpha: 1))
    }

    static func topBarBackground(for colorScheme: ColorScheme) -> Color {
        colorScheme == .dark ? Color(nsColor: NSColor(srgbRed: 0.132, green: 0.136, blue: 0.146, alpha: 1))
                             : Color(nsColor: NSColor(srgbRed: 0.955, green: 0.958, blue: 0.966, alpha: 1))
    }
}
