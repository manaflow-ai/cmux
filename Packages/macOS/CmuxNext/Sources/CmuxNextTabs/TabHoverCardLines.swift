import CmuxNextDesign
import CmuxNextIcons
import CmuxNextResources
import Foundation

/// What a tab's hover card says, row by row (Leo 2026-10-14: like a browser's tab preview,
/// with its memory): the title; where the tab is (a page's host, a folder and branch); what
/// it is doing, for how long, and the agent's model; the program's own status words; and its
/// memory, or that the page is hibernated and what it was using. Each row but the title is
/// optional, so a quiet tab's card stays two or three lines. Pure.
struct TabHoverCardLines: Equatable {
    var title: String
    /// The one line of what matters now (CMUX-2256), the first that applies: the page is not responding, it plays
    /// sound. An agent at work or waiting on the person is the status row's.
    var now: String?
    /// The card's one button: only for something a click on the tab would not do.
    var action: TabHoverAction?
    var place: String?
    var status: String?
    /// An agent chat's latest words (`TabHoverFacts.latest`), up to `latestLines` lines.
    var latest: String?
    var detail: String?
    var memory: String?

    /// CPU of at least half a core is worth naming next to the memory; less is noise.
    static let notableCPU = 0.5

    /// `report` is the tab's latest sample, or for a hibernated page the last one before it
    /// hibernated.
    static func make(_ item: TabItem, report: ResourceReport?, now: Date, selected: Bool = false) -> Self {
        let facts = item.hover
        // A folder the title already names (a shell at `~` titled `~`) is said once.
        let folder = item.subtitle == item.title ? nil : item.subtitle
        let where_ = facts.kind == .browser ? item.subtitle.flatMap(host) : [folder, facts.branch].compactMap(\.self).nilIfEmpty
        let badges = [item.profileBadge.map { Strings.browserProfile($0.name) }, item.machineBadgeHelp ?? machineName(item),
                      item.themeBadge.map { Strings.axTheme($0.name) }, where_]
        let status = status(facts, now: now) ?? exitStatus(item) ?? output(facts, now: now)
        return TabHoverCardLines(
            title: title(item),
            now: facts.unresponsive ? Strings.hoverNotResponding : facts.answering ? Strings.hoverAnswering
                : status == nil && item.audio == .playing ? Strings.hoverPlaying : nil,
            action: action(item, report: report, selected: selected),
            place: badges.compactMap(\.self).nilIfEmpty,
            status: status,
            latest: facts.latest.flatMap(oneLine),
            detail: item.statusDetail.flatMap { $0.isEmpty ? nil : $0 },
            memory: memory(item, report: report)
        )
    }

    /// The tab's title; a blank page's address is no title (Leo 2026-10-19: "about:blank").
    /// "on <machine>" for a tab whose badge is the computer glyph, which shows no name of its own.
    static func machineName(_ item: TabItem) -> String? {
        guard item.machineBadgeIcon == .machineRemote, let badge = item.machineBadge else { return nil }
        return Strings.axOnMachine(badge)
    }

    static func title(_ item: TabItem) -> String {
        if item.title.isEmpty || (item.hover.kind == .browser && isBlank(item.title)) { return Strings.untitled }
        if let former = item.hover.formerName, !former.isEmpty, former != item.title { return Strings.formerlyKnownAs(item.title, former: former) }
        return item.title
    }

    /// An `about:` address (`about:blank`), which names no page.
    static func isBlank(_ address: String) -> Bool { address.lowercased().hasPrefix("about:") }

    /// The color of what the tab is doing (its status row's dot), nil when it reports nothing.
    static func tone(_ item: TabItem) -> HoverCardTone? {
        switch item.hover.activity {
        case .working?, .running?: return .working
        case .needsInput?: return .attention
        case .failed?: return .danger
        case .idle?: return .secondary
        case .done?: return .success
        case nil: break
        }
        switch item.status {
        case .failure: return .danger
        case .success: return .success
        case .needsInput: return .attention
        case .none: return item.hover.lastOutput == nil ? nil : .secondary
        }
    }

    /// The card's rows below the title, in order.
    var rows: [String] { [now, place, status, latest, detail, memory].compactMap(\.self) }

    /// A page this heavy offers Sleep on its card (Hibernate Tab).
    static let heavyBytes: UInt64 = 1 << 30

    /// Reload for a page not responding; Sleep for a page in the background that uses `heavyBytes` or more; else nil.
    /// Never for the selected tab's Sleep: a shown page does not hibernate.
    static func action(_ item: TabItem, report: ResourceReport?, selected: Bool) -> TabHoverAction? {
        guard item.hover.kind == .browser else { return nil }
        if item.hover.unresponsive { return .reload }
        guard !selected, !item.isDormant, let tab = report?.tabs.first(where: { $0.id == item.id.rawValue }), measured(tab),
              tab.usage.memoryBytes >= heavyBytes else { return nil }
        return .sleep
    }

    /// How many lines the latest words wrap to before they truncate.
    static let latestLines = 2

    /// `text` on one line (its runs of whitespace and line breaks as single spaces) and cut to `maxLatest`
    /// characters, nil when nothing is left. A long prompt is a few lines on the card, never a page of text.
    static func oneLine(_ text: String) -> String? {
        let words = text.split(whereSeparator: \.isWhitespace)
        guard !words.isEmpty else { return nil }
        let line = words.joined(separator: " ")
        return line.count <= maxLatest ? line : String(line.prefix(maxLatest - 1)) + "…"
    }

