import CmuxNextDesign
import Foundation

/// The `sidebar_hover_card_rules` reducer op (`cmux-layout-reducer/src/sidebar_hover_card_rules.rs`): which facts the
/// workspace hover card shows and in which order, its layout's cut, the history it lists and its stats. One call per
/// card made (a hover), never one per row. The words, icons and formatters stay in `WorkspaceHoverCardContent`.
nonisolated enum RustSidebarHoverCard {
    static let op = "sidebar_hover_card_rules"

    /// A fact another part of the card made (`WorkspaceHoverCardWork`, `WorkspaceHoverCardOrigin`).
    struct Listed: Encodable { var kind: String; var text: String }

    /// `SidebarWorkspace` as the rules read it.
    struct Workspace: Encodable {
        var title: String
        var needs_input: String?
        var muted: Bool
        var description: String?
        var task_status: String?
        var notification_text: String?
        var unread: Int
        var agent_display_name: String?
        var agent_former_name: String?
        var formerly: String?
        var agent_name: String?
        var model: String?
        var usage: String?
        var context_tokens: Int?
        var context_window: Int?
        var task: String?
        var work: [Listed]
        var origin: [Listed]
        var origin_footer: Bool
        var freed: Int
        var presence: [String]
        var command: String?
        var command_since: Bool
        var directory: String?
        var branch: String?
        var pull_request: String?
        var ports: String?
        var last_message: String?
        var reported: [String]
        var checklist: [String]
        var waits_for_person: Bool
        var needs_you_chip: Bool
        var activity_since: Bool
        var last_activity: Double?
    }

    struct Machine: Encodable {
        var kind: String
        var name: String
        var status: String

        init(_ machine: SidebarMachine) {
            kind = machine.kind.rawValue
            name = machine.name
            status = RustSidebarHoverCard.snake(machine.status.rawValue)
        }
    }

    struct PullRequest: Encodable {
        var state: String
        var number: Int
        var title: String
        var additions: Int
        var deletions: Int
        var repository: String

        init(_ item: SidebarPullRequestItem) {
            state = item.state.rawValue
            number = item.number
            title = item.title
            additions = item.additions
            deletions = item.deletions
            repository = item.repository
        }

        static func list(_ badge: SidebarPullRequestBadge?) -> [PullRequest]? { badge.map { $0.items.map(PullRequest.init) } }
    }

    struct Entry: Encodable {
        var kind: String
        var date: Double
        var text: String?
        var is_notice: Bool

        init(_ entry: SidebarTimelineEntry) {
            kind = entry.kind.rawValue
            date = entry.date.timeIntervalSince1970
            text = entry.text
            is_notice = entry.isNotice
        }
    }

    struct Options: Encodable {
        var layout: String
        var shows_timings: Bool
        var shows_prompts: Bool
        var shows_waiting: Bool
        var shows_git: Bool
        var shows_ports: Bool
        var max_rows: Int

        init(_ options: WorkspaceHoverCardOptions) {
            layout = options.layout.rawValue
            shows_timings = options.showsTimings
            shows_prompts = options.showsPrompts
            shows_waiting = options.showsWaiting
            shows_git = options.showsGit
            shows_ports = options.showsPorts
            max_rows = options.maxRows
        }
    }

    /// `{rule: "card", ...}`: the card for one workspace (`make`).
    struct CardRequest: Encodable {
        let rule = "card"
        var workspace: Workspace
        var machine: Machine?
        var now: Double
        var options: Options
        var timeline: [Entry]
        var pull_requests: [PullRequest]?
        var home: String
        var since_looked: String?
        var port_links: Int?
    }

    /// A color the card draws (`HoverCardTone`).
    enum Tone: String, Decodable {
        case primary, secondary, tertiary, success, attention, danger, merged

        var hover: HoverCardTone {
            switch self {
            case .primary: .primary
            case .secondary: .secondary
            case .tertiary: .tertiary
            case .success: .success
            case .attention: .attention
            case .danger: .danger
            case .merged: .merged
            }
        }
    }

    /// One row of the card, without its icon or its words when those are the app's.
    struct Fact: Decodable {
        var kind: String
        var text: String?
        var index: Int?
        var count: Int?
        var lines: Int
        var preview: Bool?
        var timed: Bool?
        var tone: Tone?
        /// `offline`, `installing` or `attention` (`Strings.attentionStatus`).
        var word: String?
        var share: Double?
        var additions: Int?
        var deletions: Int?
    }

    struct Listing: Decodable { var index: Int; var text: String? }
    struct Stats: Decodable { var prompts: Int; var worked: Double }

    struct Card: Decodable {
        var facts: [Fact]
        var host: Bool
        var age: Bool
        var activity_since: Bool
        var timeline: [Listing]
        var stats: Stats?
        var ports: [Fact]
        var ports_text: Bool
    }

    /// `{rule: "preview", ...}`.
    struct PreviewRequest: Encodable {
        let rule = "preview"
        var workspace: Workspace
        var pull_requests: [PullRequest]?
        var shows_git: Bool
    }

    struct PreviewReply: Decodable { var preview: String; var message: String? }

    /// `{rule: "meaningful_folder", ...}`.
    struct FolderRequest: Encodable {
        let rule = "meaningful_folder"
        var directory: String?
        var home: String
    }

    struct FolderReply: Decodable { var folder: String? }

    /// `{rule: "connection", ...}`.
    struct ConnectionRequest: Encodable {
        let rule = "connection"
        var status: String
    }

    struct ConnectionReply: Decodable { var tone: Tone; var word: String? }

    static func card(_ request: CardRequest) -> Card? { RustSidebarClient.call(op, request, as: Card.self) }

    /// A Swift raw value ("pausedIdle") as the rules' word ("paused_idle").
    static func snake(_ raw: String) -> String {
        raw.reduce(into: "") { word, c in word += c.isUppercase ? "_" + c.lowercased() : String(c) }
    }
}
