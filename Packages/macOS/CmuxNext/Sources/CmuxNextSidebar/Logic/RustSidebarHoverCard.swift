import CmuxNextDesign
import Foundation

/// The `sidebar_hover_card_rules` op of `cmux_layout_reducer_json` (cmux-layout-reducer sidebar_hover_card_rules.rs):
/// which facts the workspace hover card shows and in which order, its layout's cut, the history it lists and its
/// stats, the preview line, the place and the machine link's color. Swift keeps the words, the icons and the
/// formatters: a fact whose words are a fixed localized phrase comes back with its `kind` (and `count`) and no text,
/// and a fact from one of the app's lists (a status entry, a checklist item, a port link) comes back with its `index`.
/// A refused call answers nil, and so does one whose input has a case the Rust enums lack.
nonisolated enum RustSidebarHoverCard {
    // The request, its workspace, machine, options, history and pull requests, and the card, its facts, listings,
    // stats, resource row and since-looked counts are generated from the Rust types (SidebarWire.generated.swift,
    // cmux-tui/bindings/codegen/swift_ffi/sidebar.json). The reply of the rules that answer one field stays here:
    // Rust's `Reply` is untagged, so one struct with every rule's field reads them all.

    /// Every non-card reply's fields; each rule fills its own (`preview` and `message`, `folder`, `tone` and `word`, `row`).
    struct Reply: Decodable {
        var preview: String?; var message: String?; var folder: String?; var tone: Tone?; var word: Word?
        var row: ResourceRow?; var since_looked: SinceLooked?
    }

    static func card(_ request: Request) -> Card? { RustSidebarClient.call("sidebar_hover_card_rules", request, as: Card.self) }
    static func call(_ request: Request) -> Reply? { RustSidebarClient.call("sidebar_hover_card_rules", request, as: Reply.self) }
    /// The `connection` rule (`connection_tone`, `connection_word`) for a machine's status.
    static func connection(_ status: SidebarMachine.Status) -> Reply? {
        wire(status).flatMap { call(.connection(status: $0)) }
    }
    /// The `since_looked` rule: what finished, asked and failed after `looked` (seconds since 1970); nil for nothing.
    static func sinceLooked(_ timeline: [SidebarTimelineEntry], after looked: Double) -> SinceLooked? {
        wire(timeline).flatMap { call(.sinceLooked(timeline: $0, looked: looked))?.since_looked }
    }
    /// Every entry or none: the card's listings index the app's timeline.
    static func wire(_ timeline: [SidebarTimelineEntry]) -> [Entry]? {
        let entries = timeline.compactMap(wire)
        return entries.count == timeline.count ? entries : nil
    }
    static func wire(_ items: [SidebarPullRequestItem]) -> [PrItem]? {
        let wired = items.compactMap(wire)
        return wired.count == items.count ? wired : nil
    }
    static func wire(_ entry: SidebarTimelineEntry) -> Entry? {
        EntryKind(rawValue: entry.kind.rawValue).map {
            Entry(kind: $0, date: entry.date.timeIntervalSince1970, text: entry.text, isNotice: entry.isNotice)
        }
    }
    static func wire(_ item: SidebarPullRequestItem) -> PrItem? {
        PrState(rawValue: item.state.rawValue).map {
            PrItem(state: $0, number: item.number, title: item.title, additions: item.additions, deletions: item.deletions,
                   repository: item.repository)
        }
    }
    /// The machine as the card reads it; its kind's and status's cases are the Rust enums' (`updateAvailable` is `update_available`).
    static func wire(_ machine: SidebarMachine) -> Machine? {
        guard let kind = MachineKind(rawValue: machine.kind.rawValue), let status = wire(machine.status) else { return nil }
        return Machine(kind: kind, name: machine.name, status: status)
    }
    static func wire(_ status: SidebarMachine.Status) -> MachineStatus? {
        MachineStatus(rawValue: status.rawValue.reduce(into: "") { out, c in out += c.isUppercase ? "_" + c.lowercased() : String(c) })
    }
}

extension RustSidebarHoverCard.Tone {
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
