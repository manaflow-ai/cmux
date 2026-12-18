import CmuxMobileDesign
import CmuxMobileModel
import Foundation

/// The line under the open tab's title in a workspace's page bar (led by the workspace's name), like a chat app's channel header
/// ("5 members • 3 tabs"): the few things worth knowing about the workspace at a glance, in one
/// short line that updates as its Mac publishes.
///
/// It is worked out here as plain values (`Facts` in, `Line`s out), so every state is tested without
/// a view. A view shows the first of `lines` that fits its width (`WorkspaceSubtitleText`): each
/// line after the first drops the least important part of the one before, so a narrow bar, a long
/// Mac name or a large text size loses the Mac's name before it loses which agents need you, and the
/// last line (the most important part alone) truncates at its end.
public enum WorkspaceSubtitle {
    /// The three prototypes and the line shown before (`DevSwitch.workspaceSubtitle`).
    public enum Style: String, CaseIterable, Sendable {
        /// A: agents first. What needs you, then what is running, then the Mac and the tab count:
        /// "1 waiting · 2 working · MacBook Pro · 5 tabs". The default.
        case status
        /// B: where it runs. "MacBook Pro · main · 5 tabs", the agents only as a count of waiting ones.
        case place
        /// C: counts, as the channel header does: "5 tabs · 3 agents", the Mac's state only when off.
        case counts
        /// The line before this change: "MacBook Pro · 5 tabs".
        case plain

        public static let `default`: Style = .status

        public init(switchValue: String) {
            self = Style(rawValue: switchValue) ?? .default
        }
    }

    /// What the line can say, read from the workspace and its Mac. The phone's own connection is not
    /// here: the app says that itself, with its retry and its quiet delay (a state the person cannot act on
    /// in this line would be a second, unbounded notice of it).
    public struct Facts: Equatable, Sendable {
        public var tabs: Int
        /// Tabs whose agent waits on the person (a permission, a question, its turn).
        public var waiting: Int
        /// Tabs whose agent is working.
        public var working: Int
        /// Tabs that run an agent, whatever it is doing.
        public var agents: Int
        /// The Mac's name; empty when the account does not list the Mac.
        public var macName: String
        /// False once the account has listed the Mac offline for ``WorkspaceSubtitle/macOfflineDelay``.
        public var macOnline: Bool
        /// The workspace's git branch, if the Mac reports one.
        public var branch: String?

        public init(tabs: Int, waiting: Int = 0, working: Int = 0, agents: Int = 0, macName: String,
                    macOnline: Bool = true, branch: String? = nil) {
            self.tabs = tabs
            self.waiting = waiting
            self.working = working
            self.agents = agents
            self.macName = macName
            self.macOnline = macOnline
            self.branch = branch
        }

        /// Reads the counts from the workspace's tab stubs (kept in memory: no disk read). `macOfflineShown`
        /// is the Mac's offline state past its quiet bound; nil reads the account's listing as it is.
        public init(workspace: Workspace, mac: MacDevice?, macOfflineShown: Bool? = nil) {
            var waiting = 0, working = 0, agents = 0
            for stub in workspace.tabStubs {
                if stub.isAgent { agents += 1 }
                switch stub.agentStatus {
                case .waiting: waiting += 1
                case .working: working += 1
                case nil: break
                }
            }
            let branch = workspace.branch?.trimmingCharacters(in: .whitespacesAndNewlines)
            self.init(tabs: workspace.tabStubs.count, waiting: waiting, working: working, agents: agents,
                      macName: mac?.name ?? "", macOnline: macOfflineShown.map(!) ?? mac?.isOnline ?? true,
                      branch: branch?.isEmpty == false ? branch : nil)
        }
    }

    /// One part of a line. `tone` lets the view tint what needs the person.
    public struct Part: Equatable, Sendable {
        /// `title`: the workspace's name, leading the line under a tab's title in the page's strip.
        public enum Tone: Sendable { case secondary, attention, offline, title }
        public var text: String
        public var tone: Tone

        public init(_ text: String, _ tone: Tone = .secondary) {
            self.text = text
            self.tone = tone
        }
    }

    /// The parts of one line, joined by " · ".
    public struct Line: Equatable, Sendable {
        public var parts: [Part]
        public var text: String { parts.map(\.text).joined(separator: separator) }
        public init(_ parts: [Part]) { self.parts = parts }
    }

    public static let separator = " · "

    /// How long the Mac is listed offline before the line says so: the shared connection-quiet bound
    /// (``QuietStatusGate/threshold``), so a Mac that relinks in a moment changes nothing here. The view
    /// runs it (`WorkspaceSubtitleText`); `Facts.macOnline` is false only once it has passed.
    @MainActor public static var macOfflineDelay: Duration { QuietStatusGate.threshold }

