public import CmuxNextDesign
import CmuxNextPages
import Foundation

/// The unread model every chat page draws, Chief's and every agent's (webviews
/// conversation/unreadBar.ts, the `unread-bar` experiment): where the "New" bar sits and what it
/// says, how it goes once read, where a chat opens, and the count Jump to latest shows for messages
/// that arrive while the person reads history. Lawrence, 2026-12-05: "we should have concept of
/// 'new' bar for our chief; make prototypes and show me; think of how to manage scroll here as
/// well". Debug Settings `agentPane.debug.unreadBar` and Cmd-Shift-P "Unread Bar: ..." pick it live in
/// every open chat: it rides the `composer` page event as `unreadBar` (AgentPaneComposerSetting+Page.swift,
/// webviews composerSettings.ts), as the pane's other Debug look choices do. The raw values are the
/// experiment's arm ids.
public nonisolated enum AgentPaneUnreadBar: String, Sendable, CaseIterable, TunableChoice {
    /// A thin accent line with "New" at its end; opens at it, fades once seen; counts arrivals.
    case quiet
    /// Gray hairlines with "NEW" and the time in the middle; stays until the chat is left.
    case labeled
    /// An accent line with "3 new messages since 8:02 PM"; opens at the latest with the banner.
    case count
    /// A small "New" pill, no line.
    case pill
    /// The shipped bar on the Worked for line, unchanged.
    case current

    public var tunableTitle: String {
        switch self {
        case .quiet: "Quiet line (pick)"
        case .labeled: "Centered label"
        case .count: "Count and time"
        case .pill: "Pill only"
        case .current: "Today's"
        }
    }

    /// One line for the palette row: what the arm does.
    public var summary: String {
        switch self {
        case .quiet: "Accent line, New at its end; opens at it, fades once seen; arrivals counted"
        case .labeled: "Gray lines, NEW and the time centered; stays until you leave the chat"
        case .count: "\"3 new messages since 8:02 PM\"; opens at the latest with the banner"
        case .pill: "A New pill alone; opens at it, fades once seen"
        case .current: "The shipped bar on the Worked for line"
        }
    }

    /// The Debug Settings choice. New and open agent pages follow it live.
    public static let tunable = Tunable<AgentPaneUnreadBar>.choice(
        "agentPane.debug.unreadBar", PageTunables.section, "Unread bar",
        help: "How a chat marks what is new since you looked and how it scrolls: a quiet accent line, a centered label, a count with the time, a pill, or today's bar.",
        default: .quiet, code: "AgentPaneUnreadBar.tunable")
}
