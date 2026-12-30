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
    static func make(_ item: TabItem, report: ResourceReport?, now: Date) -> Self {
        let facts = item.hover
        // A folder the title already names (a shell at `~` titled `~`) is said once.
        let folder = item.subtitle == item.title ? nil : item.subtitle
        let where_ = facts.kind == .browser ? item.subtitle.flatMap(host) : [folder, facts.branch].compactMap(\.self).nilIfEmpty
        let badges = [item.profileBadge.map { Strings.browserProfile($0.name) }, item.machineBadgeHelp ?? machineName(item),
                      item.themeBadge.map { Strings.axTheme($0.name) }, where_]
        return TabHoverCardLines(
            title: title(item),
            place: badges.compactMap(\.self).nilIfEmpty,
            status: status(facts, now: now) ?? exitStatus(item) ?? output(facts, now: now),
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
    static func isBlank(_ address: String) -> Bool {
        let utf8 = address.utf8
        guard utf8.count >= 6 else { return false }
        var i = utf8.startIndex
        let expected: (UInt8, UInt8, UInt8, UInt8, UInt8, UInt8) = (0x61, 0x62, 0x6F, 0x75, 0x74, 0x3A) // "about:"
        let b0 = utf8[i]; if b0 >= 0x80 { return address.lowercased().hasPrefix("about:") }
        let l0 = (b0 >= 0x41 && b0 <= 0x5A) ? (b0 | 0x20) : b0; guard l0 == expected.0 else { return false }
        utf8.formIndex(after: &i)
        let b1 = utf8[i]; if b1 >= 0x80 { return address.lowercased().hasPrefix("about:") }
        let l1 = (b1 >= 0x41 && b1 <= 0x5A) ? (b1 | 0x20) : b1; guard l1 == expected.1 else { return false }
        utf8.formIndex(after: &i)
        let b2 = utf8[i]; if b2 >= 0x80 { return address.lowercased().hasPrefix("about:") }
        let l2 = (b2 >= 0x41 && b2 <= 0x5A) ? (b2 | 0x20) : b2; guard l2 == expected.2 else { return false }
        utf8.formIndex(after: &i)
        let b3 = utf8[i]; if b3 >= 0x80 { return address.lowercased().hasPrefix("about:") }
        let l3 = (b3 >= 0x41 && b3 <= 0x5A) ? (b3 | 0x20) : b3; guard l3 == expected.3 else { return false }
        utf8.formIndex(after: &i)
        let b4 = utf8[i]; if b4 >= 0x80 { return address.lowercased().hasPrefix("about:") }
        let l4 = (b4 >= 0x41 && b4 <= 0x5A) ? (b4 | 0x20) : b4; guard l4 == expected.4 else { return false }
        utf8.formIndex(after: &i)
        let b5 = utf8[i]; if b5 >= 0x80 { return address.lowercased().hasPrefix("about:") }
        return b5 == expected.5
    }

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
    var rows: [String] { [place, status, latest, detail, memory].compactMap(\.self) }

    /// How many lines the latest words wrap to before they truncate.
    static let latestLines = 2

    /// `text` on one line (its runs of whitespace and line breaks as single spaces) and cut to `maxLatest`
    /// characters, nil when nothing is left. A long prompt is a few lines on the card, never a page of text.
    static func oneLine(_ text: String) -> String? {
        var out = ""
        out.reserveCapacity(min(text.utf8.count, maxLatest + 8))
        var count = 0
        var hasWords = false
        var pendingSpace = false
        for ch in text {
            if ch.isWhitespace {
                if hasWords { pendingSpace = true }
                continue
            }
            if pendingSpace {
                if count == maxLatest {
                    return String(out.prefix(maxLatest - 1)) + "…"
                }
                out.append(" ")
                count += 1
                pendingSpace = false
            }
            if count == maxLatest {
                return String(out.prefix(maxLatest - 1)) + "…"
            }
            out.append(ch)
            count += 1
            hasWords = true
        }
        return hasWords ? out : nil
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
        guard let url = URL(string: address) else { return address }
        if url.isFileURL {
            return (url.path(percentEncoded: false) as NSString).abbreviatingWithTildeInPath
        }
        guard let host = url.host(), !host.isEmpty else { return address }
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

private extension Array where Element == String {
    /// The parts joined with " · ", nil when there are none.
    var nilIfEmpty: String? {
        let parts = filter { !$0.isEmpty }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}
