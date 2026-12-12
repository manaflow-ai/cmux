import AppKit
import Foundation
import SwiftUI

/// The five directions the Chief Thinking & Burst Lab compares side by side.
nonisolated enum LabDirection: Int, CaseIterable, Identifiable, Sendable {
    case headerIsland = 1
    case glassDeck = 2
    case receiptLedger = 3
    case thoughtStream = 4
    case whisperBadge = 5

    var id: Int { rawValue }

    var title: String {
        switch self {
        case .headerIsland: "1 · Top Header Island Pulse"
        case .glassDeck: "2 · Stacked Glass Step Cards"
        case .receiptLedger: "3 · Inline Receipt Ledger"
        case .thoughtStream: "4 · Burst-Aware Thought Stream"
        case .whisperBadge: "5 · Whisper Corner Badge + Side Drawer"
        }
    }

    var shortTitle: String {
        switch self {
        case .headerIsland: "1 · Header Island"
        case .glassDeck: "2 · Glass Deck"
        case .receiptLedger: "3 · Receipt Ledger"
        case .thoughtStream: "4 · Thought Stream"
        case .whisperBadge: "5 · Whisper Badge"
        }
    }

    var caption: String {
        switch self {
        case .headerIsland: "Activity lives in the header capsule"
        case .glassDeck: "Calls stack as a glass deck"
        case .receiptLedger: "A tabular receipt between ask and answer"
        case .thoughtStream: "Burst connector, live reasoning, tool pills"
        case .whisperBadge: "One corner badge, detail in a side drawer"
        }
    }
}

/// Burst-texting strategies compared live inside the lab.
nonisolated enum LabBurstMode: Int, CaseIterable, Identifiable, Sendable {
    case typingAwareCoalesce = 0
    case instantStartMidTurnSteer = 1
    case immediateReplan = 2

    var id: Int { rawValue }

    var title: String {
        switch self {
        case .typingAwareCoalesce: "Typing-Aware Coalesce 800ms"
        case .instantStartMidTurnSteer: "Instant Start + Mid-Turn Steer"
        case .immediateReplan: "Immediate Replan"
        }
    }

    var shortTitle: String {
        switch self {
        case .typingAwareCoalesce: "Coalesce 800ms"
        case .instantStartMidTurnSteer: "Mid-Turn Steer"
        case .immediateReplan: "Replan"
        }
    }

    var idleHint: String {
        switch self {
        case .typingAwareCoalesce: "Enter sends. Chief holds 800ms for your next message, then starts one turn."
        case .instantStartMidTurnSteer: "Enter sends. Chief starts on message 1 and folds follow-ups in at tool boundaries."
        case .immediateReplan: "Enter sends. Chief starts on message 1 and replans on each follow-up."
        }
    }

    var workingHint: String {
        switch self {
        case .typingAwareCoalesce, .instantStartMidTurnSteer:
            "Chief is working. Enter folds a follow-up into this turn."
        case .immediateReplan:
            "Chief is working. Enter replans at the next tool boundary."
        }
    }
}

nonisolated enum LabLayoutMode: Int, CaseIterable, Identifiable, Sendable {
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
