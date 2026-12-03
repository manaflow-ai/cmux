import CmuxDomain
import Foundation

/// The one question a close can ask, as the Mac asks it: only while a closing terminal is doing
/// work. A working agent in it (or one waiting on an answer) is that agent's question ("Codex is
/// still working."); else a foreground program other than the shell asks "Still running: sleep.".
/// Idle shells, browser tabs and agent chats close at once. A tab's title is never read: a
/// program named in a title says nothing about what runs.
struct TabClosePrompt: Equatable, Identifiable, Sendable {
    var title: String
    var message: String

    var id: String { title }
}

/// What a close shows and when. A working agent asks at once (`immediate`). Otherwise the Mac is
/// asked what runs; if it has not answered within `pendingAfter` the question shows as pending
/// (`pending`), and the answer then fills it in, or closes the tabs when every shell is idle
/// (`afterReply`).
struct TabClosePlan: Sendable {
    static let pendingAfter: Duration = .milliseconds(250)
    static let checkingMessage = "Checking what\u{2019}s running on the Mac\u{2026}"

    enum Outcome: Equatable, Sendable {
        case ask(TabClosePrompt)
        case close
    }

    private let title: String
    /// The agent whose work the close would end, if any.
    private let agent: String?
    /// The terminals whose foreground program the Mac is asked for: none while an agent's
    /// question already stands.
    let terminalIDs: [WorkspaceTab.ID]

    init(closing tabs: [WorkspaceTab]) {
        title = tabs.count == 1 ? "Close \u{201C}\(tabs[0].title)\u{201D}?" : "Close \(tabs.count) tabs?"
        let terminals = tabs.filter { $0.kind == .terminal }
        agent = terminals.lazy.compactMap(\.busyAgent).first.map { $0.isEmpty ? "The agent" : $0 }
        terminalIDs = agent == nil ? terminals.map(\.id) : []
    }

    /// False: nothing in these tabs can be doing work, so they close at once.
    var asks: Bool { agent != nil || !terminalIDs.isEmpty }

    /// The question that needs no answer from the Mac.
    var immediate: TabClosePrompt? {
        agent.map { TabClosePrompt(title: title, message: "\($0) is still working.") }
    }

    /// The question while the Mac is being asked.
    var pending: TabClosePrompt { TabClosePrompt(title: title, message: Self.checkingMessage) }

    /// The Mac answered with the programs running in `terminalIDs`.
    func afterReply(programs: [String]) -> Outcome {
        if let immediate { return .ask(immediate) }
        let unique = Set(programs.filter { !$0.isEmpty }).sorted()
        guard !unique.isEmpty else { return .close }
        return .ask(TabClosePrompt(title: title, message: "Still running: \(unique.joined(separator: ", "))."))
    }
}
