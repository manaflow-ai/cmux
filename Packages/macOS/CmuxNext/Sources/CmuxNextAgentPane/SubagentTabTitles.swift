import Foundation
import CmuxNextCompat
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
    public static let shared = SubagentTabTitles()

    /// Each subagent's name as its page sent it, by session and subagent id.
    @ObservationIgnored private var names: [String: String] = [:]
    @ObservationIgnored private var tones: [String: Int] = [:]
    @ObservationIgnored private var marks: [String: String] = [:]
    @ObservationIgnored private var metadataOrder: [String] = []
    @ObservationIgnored private var metadataHead = 0
    /// Maps each currently bound tab id to its `(session, agent)` metadata key so live tabs never lose their tone.
    @ObservationIgnored private var tabKeys: [String: String] = [:]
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

    public init() {}

    /// The longest name a tab keeps.
    public static let limit = 200
    /// Maximum remembered `(session, agent)` metadata entries before oldest entries evict.
    public static let maxMetadataEntries = 2048

    /// Records subagent `agent` of session `session` as named `title` (trimmed, at most ``limit``
    /// characters; an empty one records nothing).
    public func name(_ agent: String, of session: String, title: String?, tone: Int? = nil, mark: String? = nil) {
        let key = Self.key(session, agent)
        let isNew = names[key] == nil && tones[key] == nil && marks[key] == nil
        tones[key] = AgentIdentityTone.valid(tone)
        marks[key] = mark
        let trimmed = (title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { names[key] = String(trimmed.prefix(Self.limit)) }
        if isNew, names[key] != nil || tones[key] != nil || marks[key] != nil {
            metadataOrder.append(key)
            evictMetadataIfNeeded()
        }
    }

    private func evictMetadataIfNeeded() {
        let count = metadataOrder.count - metadataHead
        guard count > Self.maxMetadataEntries else { return }
        let live = Set(tabKeys.values)
        var scanned = 0
        while metadataOrder.count - metadataHead > Self.maxMetadataEntries, scanned < count {
            let old = metadataOrder[metadataHead]
            metadataHead += 1
            scanned += 1
            if live.contains(old) {
                metadataOrder.append(old)
                continue
            }
            names[old] = nil
            tones[old] = nil
            marks[old] = nil
        }
        if metadataHead >= 512, metadataHead * 2 >= metadataOrder.count {
            metadataOrder.removeFirst(metadataHead)
            metadataHead = 0
        }
    }

    /// Gives tab `tab`, a new pane on subagent `agent` of `session`, that subagent's name, when one
    /// was recorded. `isOpen` drops the names of tabs that closed.
    public func bind(_ agent: String, of session: String, toTab tab: String, isOpen: (String) -> Bool = { _ in true }) {
        compact(keeping: isOpen)
        let key = Self.key(session, agent)
        tabKeys[tab] = key
        tabs[tab] = names[key]
        tabTones[tab] = tones[key]
        tabMarks[tab] = marks[key]
    }

    /// Drops bound entries for closed tabs without overwriting live tab state.
    public func compact(keeping isOpen: (String) -> Bool) {
        tabs.compact(keeping: isOpen)
        tabTones.compact(keeping: isOpen)
        tabFacts.compact(keeping: isOpen)
        tabMarks.compact(keeping: isOpen)
        tabKeys = tabKeys.filter { isOpen($0.key) }
    }

    /// Binds a subagent reveal (`subagent:<id>`) on a provisional tab before `store.intend`, so frame 0
    /// shows the subagent's title, tone, and icon rather than its parent chat's.
    public func bind(reveal: String?, of session: String?, toTab tab: String) {
        guard let session, let subagent = AgentPaneShownSubagent(reveal: reveal, session: session)?.subagent else { return }
        bind(subagent, of: session, toTab: tab)
    }

    /// Binds `agent` to `tab` only when `tab` holds no title or tone yet (avoiding clobbering live
    /// `chat.subagentShown` updates), always compacting closed tabs.
    public func bindIfUnbound(_ agent: String, of session: String, toTab tab: String, isOpen: (String) -> Bool = { _ in true }) {
        if tabs[tab] == nil, tabTones[tab] == nil {
            bind(agent, of: session, toTab: tab, isOpen: isOpen)
        } else {
            compact(keeping: isOpen)
        }
    }

    /// Moves a provisional tab's bound title, tone, mark, and facts to the daemon tab that replaced it
    /// (`AgentTabStore.rekey`), preserving any live state already reported on `real`.
    public func rekey(_ key: String, to real: String) {
        guard key != real else { return }
        if let title = tabs[key] {
            tabs[key] = nil
            if tabs[real] == nil { tabs[real] = title }
        }
        if let tone = tabTones[key] {
            tabTones[key] = nil
            if tabTones[real] == nil { tabTones[real] = tone }
        }
        if let mark = tabMarks[key] {
            tabMarks[key] = nil
            if tabMarks[real] == nil { tabMarks[real] = mark }
        }
        if let facts = tabFacts[key] {
            tabFacts[key] = nil
            if tabFacts[real] == nil { tabFacts[real] = facts }
        }
        if let meta = tabKeys.removeValue(forKey: key), tabKeys[real] == nil { tabKeys[real] = meta }
    }

    /// Drops any bound state for tab `tab` (a closed tab or a refused provisional tab).
    public func clear(_ tab: String) {
        tabs[tab] = nil
        tabTones[tab] = nil
        tabMarks[tab] = nil
        tabFacts[tab] = nil
        tabKeys[tab] = nil
    }

    /// The parent-assigned tone recorded for subagent `agent` of session `session`, if any.
    public func tone(of agent: String, of session: String) -> Int? {
        tones[Self.key(session, agent)]
    }

    /// Tab `tab` now shows a subagent named `title`, or (nil or blank) its chat again: a subagent pane
    /// shows the chat's other subagents in place, and its "Subagent of" pill goes back to the chat.
    /// Review of #28497 at 995299ff: the name bound at open stayed on the tab through those.
    /// While a shown subagent's name is loading, `keepingTitle` updates only the identity ink.
    public func show(_ title: String?, inTab tab: String, tone: Int? = nil, keepingTitle: Bool = false, mark: String? = nil,
                     shown: (session: String, agent: String)? = nil) {
        if let shown {
            tabKeys[tab] = Self.key(shown.session, shown.agent)
        } else if !keepingTitle, (title ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            tabKeys[tab] = nil
        }
        if !keepingTitle {
            let trimmed = (title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            tabs[tab] = trimmed.isEmpty ? nil : String(trimmed.prefix(Self.limit))
        }
        tabTones[tab] = AgentIdentityTone.valid(tone)
        tabMarks[tab] = mark
    }

    /// Tab `tab` now shows a subagent in state `facts`, or (nil) its chat again. Leo, 2026-11-07, on a
    /// finished subagent's tab that read "Working · 4m" like its chat: "is this your sub-agent, or is
    /// this literally just a duplicate of you?"
    public func showFacts(_ facts: SubagentTabFacts?, inTab tab: String) {
        tabFacts[tab] = facts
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
