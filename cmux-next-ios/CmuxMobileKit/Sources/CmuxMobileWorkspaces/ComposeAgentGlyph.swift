import SwiftUI

/// The agent rows' mark in the New Workspace panel (Developer > Switches > Agent Glyph,
/// `devswitch.compose.agentGlyph`): New Agent Chat and New Agent Workspace. Aziz, 2026-12-15: the agent
/// symbol is his "biggest ick", so these replace only it; every other row keeps its symbol.
enum ComposeAgentGlyph: String, CaseIterable {
    /// Today's SF Symbols (two speech bubbles, a sparkle).
    case symbols
    /// Two eyes glancing up and ahead: someone is looking at your work.
    case glance
    /// The terminal's block cursor with two eyes cut out: the cursor that types for you.
    case buddy
    /// One pen stroke that curls once and heads off: the agent's own loop, then onward.
    case loop
    /// A block cursor with a moon on its orbit: something working around your cursor.
    case satellite
    /// A shell transcript: your `›` line, then the agent's `‹` answer, dimmed.
    case transcript
    /// The block cursor running on its own, speed lines behind it.
    case runner

    init(_ raw: String) { self = Self(rawValue: raw) ?? .symbols }

    /// The mark on the 24-unit grid; empty for `symbols`.
    var parts: [ComposeGlyphPart] {
        switch self {
        case .symbols: []
        case .glance: [.stroke("M 11.90 12.40 C 11.90 14.77 9.97 16.70 7.60 16.70 C 5.23 16.70 3.30 14.77 3.30 12.40 C 3.30 10.03 5.23 8.10 7.60 8.10 C 9.97 8.10 11.90 10.03 11.90 12.40 Z", 1), .stroke("M 20.70 12.40 C 20.70 14.77 18.77 16.70 16.40 16.70 C 14.03 16.70 12.10 14.77 12.10 12.40 C 12.10 10.03 14.03 8.10 16.40 8.10 C 18.77 8.10 20.70 10.03 20.70 12.40 Z", 1), .fill("M 11.10 11.20 C 11.10 12.30 10.20 13.20 9.10 13.20 C 8.00 13.20 7.10 12.30 7.10 11.20 C 7.10 10.10 8.00 9.20 9.10 9.20 C 10.20 9.20 11.10 10.10 11.10 11.20 Z", 1), .fill("M 19.90 11.20 C 19.90 12.30 19.00 13.20 17.90 13.20 C 16.80 13.20 15.90 12.30 15.90 11.20 C 15.90 10.10 16.80 9.20 17.90 9.20 C 19.00 9.20 19.90 10.10 19.90 11.20 Z", 1)]
        case .buddy: [.cutout("M 9 4.5 L 15 4.5 C 17.2092 4.5 19 6.2908 19 8.5 L 19 15.5 C 19 17.7092 17.2092 19.5 15 19.5 L 9 19.5 C 6.7908 19.5 5 17.7092 5 15.5 L 5 8.5 C 5 6.2908 6.7908 4.5 9 4.5 Z M 9.5 9 L 9.500000000000002 9 C 10.16276 9 10.700000000000001 9.53724 10.700000000000001 10.2 L 10.700000000000001 12.4 C 10.700000000000001 13.062759999999999 10.16276 13.6 9.500000000000002 13.6 L 9.5 13.6 C 8.837240000000001 13.6 8.3 13.062759999999999 8.3 12.4 L 8.3 10.2 C 8.3 9.53724 8.837240000000001 9 9.5 9 Z M 14.5 9 L 14.500000000000002 9 C 15.16276 9 15.700000000000001 9.53724 15.700000000000001 10.2 L 15.700000000000001 12.4 C 15.700000000000001 13.062759999999999 15.16276 13.6 14.500000000000002 13.6 L 14.5 13.6 C 13.837240000000001 13.6 13.3 13.062759999999999 13.3 12.4 L 13.3 10.2 C 13.3 9.53724 13.837240000000001 9 14.5 9 Z", 1)]
        case .loop: [.stroke("M 2.8 17 C 7.5 17 10.8 15 12.6 11.8 C 14.4 8.6 12.6 5.6 10.4 7 C 8 8.6 10.6 15.2 15.2 14.6 C 17.4 14.3 19.2 12.4 20.6 10.2", 1), .stroke("M 20.72 14.30 L 20.90 9.70 L 16.83 11.85", 1)]
        case .satellite: [.stroke("M 20.48 7.49 C 21.57 9.54 18.65 13.22 13.97 15.71 C 9.29 18.20 4.61 18.56 3.52 16.51 C 2.43 14.46 5.35 10.78 10.03 8.29 C 14.71 5.80 19.39 5.44 20.48 7.49 Z", 0.45), .fill("M 10.9 7.2 L 13.099999999999998 7.2 C 13.817989999999998 7.2 14.399999999999999 7.7820100000000005 14.399999999999999 8.5 L 14.399999999999999 15.5 C 14.399999999999999 16.21799 13.817989999999998 16.8 13.099999999999998 16.8 L 10.9 16.8 C 10.18201 16.8 9.6 16.21799 9.6 15.5 L 9.6 8.5 C 9.6 7.7820100000000005 10.18201 7.2 10.9 7.2 Z", 1), .fill("M 19.71 6.18 C 19.71 7.23 18.86 8.08 17.81 8.08 C 16.76 8.08 15.91 7.23 15.91 6.18 C 15.91 5.13 16.76 4.28 17.81 4.28 C 18.86 4.28 19.71 5.13 19.71 6.18 Z", 1)]
        case .transcript: [.stroke("M 3.5 5.5 L 6.8 8 L 3.5 10.5", 1), .stroke("M 10 8 L 20.5 8", 1), .stroke("M 20.5 13.5 L 17.2 16 L 20.5 18.5", 0.5), .stroke("M 3.5 16 L 14 16", 0.5)]
        case .runner: [.fill("M 15.4 6.5 L 18.1 6.5 C 18.87322 6.5 19.5 7.12678 19.5 7.9 L 19.5 16.1 C 19.5 16.87322 18.87322 17.5 18.1 17.5 L 15.4 17.5 C 14.62678 17.5 14 16.87322 14 16.1 L 14 7.9 C 14 7.12678 14.62678 6.5 15.4 6.5 Z", 1), .stroke("M 3 9 L 10.5 9", 0.45), .stroke("M 5.5 12 L 10.5 12", 0.7), .stroke("M 2 15 L 10.5 15", 0.45)]
        }
    }
}
