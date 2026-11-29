import CmuxNextDesign
import Foundation

/// The `sidebar_hover_card_rules` op of `cmux_layout_reducer_json` (cmux-layout-reducer sidebar_hover_card_rules.rs):
/// which facts the workspace hover card shows and in which order, its layout's cut, the history it lists and its
/// stats, the preview line, the place and the machine link's color. Swift keeps the words, the icons and the
/// formatters: a fact whose words are a fixed localized phrase comes back with its `kind` (and `count`) and no text,
/// and a fact from one of the app's lists (a status entry, a checklist item, a port link) comes back with its `index`.
/// Field names are the Rust structs' (snake_case). A refused call answers nil.
nonisolated enum RustSidebarHoverCard {
    struct Listed: Encodable { var kind: String; var text: String }
    struct PrItem: Encodable { var state: String; var number: Int; var title: String; var additions: Int; var deletions: Int; var repository: String }
    struct Machine: Encodable { var kind: String; var name: String; var status: String }
    struct Entry: Encodable { var kind: String; var date: Double; var text: String?; var is_notice: Bool }
    struct Options: Encodable {
        var layout: String, shows_timings: Bool, shows_prompts: Bool, shows_waiting: Bool, shows_git: Bool, shows_ports: Bool
        var max_rows: Int
    }
    struct Workspace: Encodable {
        var title: String, needs_input: String?, muted: Bool, description: String?, task_status: String?
        var notification_text: String?, unread: Int, agent_display_name: String?, agent_former_name: String?
        var formerly: String?, agent_name: String?, model: String?, usage: String?, context_tokens: Double?
        var context_window: Double?, task: String?, work: [Listed], origin: [Listed], origin_footer: Bool, freed: Int
        var presence: [String], command: String?, command_since: Bool, directory: String?, branch: String?
        var pull_request: String?, ports: String?, last_message: String?, reported: [String], checklist: [String]
        var waits_for_person: Bool, needs_you_chip: Bool, activity_since: Bool, last_activity: Double?
    }
    struct Request: Encodable {
        var rule: String, workspace: Workspace?, machine: Machine?, now: Double?, options: Options?, timeline: [Entry]?
        var pull_requests: [PrItem]?, home: String?, since_looked: String?, port_links: Int?, shows_git: Bool?
        var directory: String?, status: String?, report: Bool?, cpu: Double?, history: [Double]?, looked: Double?
        init(_ rule: String) { self.rule = rule }
    }
    enum Tone: String, Decodable {
        case primary, secondary, tertiary, success, attention, danger, merged
        var ink: HoverCardTone {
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
    enum Word: String, Decodable { case offline, installing, attention }
    struct Fact: Decodable {
        var kind: String; var text: String?; var index: Int?; var count: Int?; var lines: Int; var preview: Bool?
        var timed: Bool?; var tone: Tone?; var word: Word?; var additions: Int?; var deletions: Int?
    }
    struct Listing: Decodable { var index: Int; var text: String? }
    struct Stats: Decodable { var prompts: Int; var worked: Double }
    struct Card: Decodable {
        var facts: [Fact]; var host: Bool; var activity_since: Bool; var timeline: [Listing]; var stats: Stats?
        var ports: [Fact]; var ports_text: Bool
    }
    struct Row: Decodable { var tone: Tone; var bars: [Double]? }
    struct SinceLooked: Decodable { var done: Int; var asked: Int; var failed: Int }
    /// Every non-card reply's fields; each rule fills its own (`preview` and `message`, `folder`, `tone` and `word`, `row`).
    struct Reply: Decodable { var preview: String?; var message: String?; var folder: String?; var tone: Tone?; var word: Word?; var row: Row?; var since_looked: SinceLooked? }

    static func card(_ request: Request) -> Card? { RustSidebarClient.call("sidebar_hover_card_rules", request, as: Card.self) }
    static func call(_ request: Request) -> Reply? { RustSidebarClient.call("sidebar_hover_card_rules", request, as: Reply.self) }
    /// The `connection` rule (`connection_tone`, `connection_word`) for a machine status's Swift case name.
    static func connection(_ status: String) -> Reply? {
        var request = Request("connection")
        request.status = snake(status)
        return call(request)
    }
    /// The `since_looked` rule: what finished, asked and failed after `looked` (seconds since 1970); nil for nothing.
    static func sinceLooked(_ timeline: [SidebarTimelineEntry], after looked: Double) -> SinceLooked? {
        var request = Request("since_looked")
        (request.timeline, request.looked) = (timeline.map(wire), looked)
        return call(request)?.since_looked
    }
    static func wire(_ entry: SidebarTimelineEntry) -> Entry {
        Entry(kind: entry.kind.rawValue, date: entry.date.timeIntervalSince1970, text: entry.text, is_notice: entry.isNotice)
    }
    /// The `same_title` rule of `sidebar_row_rules`: equal once trimmed, ignoring case and diacritics; empty names nothing.
    static func sameTitle(_ a: String, _ b: String) -> Bool {
        struct Same: Encodable { var rule = "same_title"; var a: String; var b: String }
        struct Reply: Decodable { var same: Bool }
        return RustSidebarClient.call("sidebar_row_rules", Same(a: a, b: b), as: Reply.self)?.same ?? false
    }
    static func wire(_ item: SidebarPullRequestItem) -> PrItem {
        PrItem(state: item.state.rawValue, number: item.number, title: item.title, additions: item.additions,
               deletions: item.deletions, repository: item.repository)
    }
    /// A Swift case name (`updateAvailable`) as the Rust enums spell it (`update_available`).
    static func snake(_ name: String) -> String {
        name.reduce(into: "") { out, c in out += c.isUppercase ? "_" + c.lowercased() : String(c) }
    }
}
