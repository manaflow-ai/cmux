import Foundation

/// What the native New Tab page starts and opens besides the omnibar's lists: the device's chats,
/// the folders an agent may start in and the agents (Lawrence 2026-11-13: the omnibar "create new
/// agent chats, search through all existing [...] and also launch claude code/codex/opencode in
/// certain directories"). The web page's rows (webviews newtab/launchRows.ts), by the same rules.
public nonisolated struct NativeNewTabSources: Sendable, Equatable {
    /// One agent a row may start.
    public struct Agent: Sendable, Equatable {
        public var id: String
        public var name: String

        public init(id: String, name: String) {
            self.id = id
            self.name = name
        }
    }

    /// The agents cmux starts from a New Tab page, in the web page's order.
    public static let agents = [
        Agent(id: "claude", name: "Claude Code"), Agent(id: "codex", name: "Codex"), Agent(id: "opencode", name: "OpenCode"),
    ]

    /// The device's newest chats (the Chats feed), newest first.
    public var chats: [AgentPaneDeviceChat]
    /// This Mac's project folders, most recent first (absolute).
    public var folders: [String]
    public var agents: [Agent]
    /// The agent a typed folder alone starts (the page's last pick).
    public var defaultAgent: String?
    /// The home folder, for `~`.
    public var home: String?

    public init(chats: [AgentPaneDeviceChat] = [], folders: [String] = [], agents: [Agent] = NativeNewTabSources.agents,
                defaultAgent: String? = nil, home: String? = nil) {
        self.chats = chats
        self.folders = folders
        self.agents = agents
        self.defaultAgent = defaultAgent
        self.home = home
    }

    /// The most chat rows and start rows one text lists.
    static let maximumChats = 3
    static let maximumStarts = 4
    /// Starts listed under the lead when the text names no agent (a path, a folder's name).
    static let maximumUnnamedStarts = 2
    /// Fewer letters name no agent, and a shorter word after one is no folder.
    static let minimumWord = 3

    /// The chats whose title `query` finds: a prefix or a word's start, or for 3+ letters anywhere;
    /// newest first within a tier.
    func chatRows(_ query: String) -> [AgentPaneDeviceChat] {
        let trimmed = NativeNewTabText.trimWhitespacesAndNewlines(query)
        guard !trimmed.isEmpty, !chats.isEmpty else { return [] }
        return chatRows(needle: NativeNewTabNeedle(trimmedQuery: trimmed), index: nil)
    }

    /// Pre-folded top-K chat ranking with dynamic `minScore` and timestamp pruning.
    func chatRows(needle: NativeNewTabNeedle, index: NativeNewTabIndex?) -> [AgentPaneDeviceChat] {
        guard !needle.isEmpty, !chats.isEmpty else { return [] }
        let cap = Self.maximumChats
        var top: [(chat: AgentPaneDeviceChat, score: Int)] = []
        top.reserveCapacity(cap)

        @inline(__always)
        func insertCandidate(_ chat: AgentPaneDeviceChat, score: Int) {
            guard score > 0 else { return }
            let count = top.count
            if count == cap {
                let last = top[cap - 1]
                if score < last.score || (score == last.score && chat.updatedAt <= last.chat.updatedAt) {
                    return
                }
            }
            var pos = count
            while pos > 0 {
                let prev = top[pos - 1]
                if score > prev.score || (score == prev.score && chat.updatedAt > prev.chat.updatedAt) {
                    pos -= 1
                } else {
                    break
                }
            }
            if count < cap {
                top.insert((chat, score), at: pos)
            } else {
                top.removeLast()
                top.insert((chat, score), at: pos)
            }
        }

        if let index, needle.isSafeASCII {
            index.bytes.withUnsafeBufferPointer { hayBuf in
                needle.asciiBytes.withUnsafeBufferPointer { nBuf in
                    guard let nBase = nBuf.baseAddress else { return }
                    let nLen = needle.charCount
                    let firstByte = needle.firstByte
                    let allowSub = needle.allowSubstring
                    let hayBase = hayBuf.baseAddress

                    for i in chats.indices {
                        let chat = chats[i]
                        var minScore = 1
                        if top.count == cap {
                            let worst = top[cap - 1]
                            if worst.score == 3 && chat.updatedAt <= worst.chat.updatedAt { continue }
                            minScore = chat.updatedAt > worst.chat.updatedAt ? worst.score : (worst.score + 1)
                            if minScore > 3 { continue }
                        }
                        let s = index.scoreSpan(index.chatTitles[i], needle: needle, nBase: nBase, nLen: nLen,
                                                firstByte: firstByte, allowSub: allowSub, hayBuf: hayBase, minScore: minScore)
                        if s >= minScore { insertCandidate(chat, score: s) }
                    }
                }
            }
        } else {
            for chat in chats {
                guard let title = chat.title else { continue }
                var minScore = 1
                if top.count == cap {
                    let worst = top[cap - 1]
                    if worst.score == 3 && chat.updatedAt <= worst.chat.updatedAt { continue }
                    minScore = chat.updatedAt > worst.chat.updatedAt ? worst.score : (worst.score + 1)
                    if minScore > 3 { continue }
                }
                let s = NativeNewTabText.matchScore(needle, in: title, minScore: minScore)
                if s >= minScore { insertCandidate(chat, score: s) }
            }
        }

        return top.map(\.chat)
    }

    /// The agent starts `query` asks for, and whether it named an agent by its whole name with a
    /// folder's whole name or a path (then its starts lead, above Ask).
    func startRows(_ query: String) -> (rows: [NativeNewTabStart], named: Bool) {
        let text = NativeNewTabText.trimWhitespacesAndNewlines(query)
        guard !text.isEmpty, !agents.isEmpty else { return ([], false) }
        return startRows(trimmed: text, needle: nil, index: nil)
    }

    func startRows(trimmed text: String, needle: NativeNewTabNeedle?, index: NativeNewTabIndex?) -> (rows: [NativeNewTabStart], named: Bool) {
        guard !text.isEmpty, !agents.isEmpty, let intent = intent(text) else { return ([], false) }
        let found = matches(intent.path, prefoldedPathNeedle: intent.path == text ? needle : nil, index: index)
        guard let best = found.first else { return ([], false) }
        var rows: [NativeNewTabStart] = []
        rows.reserveCapacity(Self.maximumStarts)
        if intent.named {
            outer: for folder in found {
                for agent in intent.agents {
                    rows.append(NativeNewTabStart(harness: agent.id, agent: agent.name, folder: folder))
                    if rows.count == Self.maximumStarts { break outer }
                }
            }
        } else if let lead = intent.agents.first {
            rows.append(NativeNewTabStart(harness: lead.id, agent: lead.name, folder: best))
            for agent in intent.agents.dropFirst() {
                if rows.count == Self.maximumStarts { break }
                rows.append(NativeNewTabStart(harness: agent.id, agent: agent.name, folder: best))
            }
            for folder in found.dropFirst() {
                if rows.count == Self.maximumStarts { break }
                rows.append(NativeNewTabStart(harness: lead.id, agent: lead.name, folder: folder))
            }
        }
        // A word after the agent's name leads only as a folder's whole name: "claude tests" may be a
        // one-word prompt, so its starts list under Ask.
        let whole: Bool
        if intent.path.isEmpty || Self.isPath(intent.path) {
            whole = true
        } else {
            let wordNeedle = (intent.path == text ? needle : nil) ?? NativeNewTabNeedle(trimmedQuery: intent.path)
            whole = found.contains { NativeNewTabText.basenameEquals(wordNeedle, inPath: $0) }
        }
        return (rows, intent.named && whole)
    }

    private struct Intent {
        var agents: [Agent]
        var path: String
        var named: Bool
    }

    private func defaultOrderedAgents() -> [Agent] {
        guard let defaultAgent, let idx = agents.firstIndex(where: { $0.id == defaultAgent }) else { return agents }
        if idx == 0 { return agents }
        var out: [Agent] = []
        out.reserveCapacity(agents.count)
        out.append(agents[idx])
        for i in agents.indices where i != idx { out.append(agents[i]) }
        return out
    }

    /// "codex ~/fun/cmux", "claude code in cmux", "~/fun" or "cmux": the agents and the folder text;
    /// nil when the text is a prompt.
    private func intent(_ text: String) -> Intent? {
        if Self.isPath(text) {
            guard !NativeNewTabText.containsWhitespace(text) else { return nil }
            // "/model" is a slash command being typed, not a folder under /.
            if text.hasPrefix("/"), text != "/", !text.dropFirst().contains("/") { return nil }
            return Intent(agents: defaultOrderedAgents(), path: text, named: false)
        }
        let folded = text.lowercased()
        let whole = agents.first { agent in
            let name = agent.name.lowercased()
            return name.contains(" ") && (folded == name || folded.hasPrefix(name + " "))
        }
        let word: Substring = if let whole {
            text.prefix(whole.name.count)
        } else {
            text.prefix { !$0.isWhitespace }
        }
        let named: (agents: [Agent], exact: Bool) = whole.map { ([$0], true) } ?? agentsNamed(word)
        guard !named.agents.isEmpty else {
            // One word that may name a folder ("cmux"): the default agent there.
            guard defaultAgent != nil,
                  let first = agents.first(where: { $0.id == defaultAgent }) ?? agents.first,
                  !NativeNewTabText.containsWhitespace(text),
                  text.count >= Self.minimumWord else { return nil }
            return Intent(agents: [first], path: text, named: false)
        }
        var rest = NativeNewTabText.trimWhitespaces(text.dropFirst(word.count))
        if Self.isASCIIInKeyword(rest) {
            rest = ""
        } else if Self.hasASCIIInPrefix(rest), rest.count > 3 {
            rest = NativeNewTabText.trimWhitespaces(rest.dropFirst(3))
        }
        // The rest is a folder (a path or one word), else the text is a prompt to the agent.
        if !rest.isEmpty, NativeNewTabText.containsWhitespace(rest) || (!Self.isPath(rest) && rest.count < Self.minimumWord) {
            return nil
        }
        return Intent(agents: named.agents, path: rest, named: named.exact)
    }

    @inline(__always)
    private static func isASCIIInKeyword(_ text: String) -> Bool {
        text.utf8.count == 2 && text.utf8.withContiguousStorageIfAvailable { buf in
            NativeNewTabText.asciiLower(buf[0]) == 0x69 && NativeNewTabText.asciiLower(buf[1]) == 0x6E
        } ?? (text.lowercased() == "in")
    }

    @inline(__always)
    private static func hasASCIIInPrefix(_ text: String) -> Bool {
        text.utf8.count >= 3 && text.utf8.withContiguousStorageIfAvailable { buf in
            NativeNewTabText.asciiLower(buf[0]) == 0x69 && NativeNewTabText.asciiLower(buf[1]) == 0x6E && buf[2] == 0x20
        } ?? text.lowercased().hasPrefix("in ")
    }

    /// The agents `word` names: its id or its name's first word exactly (exact), else as a prefix.
    private func agentsNamed(_ word: Substring) -> (agents: [Agent], exact: Bool) {
        let needle = word.lowercased()
        guard needle.count >= Self.minimumWord else { return ([], false) }
        var exact: [Agent] = []
        var prefix: [Agent] = []
        for agent in agents {
            let idLower = agent.id.lowercased()
            let firstWord = agent.name.lowercased().split(separator: " ").first.map(String.init) ?? ""
            if idLower == needle || firstWord == needle {
                exact.append(agent)
            } else if exact.isEmpty && (idLower.hasPrefix(needle) || firstWord.hasPrefix(needle)) {
                prefix.append(agent)
            }
        }
        return exact.isEmpty ? (prefix, false) : (exact, true)
    }

    static func isPath(_ text: String) -> Bool { text == "~" || text.hasPrefix("~/") || text.hasPrefix("/") }

    static func expand(_ path: String, home: String?) -> String {
        guard let home else { return path }
        if path == "~" { return home }
        return path.hasPrefix("~/") ? home + path.dropFirst() : path
    }

    /// The name a harness's chat row shows.
    static func agentName(_ harness: String) -> String { agents.first { $0.id == harness }?.name ?? harness }

    static func name(of folder: String) -> String { folder.split(separator: "/").last.map(String.init) ?? folder }

    /// `folder` with the home folder as `~`, as the rows show it.
    static func shown(_ folder: String, home: String?) -> String {
        guard let home, !home.isEmpty else { return folder }
        if folder == home { return "~" }
        return folder.hasPrefix(home + "/") ? "~" + folder.dropFirst(home.count) : folder
    }
}
