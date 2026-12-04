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
    // Each subagent pane's tab has its own observed cell, so a page sending `chat.subagentShown` re-runs that tab's
    // readers only, and a write of the same value none. As plain dictionaries each such write woke every chat tab and
    // sidebar row (Leo's NIGHTLY 2026-11-21, 214 agent chats: handbook row-mapping-reads-a-session-wide-value).
    // Every tab's title reads here and few tabs are subagent panes, so a tab with no cell makes none on a read: it
    // observes one of ``arrivalBuckets`` (by its id's hash), told when a tab of that bucket gets its cell. A shared key
    // counter (a sparse `ObservedMap`) woke every untitled tab's title when any subagent pane got its first name, and
    // read a generic class's key path on every title (NIGHTLY a4a8e83: 152 ms in addAccess; 2026-12-03: 0.7% of a
    // live session's main thread in `title(ofTab:)`, mostly key path instantiation).
    @ObservationIgnored private var cells: [String: SubagentTabCell] = [:]
    @ObservationIgnored private let arrivalBuckets: [SubagentTabArrivals]

    public init() {
        arrivalBuckets = (0..<Self.bucketCount).map { _ in SubagentTabArrivals() }
    }

    /// How many arrival buckets the tabs without a cell are spread over: a tab's first value wakes about this
    /// share of them.
    static let bucketCount = 64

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
        compact(keeping: isOpen)
        let key = Self.key(session, agent)
        let title = names[key], tone = tones[key], mark = marks[key]
        guard let cell = writableCell(tab, adding: title != nil || tone != nil || mark != nil) else { return }
        if cell.title != title { cell.title = title }
        if cell.tone != tone { cell.tone = tone }
        if cell.mark != mark { cell.mark = mark }
    }

    /// Tab `tab` now shows a subagent named `title`, or (nil or blank) its chat again: a subagent pane
    /// shows the chat's other subagents in place, and its "Subagent of" pill goes back to the chat.
    /// Review of #28497 at 995299ff: the name bound at open stayed on the tab through those.
    /// While a shown subagent's name is loading, `keepingTitle` updates only the identity ink.
    public func show(_ title: String?, inTab tab: String, tone: Int? = nil, keepingTitle: Bool = false, mark: String? = nil) {
        let trimmed = (title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let named: String? = trimmed.isEmpty ? nil : String(trimmed.prefix(Self.limit))
        let tone = AgentIdentityTone.valid(tone)
        guard let cell = writableCell(tab, adding: (!keepingTitle && named != nil) || tone != nil || mark != nil) else { return }
        if !keepingTitle, cell.title != named { cell.title = named }
        if cell.tone != tone { cell.tone = tone }
        if cell.mark != mark { cell.mark = mark }
    }

    /// Tab `tab` now shows a subagent in state `facts`, or (nil) its chat again. Leo, 2026-11-07, on a
    /// finished subagent's tab that read "Working · 4m" like its chat: "is this your sub-agent, or is
    /// this literally just a duplicate of you?"
    public func showFacts(_ facts: SubagentTabFacts?, inTab tab: String) {
        guard let cell = writableCell(tab, adding: facts != nil), cell.facts != facts else { return }
        cell.facts = facts
    }

    /// The state of the subagent tab `tab` shows, nil for any other tab and while it shows its chat.
    public func facts(ofTab tab: String) -> SubagentTabFacts? { readCell(tab)?.facts }

    /// The name tab `tab` shows as a subagent's pane, nil for any other tab.
    public func title(ofTab tab: String) -> String? {
        readCell(tab)?.title
    }

    /// The shared identity ink for this pane, nil for its parent or a non-agent panel.
    public func tone(ofTab tab: String) -> Int? { readCell(tab)?.tone }

    /// The icon a subagent pane's tab draws, nil for any other tab: the mark its row in the chat
    /// draws, never its chat's. That is the subagent mark (`task.ai`, the web's `SUBAGENT_FALLBACK`)
    /// in its tone, or the harness mark the row draws for a subagent of another family (`mark`).
    /// Leo, 2026-11-12, on a subagent tab with its chat's Claude mark beside a row's sparkle: "ICON
    /// ISN'T THE SAME".
    public func icon(ofTab tab: String) -> SubagentTabIcon? {
        guard let cell = readCell(tab), cell.tone != nil else { return nil }
        return cell.mark.map(SubagentTabIcon.harness) ?? .subagent
    }

    /// `tab`'s cell for a reader, observing it; for a tab with none, nil, observing the tab's arrival bucket.
    private func readCell(_ tab: String) -> SubagentTabCell? {
        if let cell = cells[tab] { return cell }
        _ = bucket(of: tab).revision
        return nil
    }

    /// `tab`'s cell for a write: its own, or when `adding` (a value arrives) a new one, which tells the readers that
    /// found none (its bucket's); nil when the tab has none and nothing arrives (a removal makes no cell).
    private func writableCell(_ tab: String, adding: Bool) -> SubagentTabCell? {
        if let cell = cells[tab] { return cell }
        guard adding else { return nil }
        let cell = SubagentTabCell()
        cells[tab] = cell
        bucket(of: tab).revision &+= 1
        return cell
    }

    private func bucket(of tab: String) -> SubagentTabArrivals {
        arrivalBuckets[Int(UInt(bitPattern: tab.hashValue) % UInt(arrivalBuckets.count))]
    }

    /// Drops the cells of tabs that closed (`keep` false). A cell's values go first, so a reader still on it hears it.
    private func compact(keeping keep: (String) -> Bool) {
        for (tab, cell) in cells where !keep(tab) {
            if cell.title != nil { cell.title = nil }
            if cell.tone != nil { cell.tone = nil }
            if cell.mark != nil { cell.mark = nil }
            if cell.facts != nil { cell.facts = nil }
            cells[tab] = nil
        }
    }

    /// A page's `mark` param: a harness id, nil when absent, blank or not a plain id.
    nonisolated static func mark(_ value: Any?) -> String? {
        guard let id = value as? String, !id.isEmpty, id.count <= 64,
              id.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" || $0 == ".") }) else { return nil }
        return id
    }

    private static func key(_ session: String, _ agent: String) -> String { "\(session)\u{1F}\(agent)" }
}

/// One subagent pane's tab in ``SubagentTabTitles``: what its title, ink, mark and state read, observed per tab.
@MainActor @Observable
final class SubagentTabCell {
    var title: String?
    var tone: Int?
    var mark: String?
    var facts: SubagentTabFacts?
}

/// Told when a tab of its bucket gets its first ``SubagentTabCell`` (``SubagentTabTitles``).
@MainActor @Observable
final class SubagentTabArrivals {
    var revision: UInt64 = 0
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