    /// The lines to try, widest first: each drops the least important part of the one before.
    /// Never empty: a workspace with nothing to say still says its tab count.
    ///
    /// `title`, the workspace's name, leads every line and is never dropped: on a tab's page the strip's
    /// chip shows the tab's title, and the line under it names the workspace (Aziz, 2026-12-18: the
    /// workspace's and the open tab's titles shown all the time). The last line is the name alone,
    /// which truncates at its end.
    public static func lines(_ facts: Facts, style: Style, title: String?) -> [Line] {
        let base = lines(facts, style: style)
        guard let title = title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty else { return base }
        let name = Part(title, .title)
        var lines = base.filter { !$0.parts.isEmpty }.map { Line([name] + $0.parts) }
        // A Mac offline keeps a short form before the name alone: a named Mac rarely fits a chip.
        if !facts.macOnline, !facts.macName.isEmpty {
            lines.append(Line([name, Part(String(localized: "Mac offline"), .offline)]))
        }
        return lines + [Line([name])]
    }

    public static func lines(_ facts: Facts, style: Style) -> [Line] {
        // Ordered most important first; the line shows them in `order`'s order.
        let ranked: [(rank: Int, part: Part)]
        switch style {
        case .status:
            ranked = [connection(facts), waiting(facts), working(facts), tabs(facts), mac(facts)]
                .enumerated().compactMap { index, part in part.map { (index, $0) } }
            return shrink(ranked, order: [0, 1, 2, 4, 3])
        case .place:
            ranked = [connection(facts), waiting(facts), mac(facts), branch(facts), tabs(facts)]
                .enumerated().compactMap { index, part in part.map { (index, $0) } }
            return shrink(ranked, order: [0, 1, 2, 3, 4])
        case .counts:
            ranked = [connection(facts), tabs(facts), agents(facts)]
                .enumerated().compactMap { index, part in part.map { (index, $0) } }
            return shrink(ranked, order: [0, 1, 2])
        case .plain:
            let name = facts.macName.isEmpty ? nil : Part(facts.macName)
            return [Line([name, tabs(facts)].compactMap(\.self))]
        }
    }

    /// The text VoiceOver reads: the widest line, whatever the bar shows.
    public static func accessibilityText(_ facts: Facts, style: Style, title: String? = nil) -> String {
        lines(facts, style: style, title: title).first?.text ?? ""
    }

    /// Lines from the full set down to the most important part alone, each in `order`.
    private static func shrink(_ ranked: [(rank: Int, part: Part)], order: [Int]) -> [Line] {
        var kept = ranked
        var lines: [Line] = []
        while !kept.isEmpty {
            let parts = order.compactMap { rank in kept.first { $0.rank == rank }?.part }
            lines.append(Line(parts))
            kept.removeLast()
        }
        return lines.isEmpty ? [Line([])] : lines
    }

    // MARK: Parts

    /// The Mac offline, as the account lists it (named: the person may have more than one).
    static func connection(_ facts: Facts) -> Part? {
        guard !facts.macOnline else { return nil }
        let text = facts.macName.isEmpty
            ? String(localized: "Mac offline")
            : String(localized: "\(facts.macName) offline")
        return Part(text, .offline)
    }

    static func waiting(_ facts: Facts) -> Part? {
        guard facts.waiting > 0 else { return nil }
        return Part(String(localized: "\(facts.waiting) waiting"), .attention)
    }

    static func working(_ facts: Facts) -> Part? {
        guard facts.working > 0 else { return nil }
        return Part(String(localized: "\(facts.working) working"))
    }

    static func tabs(_ facts: Facts) -> Part? {
        switch facts.tabs {
        case 0: Part(String(localized: "No tabs"))
        case 1: Part(String(localized: "1 tab"))
        default: Part(String(localized: "\(facts.tabs) tabs"))
        }
    }

    static func agents(_ facts: Facts) -> Part? {
        switch facts.agents {
        case 0: nil
        case 1: Part(String(localized: "1 agent"))
        default: Part(String(localized: "\(facts.agents) agents"))
        }
    }

    /// The Mac's name while it is online (offline, `connection` names it already).
    static func mac(_ facts: Facts) -> Part? {
        guard facts.macOnline, !facts.macName.isEmpty else { return nil }
        return Part(facts.macName)
    }

    static func branch(_ facts: Facts) -> Part? {
        facts.branch.map { Part($0) }
    }
}
