import CmuxNextSettings
import Foundation

/// The dev build cards of every agent page (webviews `conversation/DevBuildCard.tsx`): an agent's
/// `## [▶ Open dev build](http://127.0.0.1:17320/<tag>)` line drawn as Home's glass card, with its live percent
/// (Lawrence, 2026-12-06). Plumbing only: each page names the builds its cards show (`devBuild.watch {tags}`, answered
/// with their state now); the App's feed watches them through the dev build opener (``onWatch``, MessagesLabHome
/// `HomeDevBuildFeed`, one event stream per build, no polling) and sets ``builds``; each change goes to the pages that
/// show that build (`devBuilds`, `{tag: state | null}`), held per pane to one per turn and while nobody sees it
/// (``AgentPaneShownPushes``). A click is the link's own: the App opens the build (CmuxAppLinks).
///
/// App-wide like the opener, so ``AgentPaneAttentionTabs`` holds the one hub and adds each page at its handshake.
@MainActor
public final class AgentPaneDevBuilds {
    /// ``AgentPaneAttentionTabs`` holds the App's one hub; a test may use its own.
    public init() {}

    /// Most tags one page names (its newest cards), and most builds the App watches at once (the newest pages' first).
    nonisolated static let maximumTags = 16
    nonisolated static let maximumWatched = 8

    /// The builds to watch now, newest first (the App's feed); called when that list changes.
    public var onWatch: (([String]) -> Void)?
    /// What each watched build's card shows, by tag. Set by the App's feed.
    public var builds: [String: Build] = [:] {
        didSet {
            guard builds != oldValue else { return }
            let changed = pages(changedFrom: oldValue)
            for view in views.allObjects where changed.contains(ObjectIdentifier(view.model)) {
                // The page is owed what changed since its last push: the builds as they were then.
                if owed[ObjectIdentifier(view.model)] == nil { owed[ObjectIdentifier(view.model)] = oldValue }
                view.shownPushes.push("devBuilds", to: view) { [weak self] in self?.send(to: $0) }
            }
        }
    }

    /// One build's card, in the words of Home's card (the App's feed makes them).
    public nonisolated struct Build: Hashable, Sendable {
        public enum Dot: String, Sendable { case ready, failed }
        /// The line under the title: "tag · Not downloaded", "Downloading 37% · 129 MB / 349 MB", or why it failed.
        public var status: String
        /// The button's word: Open, the percent, "…" or Show.
        public var button: String
        /// 0 to 1 while it downloads or prepares.
        public var progress: Double?
        public var busy: Bool
        public var dot: Dot?

        public init(status: String, button: String, progress: Double? = nil, busy: Bool, dot: Dot? = nil) {
            (self.status, self.button, self.progress, self.busy, self.dot) = (status, button, progress, busy, dot)
        }

        var json: JSONValue {
            var object: [String: JSONValue] = ["status": .string(status), "button": .string(button), "busy": .bool(busy)]
            if let progress { object["progress"] = .number(min(1, max(0, progress))) }
            if let dot { object["dot"] = .string(dot.rawValue) }
            return .object(object)
        }
    }

    /// The pages added, held weakly, for the pushes on a change.
    private let views = NSHashTable<AgentPaneView>.weakObjects()
    /// The tags each page's cards show (by its model), newest first.
    private var wanted: [ObjectIdentifier: [String]] = [:]
    /// The pages by when their tags last changed, oldest first: the newest pages' builds are watched first.
    private var order: [ObjectIdentifier] = []
    /// What each page is owed since its last push: the builds as they were then.
    private var owed: [ObjectIdentifier: [String: Build]] = [:]
    /// The list ``onWatch`` heard last.
    private var watching: [String] = []
    /// The pages (by model) of the views added, so a page whose pane is gone drops its watch.
    private var added: Set<ObjectIdentifier> = []