    /// The most of a chat's latest words the card keeps (two lines at the card's widest hold far fewer).
    static let maxLatest = 240

    /// "Working · 3m · Opus 5.5", "Running · 12s" (the command is the title already); nil for
    /// a tab doing nothing it reports.
    static func status(_ facts: TabHoverFacts, now: Date) -> String? {
        let word: String? = switch facts.activity {
        case .working: Strings.hoverWorking
        case .needsInput: Strings.axNeedsInput
        case .idle: Strings.hoverIdle
        case .failed: Strings.axFailure
        case .running: Strings.axBusy
        case .done: Strings.axSuccess
        case nil: nil
        }
        let duration: String? = word == nil ? nil : facts.since.map { Self.elapsed(since: $0, now: now) }
        return [word, duration, facts.model].compactMap(\.self).nilIfEmpty
    }

    /// Output this recent reads as "Output · 12s"; older, the shell reads as "Idle · 5m".
    static let recentOutput: TimeInterval = 60

    /// A plain shell at its prompt (Leo 2026-10-21): "Output · 12s" when it printed under
    /// `recentOutput` ago, "Idle · 5m" after; nil without a prompt and last output.
    static func output(_ facts: TabHoverFacts, now: Date) -> String? {
        guard let at = facts.lastOutput else { return nil }
        let word = now.timeIntervalSince(at) < recentOutput ? Strings.hoverOutput : Strings.hoverIdle
        return [word, elapsed(since: at, now: now)].nilIfEmpty
    }

    /// A terminal whose last command ended: "Done" or "Failed" (its exit status), nil otherwise.
    static func exitStatus(_ item: TabItem) -> String? {
        guard item.hover.kind == .terminal else { return nil }
        switch item.status {
        case .success: return Strings.axSuccess
        case .failure: return Strings.axFailure
        case .none, .needsInput: return nil
        }
    }

    /// "Memory 106 MB" (with the CPU when notable); for a hibernated page "Hibernated", with
    /// what it was using when a measured sample from before is known; a dash until the first
    /// sample, and for a tab whose numbers cannot be had (a remote chat, a page still loading or
    /// whose renderer was not matched or is shared with another tab, a terminal its daemon did not
    /// report). nil only for a kind of tab that has no memory row (`TabHoverFacts.Kind.other`).
    ///
    /// Whether the row shows depends on the tab, never on a sample (user 2026-11-20, a recording of a
    /// sweep across loading pages: "Memory –" showed for about 80 ms on each tab, then the first sample
    /// measured nothing and the row went, so the card changed height on nearly every tab).
    static func memory(_ item: TabItem, report: ResourceReport?) -> String? {
        let tab = report?.tabs.first { $0.id == item.id.rawValue }
        if item.isDormant {
            guard let tab, measured(tab), tab.usage.memoryBytes > 0 else { return Strings.hoverHibernated }
            return Strings.hoverHibernatedWasUsing(ResourceFormat.memory(tab.usage.memoryBytes))
        }
        guard item.hover.kind != .other else { return nil }
        // Nothing measured: the dash stays, never "Zero KB" or the app-side terminal estimate alone.
        guard let tab, measured(tab), tab.usage.memoryBytes > 0 else { return Strings.hoverMemory("–") }
        let memory = ResourceFormat.memory(tab.usage.memoryBytes)
        if let cpu = tab.usage.cpu, cpu >= notableCPU { return Strings.hoverMemoryCPU(memory, ResourceFormat.cpu(cpu)) }
        return Strings.hoverMemory(memory)
    }

    /// Whether a sample measured the tab's own processes (not only an app-side estimate). A measured
    /// tab with zero bytes (a remote daemon that could not read its tree) still reads as the dash.
    static func measured(_ tab: TabResourceReport) -> Bool { tab.available && tab.processCount > 0 }

    /// A page address's host ("cmux.com"); a local file's path from home ("~/Docs/a.html");
    /// the text itself otherwise.
    static func host(_ address: String) -> String? {
        if isBlank(address) { return nil }
        if let url = URL(string: address), url.isFileURL {
            return (url.path(percentEncoded: false) as NSString).abbreviatingWithTildeInPath
        }
        guard let host = URL(string: address)?.host(), !host.isEmpty else { return address }
        return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }

    private static let elapsedFormatter: DateComponentsFormatter = {
        let formatter = DateComponentsFormatter()
        formatter.unitsStyle = .abbreviated
        formatter.maximumUnitCount = 1
        formatter.allowedUnits = [.day, .hour, .minute, .second]
        return formatter
    }()

    /// "12s", "3m", "2h"; at least a second, also for a start ahead of this clock.
    static func elapsed(since date: Date, now: Date) -> String {
        elapsedFormatter.string(from: max(1, now.timeIntervalSince(date).rounded(.down))) ?? ""
    }
}

/// The hover card's one button (CMUX-2256) and the catalog action it runs on the tab (`TabStripIntent.runTabAction`).
enum TabHoverAction: Equatable {
    case reload, sleep

    var actionID: String { self == .reload ? "reloadTab" : "hibernateTab" }
    var title: String { self == .reload ? Strings.hoverReload : Strings.hoverSleep }
}

private extension Array where Element == String {
    /// The parts joined with " · ", nil when there are none.
    var nilIfEmpty: String? {
        let parts = filter { !$0.isEmpty }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}
