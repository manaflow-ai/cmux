@testable import CmuxNextAgentPane
import Foundation
import Observation
import Testing

/// Exhaustive parity and cache-invalidation tests verifying that the UTF-8/ASCII fast paths,
/// zero-sort bucketed ranker, and pre-folded `NativeNewTabIndex` produce results identical to
/// the original Foundation/Swift reference implementation.
@MainActor
struct NativeNewTabRankerParityTests {
    // MARK: - Verbatim reference oracles (pre-optimization semantics)

    private static func refScore(_ query: String, _ texts: [String?]) -> Int {
        let needle = query.lowercased()
        var best = 0
        for case let text? in texts {
            let hay = text.lowercased()
            guard let range = hay.range(of: needle) else { continue }
            if range.lowerBound == hay.startIndex { return 3 }
            let before = hay[hay.index(before: range.lowerBound)]
            if " /._:@#-".contains(before) { best = max(best, 2) } else if needle.count >= 3 { best = max(best, 1) }
        }
        return best
    }

    private static func refChatRows(_ query: String, chats: [AgentPaneDeviceChat]) -> [AgentPaneDeviceChat] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !needle.isEmpty else { return [] }
        let scored = chats.compactMap { chat -> (chat: AgentPaneDeviceChat, score: Int)? in
            let score = refScore(needle, [chat.title])
            return score > 0 ? (chat, score) : nil
        }
        return scored.sorted { $0.score != $1.score ? $0.score > $1.score : $0.chat.updatedAt > $1.chat.updatedAt }
            .prefix(NativeNewTabSources.maximumChats).map(\.chat)
    }

    private static func refStartRows(_ query: String, sources: NativeNewTabSources) -> (rows: [NativeNewTabStart], named: Bool) {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !sources.agents.isEmpty else { return ([], false) }
        guard let intent = refIntent(text, sources: sources) else { return ([], false) }
        let found = refMatches(intent.path, sources: sources)
        guard let best = found.first else { return ([], false) }
        var rows: [NativeNewTabStart] = []
        let start = { (agent: NativeNewTabSources.Agent, folder: String) in
            NativeNewTabStart(harness: agent.id, agent: agent.name, folder: folder)
        }
        if intent.named {
            for folder in found { for agent in intent.agents { rows.append(start(agent, folder)) } }
        } else if let lead = intent.agents.first {
            rows.append(start(lead, best))
            for agent in intent.agents.dropFirst() { rows.append(start(agent, best)) }
            for folder in found.dropFirst() { rows.append(start(lead, folder)) }
        }
        let word = intent.path.isEmpty || NativeNewTabSources.isPath(intent.path) ? nil : intent.path.lowercased()
        let whole = word.map { word in found.contains { NativeNewTabSources.name(of: $0).lowercased() == word } } ?? true
        return (Array(rows.prefix(NativeNewTabSources.maximumStarts)), intent.named && whole)
    }

    private static func refIntent(_ text: String, sources: NativeNewTabSources) -> (agents: [NativeNewTabSources.Agent], path: String, named: Bool)? {
        let agents = sources.agents
        let defaultFirst = agents.first { $0.id == sources.defaultAgent }.map { first in [first] + agents.filter { $0 != first } } ?? agents
        if NativeNewTabSources.isPath(text) {
            guard !text.contains(where: \.isWhitespace) else { return nil }
            if text.hasPrefix("/"), text != "/", !text.dropFirst().contains("/") { return nil }
            return (defaultFirst, text, false)
        }
        let folded = text.lowercased()
        let whole = agents.first { agent in
            let name = agent.name.lowercased()
            return name.contains(" ") && (folded == name || folded.hasPrefix(name + " "))
        }
        let word = whole.map { String(text.prefix($0.name.count)) } ?? String(text.prefix { !$0.isWhitespace })
        let named: (agents: [NativeNewTabSources.Agent], exact: Bool)
        if let whole {
            named = ([whole], true)
        } else {
            let needle = word.lowercased()
            if needle.count < NativeNewTabSources.minimumWord {
                named = ([], false)
            } else {
                let first = { (agent: NativeNewTabSources.Agent) in agent.name.lowercased().split(separator: " ").first.map(String.init) ?? "" }
                let exact = agents.filter { $0.id.lowercased() == needle || first($0) == needle }
                if !exact.isEmpty {
                    named = (exact, true)
                } else {
                    named = (agents.filter { $0.id.lowercased().hasPrefix(needle) || first($0).hasPrefix(needle) }, false)
                }
            }
        }
        guard !named.agents.isEmpty else {
            guard let first = defaultFirst.first, sources.defaultAgent != nil, !text.contains(where: \.isWhitespace),
                  text.count >= NativeNewTabSources.minimumWord else { return nil }
            return ([first], text, false)
        }
        var rest = text.dropFirst(word.count).trimmingCharacters(in: .whitespaces)
        if rest.lowercased() == "in" { rest = "" } else if rest.lowercased().hasPrefix("in "), rest.count > 3 {
            rest = rest.dropFirst(3).trimmingCharacters(in: .whitespaces)
        }
        if !rest.isEmpty, rest.contains(where: \.isWhitespace) || (!NativeNewTabSources.isPath(rest) && rest.count < NativeNewTabSources.minimumWord) {
            return nil
        }
        return (named.agents, rest, named.exact)
    }

    private static func refMatches(_ path: String, sources: NativeNewTabSources) -> [String] {
        let known = sources.folders.map { $0.count > 1 && $0.hasSuffix("/") ? String($0.dropLast()) : $0 }.filter { $0 != sources.home }
        func unique(_ list: [String]) -> [String] {
            var seen = Set<String>()
            return list.filter { seen.insert($0).inserted }
        }
        guard !path.isEmpty else { return Array(unique(known).prefix(NativeNewTabSources.maximumStarts)) }
        var scored: [(folder: String, score: Int)] = []
        if NativeNewTabSources.isPath(path) {
            let full = NativeNewTabSources.expand(path, home: sources.home).lowercased()
            let bare = full.count > 1 && full.hasSuffix("/") ? String(full.dropLast()) : full
            for folder in known {
                let hay = folder.lowercased()
                if hay == bare { scored.append((folder, 3)) } else if hay.hasPrefix(full) { scored.append((folder, 2)) }
            }
        } else {
            let needle = path.lowercased()
            for folder in known {
                let score = refScore(needle, [NativeNewTabSources.name(of: folder)])
                if score >= 2 { scored.append((folder, score)) }
            }
        }
        let ranked = scored.enumerated().sorted { $0.element.score != $1.element.score ? $0.element.score > $1.element.score : $0.offset < $1.offset }
        return Array(unique(ranked.map(\.element.folder)).prefix(NativeNewTabSources.maximumStarts))
    }

    private static func refRows(for text: String, kind: AgentPaneTabKind, omnibar: AgentPaneOmnibar,
                                sources: NativeNewTabSources, limit: Int = 9, emptyLimit: Int = 6) -> [NativeNewTabRow] {
        let query = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else {
            let places = omnibar.tabs.map(NativeNewTabRow.tab) + omnibar.workspaces.map(NativeNewTabRow.workspace)
            return Array(places.prefix(emptyLimit))
        }
        let lead: NativeNewTabRow = switch kind {
        case .agent: .ask(query)
        case .terminal: .run(query)
        case .browser: .open(query)
        }
        var scored: [(row: NativeNewTabRow, score: Double, order: Int)] = []
        func add(_ row: NativeNewTabRow, weight: Double, _ texts: [String?]) {
            let score = refScore(query, texts)
            if score > 0 { scored.append((row, Double(score) + weight, scored.count)) }
        }
        for tab in omnibar.tabs { add(.tab(tab), weight: 0.6, [tab.title, tab.detail, tab.workspace]) }
        for workspace in omnibar.workspaces { add(.workspace(workspace), weight: 0.5, [workspace.name, workspace.detail]) }
        for page in omnibar.history { add(.page(page), weight: kind == .browser ? 0.4 : 0.1, [page.title, page.url]) }
        for bookmark in omnibar.bookmarks { add(.bookmark(bookmark), weight: kind == .browser ? 0.45 : 0.15, [bookmark.title, bookmark.url]) }
        for action in omnibar.actions { add(.action(action), weight: 0.3, [action.title] + action.keywords) }
        let ranked = scored.sorted { $0.score != $1.score ? $0.score > $1.score : $0.order < $1.order }.map(\.row)
        let chats = refChatRows(query, chats: sources.chats).map(NativeNewTabRow.chat)
        var starts = refStartRows(query, sources: sources)
        let needle = query.lowercased()
        let exactName = omnibar.workspaces.contains { $0.name.lowercased() == needle } || omnibar.tabs.contains { $0.title.lowercased() == needle }
        if kind != .agent || exactName { starts.named = false }
        let named = starts.named ? starts.rows.map(NativeNewTabRow.start) : []
        let unnamed = starts.named ? [] : starts.rows.prefix(NativeNewTabSources.maximumUnnamedStarts).map(NativeNewTabRow.start)
        let isPlace = { (row: NativeNewTabRow) -> Bool in
            switch row {
            case .tab, .workspace: true
            default: false
            }
        }
        let room = max(0, limit - 1 - named.count)
        guard !chats.isEmpty || !unnamed.isEmpty else { return named + [lead] + ranked.prefix(room) }
        let rest = NativeNewTabRanker.share([ranked.filter(isPlace), chats, Array(unnamed), ranked.filter { !isPlace($0) }], room: room)
        return named + [lead] + rest
    }

    // MARK: - Tests

    @Test func asciiHelpersMatchFoundationAcrossAll128Bytes() {
        for byte: UInt8 in 0..<128 {
            let ch = String(UnicodeScalar(byte))
            let padded = "\(ch)abc\(ch)"
            #expect(NativeNewTabText.trimWhitespacesAndNewlines(padded) == padded.trimmingCharacters(in: .whitespacesAndNewlines),
                    "trimWhitespacesAndNewlines mismatch for byte \(byte)")
            #expect(NativeNewTabText.trimWhitespaces(Substring(padded)) == Substring(padded).trimmingCharacters(in: .whitespaces),
                    "trimWhitespaces mismatch for byte \(byte)")
            #expect(NativeNewTabText.containsWhitespace(padded) == padded.contains(where: \.isWhitespace),
                    "containsWhitespace mismatch for byte \(byte)")
            #expect(NativeNewTabText.isTrimmedEmpty(ch) == ch.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                    "isTrimmedEmpty mismatch for byte \(byte)")

            let hay = "x\(ch)AbC\(ch)def"
            for q in ["a", "ab", "abc", "x\(ch)", "\(ch)a", "def"] {
                let needle = NativeNewTabNeedle(trimmedQuery: q)
                let expected = Self.refScore(q, [hay])
                #expect(NativeNewTabText.matchScore(needle, in: hay, minScore: 1) == expected,
                        "matchScore mismatch for byte \(byte) q=\(q.debugDescription)")
                let prefixOnly = NativeNewTabText.matchScore(needle, in: hay, minScore: 3)
                #expect((prefixOnly == 3) == (expected == 3),
                        "minScore=3 mismatch for byte \(byte) q=\(q.debugDescription)")
            }
        }
    }

    @Test func unicodeCombiningCRLFAndFirstOccurrenceEdgeCasesMatchReference() {
        let pairs: [(query: String, hay: String)] = [
            ("foo", "xfoo foo"),           // first match is mid-word -> 1, not 2
            ("fo", "xfo fo"),              // first match is mid-word with len 2 -> 0, not 2
            ("e", "e\u{0301}clair"),       // NFD combining acute prevents ASCII prefix match
            ("a", "a\u{0301}bc"),          // combining mark after ASCII prefix byte
            ("i", "İstanbul"),             // Turkish dotted capital I
            ("café", "Café Latte"),
            ("CAFÉ", "my café"),
            ("ß", "Straße"),
            ("🚀", "Launch 🚀 Rocket"),
            ("日本", "日本語ドキュメント"),
            ("a\r", "a\r\nb"),             // CRLF single grapheme cluster
            ("\n", "a\r\nb"),
            ("b", "a\r\nb"),
            ("abc", "ABC\r\nDEF"),
            ("foo", "foo\0bar"),
            ("", "anything"),
        ]
        for (q, hay) in pairs {
            let needle = NativeNewTabNeedle(trimmedQuery: q)
            let expected = Self.refScore(q, [hay])
            #expect(NativeNewTabText.matchScore(needle, in: hay, minScore: 1) == expected,
                    "score mismatch q=\(q.debugDescription) hay=\(hay.debugDescription)")
            #expect((NativeNewTabText.matchScore(needle, in: hay, minScore: 3) == 3) == (expected == 3),
                    "minScore=3 mismatch q=\(q.debugDescription) hay=\(hay.debugDescription)")
            #expect(NativeNewTabText.equalsFolded(needle, hay) == (hay.lowercased() == q.lowercased()),
                    "equalsFolded mismatch q=\(q.debugDescription) hay=\(hay.debugDescription)")
        }
    }

    @Test func statelessIndexedAndModelRankingMatchReferenceAcrossAllKindsAndLimits() {
        let omnibar = AgentPaneOmnibar(
            tabs: [
                .init(id: "t1", kind: .browser, title: "Vite Guide", detail: "vite.dev/guide", workspace: "web"),
                .init(id: "t2", kind: .terminal, title: "codex", detail: "~/fun/cmux", workspace: "main"),
                .init(id: "t3", kind: .agent, title: "Café Notes", detail: "e\u{0301}tude", workspace: "docs"),
                .init(id: "t4", kind: .browser, title: "xcmux cmux", detail: "midword first", workspace: "dev"),
            ] + (0..<20).map { .init(id: "tx\($0)", kind: .browser, title: "Tab \($0) Server", detail: "localhost:\(3000 + $0)", workspace: "ws-\($0 % 4)") },
            workspaces: [
                .init(id: "w1", name: "cmux-next", detail: "main repo"),
                .init(id: "w2", name: "app-efficiency", detail: "perf"),
                .init(id: "w3", name: "İstanbul", detail: "unicode"),
            ] + (0..<15).map { .init(id: "wx\($0)", name: "Workspace \($0)", detail: "branch-\($0)") },
            actions: [
                .init(id: "toggleSidebar", title: "Toggle Sidebar", detail: "View", keywords: ["left", "panel", "hide"]),
                .init(id: "splitRight", title: "Split Right", detail: "Pane", keywords: ["vertical", "cmux"]),
                .init(id: "café", title: "Open Café Log", detail: "Tools", keywords: ["coffee", "日本語"]),
            ] + (0..<60).map { .init(id: "act.\($0)", title: "Action \($0) Toggle", detail: "Cmd", keywords: ["kw\($0)", "server"]) },
            history: [
                .init(url: "https://news.ycombinator.com/", title: "Hacker News"),
                .init(url: "https://swift.org/documentation", title: nil),
                .init(url: "https://example.com/café", title: "Café Docs"),
            ] + (0..<50).map { .init(url: "https://docs.example.com/page-\($0)", title: "Server Guide \($0)") },
            bookmarks: [
                .init(url: "https://github.com/manaflow-ai/cmux", title: "cmux repo"),
                .init(url: "https://developer.apple.com/", title: "Apple Docs"),
            ] + (0..<30).map { .init(url: "https://bm.example.com/\($0)", title: "Bookmark Server \($0)") }
        )
        let chats = [
            AgentPaneDeviceChat(key: "c1", harness: "codex", title: "Omnibar perf", updatedAt: Date(timeIntervalSince1970: 200)),
            AgentPaneDeviceChat(key: "c2", harness: "claude", title: "Fix the omnibar ranking", updatedAt: Date(timeIntervalSince1970: 200)),
            AgentPaneDeviceChat(key: "c3", harness: "codex", title: nil, updatedAt: Date(timeIntervalSince1970: 500)),
            AgentPaneDeviceChat(key: "c4", harness: "opencode", title: "Server café crash", updatedAt: Date(timeIntervalSince1970: 150)),
        ] + (0..<25).map {
            AgentPaneDeviceChat(key: "cx\($0)", harness: "claude", title: "Chat \($0) server toggle", updatedAt: Date(timeIntervalSince1970: TimeInterval(100 + ($0 % 7))))
        }
        let folders = [
            "/Users/me", "/Users/me/", "/Users/me/fun/cmux/", "/Users/me/fun/cmux",
            "/Users/me/fun/cmux-tui", "/Users/me/notes", "/Users/me/café",
            "/tmp/server-app", "/tmp/server-app/", "/", "//",
        ]
        let sources = NativeNewTabSources(chats: chats, folders: folders, defaultAgent: "claude", home: "/Users/me")
        let index = NativeNewTabIndex(omnibar: omnibar, sources: sources)

        let queries = [
            "", "   ", "\t\n", "a", "t", "to", "tog", "toggle", "ser", "server", "cmux",
            "codex", "codex cmux", "codex in ~/fun/cmux", "claude code in cmux",
            "claude in", "claude in ", "claude in  notes", "claude cmu", "cla",
            "claude why is this slow", "/model", "/", "~", "~/fun", "~/fun/", "~/fun/cmux",
            "notes", "omni", "ni", "café", "CAFÉ", "i", "日本", "xcmux", "nonexistent-xyz",
            "panel", "vertical", "swift.org", "localhost:3005", "branch-12",
        ]

        for limit in [0, 1, 2, 4, 9, 20] {
            let ranker = NativeNewTabRanker(limit: limit, emptyLimit: limit == 0 ? 0 : 6)
            for kind in AgentPaneTabKind.allCases {
                let page = AgentPaneNewTab(kind: kind, omnibar: omnibar, projects: folders, lastAgent: "claude", home: "/Users/me")
                let model = NativeNewTabModel(page: page, actions: NativeNewTabActions(), ranker: ranker, chats: chats)
                for q in queries {
                    let expected = Self.refRows(for: q, kind: kind, omnibar: omnibar, sources: sources,
                                                limit: limit, emptyLimit: ranker.emptyLimit)
                    let stateless = ranker.rows(for: q, kind: kind, omnibar: omnibar, sources: sources)
                    let indexed = ranker.rows(for: q, kind: kind, omnibar: omnibar, sources: sources, index: index)
                    model.text = q
                    let modeled = model.rows
                    let modeledSecondRead = model.rows

                    #expect(stateless == expected, "stateless mismatch limit=\(limit) kind=\(kind) q=\(q.debugDescription)")
                    #expect(indexed == expected, "indexed mismatch limit=\(limit) kind=\(kind) q=\(q.debugDescription)")
                    #expect(modeled == expected, "model mismatch limit=\(limit) kind=\(kind) q=\(q.debugDescription)")
                    #expect(modeledSecondRead == expected, "cached model read mismatch limit=\(limit) kind=\(kind) q=\(q.debugDescription)")
                }
            }
        }
    }

    @Test func modelCacheInvalidatesAndPreservesObservationTrackingOnEveryMutation() {
        let initial = AgentPaneNewTab(
            kind: .agent,
            omnibar: AgentPaneOmnibar(
                tabs: [.init(id: "t1", kind: .browser, title: "Alpha")],
                actions: [.init(id: "a1", title: "Alpha Action")]
            ),
            projects: ["/Users/me/alpha"],
            lastAgent: "claude",
            home: "/Users/me"
        )
        let model = NativeNewTabModel(page: initial, actions: NativeNewTabActions())
        #expect(model.rows.map(\.id) == ["tab:t1"])

        // Observation tracking on `model.rows` must fire on `text`, `kind`, `page`, and `chats`.
        var notified = 0
        func observeOnce() {
            withObservationTracking { _ = model.rows } onChange: {
                MainActor.assumeIsolated { notified += 1 } // main-proof: test state mutated on main actor
            }
        }

        observeOnce()
        model.text = "alpha"
        #expect(notified == 1)
        #expect(model.rows.map(\.id) == ["ask", "tab:t1", "start:claude:/Users/me/alpha", "action:a1"])

        observeOnce()
        model.kind = .browser
        #expect(notified == 2)
        #expect(model.rows.first == .open("alpha"))

        observeOnce()
        model.chats = [AgentPaneDeviceChat(key: "chat1", harness: "codex", title: "Alpha chat", updatedAt: Date(timeIntervalSince1970: 10))]
        #expect(notified == 3)
        #expect(model.rows.contains { $0.id == "chat:chat1" })

        observeOnce()
        var updated = initial
        updated.omnibar.tabs = [.init(id: "t2", kind: .browser, title: "Alpha Updated")]
        model.update(updated)
        #expect(notified == 4)
        #expect(model.rows.contains { $0.id == "tab:t2" } && !model.rows.contains { $0.id == "tab:t1" })
    }
}