    /// `devBuild.watch`'s tags: at most ``maximumTags``, each a dev build tag (a letter or digit, then letters, digits,
    /// `.`, `_` or `-`, at most 64), the only key; nil for anything else.
    nonisolated static func tags(_ params: [String: Any]?) -> [String]? {
        guard let params, Set(params.keys) == ["tags"], let tags = params["tags"] as? [String], tags.count <= maximumTags else { return nil }
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-")
        for tag in tags {
            guard (1...64).contains(tag.utf8.count), tag.unicodeScalars.allSatisfy(allowed.contains),
                  tag.first.map({ $0.isASCII && ($0.isLetter || $0.isNumber) }) == true else { return nil }
        }
        return tags
    }

    /// A page shown by `view`: its watches' changes go to it (``AgentPaneAttentionTabs`` calls this at each handshake).
    func add(_ view: AgentPaneView) {
        views.add(view)
        added.insert(ObjectIdentifier(view.model))
    }

    /// A page's `devBuild.watch`: `tags` are the builds its cards show now. Answers `{builds}`, their state now.
    func watch(_ tags: [String], page: ObjectIdentifier) -> [String: Any] {
        // The same tags again (a page asking once more) keep the page's place: only a change makes it the newest.
        if wanted[page] != (tags.isEmpty ? nil : tags) {
            wanted[page] = tags.isEmpty ? nil : tags
            order.removeAll { $0 == page }
            if !tags.isEmpty { order.append(page) }
        }
        owed[page] = nil
        // A page whose pane is gone keeps no watch (an identifier is only reused by a page that names its own).
        let gone = added.subtracting(views.allObjects.map { ObjectIdentifier($0.model) }).subtracting([page])
        if !gone.isEmpty {
            added.subtract(gone)
            for key in gone { (wanted[key], owed[key]) = (nil, nil) }
            order.removeAll { gone.contains($0) }
        }
        rewatch()
        return ["builds": value(for: page).foundationObject]
    }

    /// A closed page's builds are no longer watched (``AgentPaneView/close()``).
    func drop(page: ObjectIdentifier) {
        guard wanted[page] != nil || owed[page] != nil || added.contains(page) else { return }
        (wanted[page], owed[page]) = (nil, nil)
        order.removeAll { $0 == page }
        added.remove(page)
        rewatch()
    }

    /// Tells ``onWatch`` the newest pages' builds when that list changed.
    private func rewatch() {
        var list: [String] = []
        for key in order.reversed() {
            for tag in wanted[key] ?? [] where !list.contains(tag) && list.count < Self.maximumWatched { list.append(tag) }
        }
        if list != watching {
            watching = list
            onWatch?(list)
        }
    }

    /// The pages that show a build whose card changed since `old`.
    func pages(changedFrom old: [String: Build]) -> Set<ObjectIdentifier> {
        Set(wanted.compactMap { page, tags in tags.contains { builds[$0] != old[$0] } ? page : nil })
    }

    /// The builds `page` shows, now (`changedFrom` nil), or those changed since `old`, a gone one as null.
    func value(for page: ObjectIdentifier, changedFrom old: [String: Build]? = nil) -> JSONValue {
        var object: [String: JSONValue] = [:]
        for tag in wanted[page] ?? [] {
            if let old, builds[tag] == old[tag] { continue }
            if let build = builds[tag] { object[tag] = build.json } else if old != nil { object[tag] = .null }
        }
        return .object(object)
    }

    private func send(to view: AgentPaneView) {
        let page = ObjectIdentifier(view.model)
        let since = owed.removeValue(forKey: page) ?? [:]
        let value = value(for: page, changedFrom: since)
        guard case .object(let changed) = value, !changed.isEmpty else { return }
        let event = AgentPageEvent.devBuilds(value)
        view.deliver([event], scripts: ["window.cmuxAcpmuxBridge?.applyDevBuilds?.(\(value.compactText));"])
    }
}

extension AgentPageEvent {
    /// The dev build cards' state (`devBuilds`): `{tag: {status, button, progress?, busy, dot?} | null}`.
    static func devBuilds(_ value: JSONValue) -> AgentPageEvent {
        AgentPageEvent(kind: "devBuilds", value: value)
    }
}
