import Foundation
public import CmuxNextCompat
import CmuxNextDesign
public import Observation

/// The names subagent panes' tabs show. A subagent's pane is a tab on its chat's own acpmux session
/// (``AgentSubagentPanes``), so by session it would be named like the chat. Leo 2026-10-30:
/// "subagents shouldn't be tab-named the exact same as the parent". The page sends the subagent's
/// own name with `chat.subagentPane` (its task, for the Agent tool the call's description); the app
/// gives it to the tab it opens (``name(_:of:title:)``, then ``bind(_:of:toTab:)``), the page keeps it
/// in step with the subagent the pane shows (`chat.subagentShown`, ``show(_:inTab:)``), and the tab
/// title rule reads it (``title(ofTab:)``) after any name the person gave the tab.
@MainActor @Observable
public final class SubagentTabTitles {
    public static let shared = SubagentTabTitles(rows: WorkspaceRowChanges())
    /// Where a tab whose name changed is named (``WorkspaceRowChanges``): the app sets its own, once.
    @ObservationIgnored public var rows: WorkspaceRowChanges

    /// Each subagent's name as its page sent it, by session and subagent id.
    @ObservationIgnored private var names: [String: String] = [:]
    @ObservationIgnored private var tones: [String: Int] = [:]
    @ObservationIgnored private var marks: [String: String] = [:]
    // Keyed by tab, observed one tab at a time (`ObservedMap`): every agent chat tab's title and every sidebar chat
    // row reads its own tab's entry, so a subagent pane's page sending `chat.subagentShown` re-runs that tab's
    // readers only, and a write of the same value none. As plain dictionaries each such write woke every chat
    // tab and sidebar row (Leo's NIGHTLY 2026-11-21, 214 agent chats: handbook row-mapping-reads-a-session-wide-value).
    // Sparse: every tab's title reads these and few tabs are subagent panes, so a tab with no entry observes the
    // key set rather than making a slot and an observation entry of its own (NIGHTLY a4a8e83: 152 ms in addAccess).
    /// The name of each subagent pane's tab, by tab id.
    @ObservationIgnored private let tabs = ObservedMap<String, String>(sparse: true)
    @ObservationIgnored private let tabTones = ObservedMap<String, Int>(sparse: true)
    /// The harness whose mark each subagent pane's tab draws, when its row draws one (by tab id).
    @ObservationIgnored private let tabMarks = ObservedMap<String, String>(sparse: true)
    /// The state of the subagent each subagent pane's tab shows, by tab id (``showFacts(_:inTab:)``).
    @ObservationIgnored private let tabFacts = ObservedMap<String, SubagentTabFacts>(sparse: true)

    /// `rows`: where a tab whose name changed is named.
    public init(rows: WorkspaceRowChanges) { self.rows = rows }

    #if DEBUG
    /// Names that are reported to nobody (tests).
    public convenience init() { self.init(rows: WorkspaceRowChanges()) }
    #endif

    /// What a subagent pane's tab shows: its name, its identity ink, the harness mark and its subagent's state.
    private nonisolated struct Entry: Equatable {
        var title: String?, tone: Int?, mark: String?, facts: SubagentTabFacts?
    }

    /// The one place a tab's entries are written: `change` edits what tab `tab` shows, each part that is another
    /// one is stored (its own readers alone are told), and the tab is named when its name is another one. A sidebar
    /// row reads only the name (the tab title rule's ``title(ofTab:)``); the ink, the mark and the state are the
    /// tab strip's, which observes them. The same entries again write and name nothing.
    private func write(_ tab: String, _ change: (inout Entry) -> Void) {
        let before = Entry(title: tabs[tab], tone: tabTones[tab], mark: tabMarks[tab], facts: tabFacts[tab])
        var entry = before
        change(&entry)
        guard entry != before else { return }
        (tabs[tab], tabTones[tab], tabMarks[tab], tabFacts[tab]) = (entry.title, entry.tone, entry.mark, entry.facts)
        if entry.title != before.title { rows.changed(tab: tab) }
    }

    /// The longest name a tab keeps.
    public static let limit = 200

