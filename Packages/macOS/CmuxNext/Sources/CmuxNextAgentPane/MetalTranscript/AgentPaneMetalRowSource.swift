import CmuxNextDesign
import Foundation
#if DEBUG || CMUX_BENCH_HOOKS

/// Where the Metal transcript's rows come from while its switch is on: the page's own drawn rows, or the app's reading of
/// the chat's records (``AgentPaneMetalRecords``), the fallback to compare with. A pane with no page host (the old WebKit
/// host) always reads the records.
nonisolated enum AgentPaneMetalRowSource: String, Sendable, CaseIterable, TunableChoice {
    /// The rows React has computed and drawn, posted by its page (webviews `acpmux/metalRows`).
    case page
    /// The app's own rows from the frames the page is sent (``AgentPaneMetalFeed``).
    case records

    var tunableTitle: String {
        switch self {
        case .page: "The page's own rows"
        case .records: "The app's reading of the records"
        }
    }

    static let tunable = Tunable<AgentPaneMetalRowSource>.choice(
        "agentChat.metalTranscript.rows", .panes, "Metal transcript: rows",
        help: "While the Metal transcript is on: the page's own rows draws what React has computed, folds and words "
            + "included; the app's reading of the records makes the rows again in Swift. A change loads the panes' pages again.",
        default: .page, code: "AgentPaneMetalRowSource.tunable")
}

extension AgentPaneMetalRowSource {
    /// The pick, from the store the layout's is kept in; read in a tracked scope it follows the pick.
    @MainActor static var current: AgentPaneMetalRowSource { tunable.value(in: AgentPaneMetalLayout.store) }
}
#endif