    /// Records subagent `agent` of session `session` as named `title` (trimmed, at most ``limit``
    /// characters; an empty one records nothing).
    public func name(_ agent: String, of session: String, title: String?, tone: Int? = nil, mark: String? = nil) {
        tones[Self.key(session, agent)] = AgentIdentityTone.valid(tone)
        marks[Self.key(session, agent)] = mark
        let trimmed = (title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        names[Self.key(session, agent)] = String(trimmed.prefix(Self.limit))
    }

    /// Gives tab `tab`, a new pane on subagent `agent` of `session`, that subagent's name, when one
    /// was recorded. `isOpen` drops the names of tabs that closed.
    public func bind(_ agent: String, of session: String, toTab tab: String, isOpen: (String) -> Bool = { _ in true }) {
        // The entries of closed tabs go as any entry does, then their slots.
        for closed in Set(tabs.keys + tabTones.keys + tabFacts.keys + tabMarks.keys) where !isOpen(closed) { write(closed) { $0 = Entry() } }
        tabs.compact(keeping: isOpen)
        tabTones.compact(keeping: isOpen)
        tabFacts.compact(keeping: isOpen)
        tabMarks.compact(keeping: isOpen)
        let key = Self.key(session, agent)
        write(tab) { ($0.title, $0.tone, $0.mark) = (names[key], tones[key], marks[key]) }
    }

    /// Tab `tab` now shows a subagent named `title`, or (nil or blank) its chat again: a subagent pane
    /// shows the chat's other subagents in place, and its "Subagent of" pill goes back to the chat.
    /// Review of #28497 at 995299ff: the name bound at open stayed on the tab through those.
    /// While a shown subagent's name is loading, `keepingTitle` updates only the identity ink.
    public func show(_ title: String?, inTab tab: String, tone: Int? = nil, keepingTitle: Bool = false, mark: String? = nil) {
        write(tab) {
            if !keepingTitle {
                let trimmed = (title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                $0.title = trimmed.isEmpty ? nil : String(trimmed.prefix(Self.limit))
            }
            ($0.tone, $0.mark) = (AgentIdentityTone.valid(tone), mark)
        }
    }

    /// Tab `tab` now shows a subagent in state `facts`, or (nil) its chat again. Leo, 2026-11-07, on a
    /// finished subagent's tab that read "Working · 4m" like its chat: "is this your sub-agent, or is
    /// this literally just a duplicate of you?"
    public func showFacts(_ facts: SubagentTabFacts?, inTab tab: String) {
        write(tab) { $0.facts = facts }
    }

    /// The state of the subagent tab `tab` shows, nil for any other tab and while it shows its chat.
    public func facts(ofTab tab: String) -> SubagentTabFacts? { tabFacts[tab] }

    /// The name tab `tab` shows as a subagent's pane, nil for any other tab.
    public func title(ofTab tab: String) -> String? {
        tabs[tab]
    }

    /// The shared identity ink for this pane, nil for its parent or a non-agent panel.
    public func tone(ofTab tab: String) -> Int? { tabTones[tab] }

    /// The icon a subagent pane's tab draws, nil for any other tab: the mark its row in the chat
    /// draws, never its chat's. That is the subagent mark (`task.ai`, the web's `SUBAGENT_FALLBACK`)
    /// in its tone, or the harness mark the row draws for a subagent of another family (`mark`).
    /// Leo, 2026-11-12, on a subagent tab with its chat's Claude mark beside a row's sparkle: "ICON
    /// ISN'T THE SAME".
    public func icon(ofTab tab: String) -> SubagentTabIcon? {
        guard tabTones[tab] != nil else { return nil }
        return tabMarks[tab].map(SubagentTabIcon.harness) ?? .subagent
    }

    /// A page's `mark` param: a harness id, nil when absent, blank or not a plain id.
    nonisolated static func mark(_ value: Any?) -> String? {
        guard let id = value as? String, !id.isEmpty, id.count <= 64,
              id.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" || $0 == ".") }) else { return nil }
        return id
    }

    private static func key(_ session: String, _ agent: String) -> String { "\(session)\u{1F}\(agent)" }
}

/// The icon a subagent pane's tab draws (``SubagentTabTitles/icon(ofTab:)``).
public enum SubagentTabIcon: Equatable, Sendable {
    /// The subagent mark (`task.ai`) in the subagent's tone, as its row draws it.
    case subagent
    /// The mark of the harness its row draws (a subagent of another family).
    case harness(String)

    /// The harness whose mark it draws, nil for the subagent mark.
    public var harness: String? {
        if case .harness(let id) = self { return id }
        return nil
    }
}
