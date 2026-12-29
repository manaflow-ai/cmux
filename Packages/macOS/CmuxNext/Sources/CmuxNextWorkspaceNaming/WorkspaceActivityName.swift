public import CmuxNextDaemon
import Foundation

/// Name from Activity (`workspace.nameFromActivity`): a short name for a workspace from what its
/// tabs show, asked of the cheapest model once, on request. Leo, 2026-10-26: "a workspace to be
/// renamed based off that existing tabs there, the recent activity that's there. You know, just
/// run it on the cheapest model."
///
/// Pure, so every case is tested: the App reads the tabs (``read(_:turns:page:)``), sends
/// ``prompt`` through acpmux's one-shot completion (`_acpmux/complete`, the path made for
/// auto-naming, hq#1957) and applies ``name(fromReply:)`` as a user rename. Only titles and short
/// snippets go out, never a transcript.
public nonisolated struct WorkspaceActivityName: Equatable, Sendable {
    /// The cheapest model; the completion runs on the person's own Claude login.
    public static let model = "claude-haiku-5-5"
    public static let harness = "claude"
    /// Enough for five words; the reply is cut to ``maxWords`` anyway.
    public static let maxTokens = 24
    /// The daemon's own limit is at most 60 s.
    public static let timeoutMs = 20_000
    /// The most words a name keeps.
    public static let maxWords = 5
    /// The most characters a snippet keeps (a prompt, a title, a folder).
    public static let snippetLimit = 120
    /// The most prompts one chat sends: its newest.
    public static let promptsPerChat = 3
    /// The most bytes a prompt takes, under `_acpmux/complete`'s 4096.
    public static let promptByteLimit = 4000
    /// The most tabs read, front first.
    public static let tabLimit = 12

    /// What one tab shows, already trimmed.
    public enum Tab: Equatable, Sendable {
        case chat(title: String?, prompts: [String])
        case terminal(folder: String?, title: String?)
        case browser(title: String?)
    }

    /// What the workspace's tabs show, front first, at most ``tabLimit``, none empty.
    public let tabs: [Tab]

    public init(tabs: [Tab]) {
        self.tabs = Array(tabs.filter { !$0.isEmpty }.prefix(Self.tabLimit))
    }

    /// Whether nothing would tell the model what the workspace is about.
    public var isEmpty: Bool { tabs.isEmpty }

    /// Reads `workspace`'s tabs in their panes' order, stopping at ``tabLimit`` tabs that say
    /// something: a crowded workspace costs no more than a small one (the action's turn budget).
    /// `page` answers a browser tab's live title, nil for an incognito page (its title never leaves
    /// memory, R102).
    @MainActor
    public static func read(_ workspace: WorkspaceModel, bridge: WorkspaceNamingBridge,
                            page: (TabModel) -> String?) -> WorkspaceActivityName {
        var read: [Tab] = []
        for tab in workspace.screens.lazy.flatMap(\.panes).flatMap(\.tabs) {
            guard read.count < tabLimit else { break }
            if let item = Self.tab(tab, bridge: bridge, page: page), !item.isEmpty { read.append(item) }
        }
        return WorkspaceActivityName(tabs: read)
    }

    @MainActor
    private static func tab(_ tab: TabModel, bridge: WorkspaceNamingBridge, page: (TabModel) -> String?) -> Tab? {
        if let session = tab.agentSession {
            let chat = bridge.activityChat(session, promptsPerChat)
            return .chat(title: snippet(chat.title ?? tab.name), prompts: chat.prompts.compactMap(snippet))
        }
        switch tab.kind {
        case .pty, .remoteTerminal: return .terminal(folder: snippet(tab.cwd), title: snippet(tab.titleText))
        case .browser: return .browser(title: snippet(page(tab)))
        case .conversation, .other: return nil
        }
    }

    private static let promptHeader =
        "Name this workspace in 2 to 5 words from what its tabs show.\n"
        + "Reply with the name only: no quotes, no punctuation at the end, no explanation.\n\nTabs:"
    private static let quoteWhitespaceTrimSet = CharacterSet(charactersIn: "\"'`“”‘’*#").union(.whitespaces)
    private static let trailingPunctTrimSet = CharacterSet(charactersIn: ".!")

    @inline(__always)
    private static func isASCIIWhitespace(_ byte: UInt8) -> Bool {
        byte == 0x20 || (byte >= 0x09 && byte <= 0x0D)
    }

    @inline(__always)
    private static func isASCIINewline(_ byte: UInt8) -> Bool {
        byte >= 0x0A && byte <= 0x0D
    }

    @inline(__always)
    private static func isASCIIQuoteOrSpace(_ byte: UInt8) -> Bool {
        byte == 0x20 || byte == 0x09 || byte == 0x22 || byte == 0x27 || byte == 0x60 || byte == 0x2A || byte == 0x23
    }

    /// One line of at most ``snippetLimit`` characters; nil when empty.
    public static func snippet(_ text: String?) -> String? {
        guard let text else { return nil }
        let limit = snippetLimit
        var fastResult: String?? = nil
        text.utf8.withContiguousStorageIfAvailable { buf in
            var out: [UInt8] = []
            out.reserveCapacity(min(buf.count, limit + 2))
            var pendingSpace = false
            var hasContent = false
            var exceeded = false
            for byte in buf {
                if byte >= 0x80 {
                    fastResult = nil
                    return
                }
                if isASCIIWhitespace(byte) {
                    if hasContent { pendingSpace = true }
                } else {
                    if pendingSpace {
                        if out.count == limit { exceeded = true; break }
                        out.append(0x20)
                        pendingSpace = false
                    }
                    if out.count == limit { exceeded = true; break }
                    out.append(byte)
                    hasContent = true
                }
            }
            if !hasContent {
                fastResult = .some(nil)
            } else if exceeded {
                out.removeLast()
                out.append(0xE2); out.append(0x80); out.append(0xA6)
                fastResult = .some(String(decoding: out, as: UTF8.self))
            } else {
                fastResult = .some(String(decoding: out, as: UTF8.self))
            }
        }
        if let resolved = fastResult { return resolved }
        var out = ""
        out.reserveCapacity(min(text.utf8.count, limit * 2))
        var count = 0
        var pendingSpace = false
        var exceeded = false
        for character in text {
            if character.isWhitespace {
                if count > 0 { pendingSpace = true }
            } else {
                if pendingSpace {
                    if count == limit { exceeded = true; break }
                    out.append(" ")
                    count += 1
                    pendingSpace = false
                }
                if count == limit { exceeded = true; break }
                out.append(character)
                count += 1
            }
        }
        guard count > 0 else { return nil }
        if exceeded {
            out.removeLast()
            out.append("…")
        }
        return out
    }

    /// The completion's prompt: the instruction, then each tab's lines while they fit in
    /// ``promptByteLimit`` (`_acpmux/complete` refuses a prompt over 4096 bytes).
    public var prompt: String {
        var text = Self.promptHeader
        text.reserveCapacity(min(Self.promptByteLimit, text.utf8.count + tabs.count * 96))
        for tab in tabs {
            let deltaBytes: Int
            switch tab {
            case let .chat(title, prompts):
                var bytes = 13 + (title.map { 2 + $0.utf8.count } ?? 0)
                for prompt in prompts { bytes += 12 + prompt.utf8.count }
                deltaBytes = bytes
            case let .terminal(folder, title):
                deltaBytes = 11 + (folder.map { 4 + $0.utf8.count } ?? 0) + (title.map { 2 + $0.utf8.count } ?? 0)
            case let .browser(title):
                deltaBytes = 11 + (title.map { 2 + $0.utf8.count } ?? 0)
            }
            guard text.utf8.count + deltaBytes <= Self.promptByteLimit else { break }
            switch tab {
            case let .chat(title, prompts):
                text.append("\n- Agent chat")
                if let title { text.append(": "); text.append(title) }
                for prompt in prompts { text.append("\n  - asked: "); text.append(prompt) }
            case let .terminal(folder, title):
                text.append("\n- Terminal")
                if let folder { text.append(" in "); text.append(folder) }
                if let title { text.append(": "); text.append(title) }
            case let .browser(title):
                text.append("\n- Web page")
                if let title { text.append(": "); text.append(title) }
            }
        }
        return text
    }

    /// The `_acpmux/complete` request: ``prompt`` on ``model`` through the Claude Code harness, short
    /// and bounded.
    public var completionParams: [String: any Sendable] {
        completionFallbackParams.merging(["harness": Self.harness, "model": Self.model]) { $1 }
    }

    /// The request when this machine has no Claude Code harness by that id: the default harness on
    /// its own small model (acpmux picks it: Claude's haiku alias, Codex's mini, and so on).
    public var completionFallbackParams: [String: any Sendable] {
        ["prompt": prompt, "maxTokens": Self.maxTokens, "timeoutMs": Self.timeoutMs]
    }

    /// The name in the model's reply: its first line, without quotes, a "Name:" label or a final
    /// period, at most ``maxWords`` words; nil when nothing is left.
    public static func name(fromReply reply: String) -> String? {
        var fastResult: String?? = nil
        reply.utf8.withContiguousStorageIfAvailable { buf in
            let count = buf.count
            var index = 0
            var lineStart = -1
            var lineEnd = -1
            while index < count {
                let byte = buf[index]
                if byte >= 0x80 { fastResult = nil; return }
                if isASCIINewline(byte) { index += 1; continue }
                var start = index
                while index < count {
                    let c = buf[index]
                    if c >= 0x80 { fastResult = nil; return }
                    if isASCIINewline(c) { break }
                    index += 1
                }
                var end = index
                while start < end && (buf[start] == 0x20 || buf[start] == 0x09) { start += 1 }
                while end > start && (buf[end - 1] == 0x20 || buf[end - 1] == 0x09) { end -= 1 }
                if start < end {
                    lineStart = start
                    lineEnd = end
                    break
                }
            }
            guard lineStart >= 0 else { fastResult = .some(nil); return }
            var start = lineStart
            var end = lineEnd
            var colon = start
            while colon < end && buf[colon] != 0x3A { colon += 1 }
            if colon < end && (colon - start) == 4 {
                if (buf[start] | 0x20) == 0x6E && (buf[start + 1] | 0x20) == 0x61
                    && (buf[start + 2] | 0x20) == 0x6D && (buf[start + 3] | 0x20) == 0x65 {
                    start = colon + 1
                }
            }
            while start < end && isASCIIQuoteOrSpace(buf[start]) { start += 1 }
            while end > start && isASCIIQuoteOrSpace(buf[end - 1]) { end -= 1 }
            while start < end && (buf[start] == 0x2E || buf[start] == 0x21) { start += 1 }
            while end > start && (buf[end - 1] == 0x2E || buf[end - 1] == 0x21) { end -= 1 }
            guard start < end else { fastResult = .some(nil); return }
            let limit = NewWorkspaceName.maxLength
            var out: [UInt8] = []
            out.reserveCapacity(min(end - start, limit))
            var words = 0
            var pos = start
            while pos < end && words < maxWords && out.count < limit {
                while pos < end && isASCIIWhitespace(buf[pos]) { pos += 1 }
                if pos >= end { break }
                if words > 0 {
                    if out.count >= limit { break }
                    out.append(0x20)
                }
                words += 1
                while pos < end && !isASCIIWhitespace(buf[pos]) {
                    if out.count < limit { out.append(buf[pos]) }
                    pos += 1
                }
            }
            fastResult = .some(out.isEmpty ? nil : String(decoding: out, as: UTF8.self))
        }
        if let resolved = fastResult { return resolved }
        guard var line = reply.split(whereSeparator: \.isNewline).lazy
            .map({ $0.trimmingCharacters(in: .whitespaces) }).first(where: { !$0.isEmpty }) else { return nil }
        if let colon = line.firstIndex(of: ":"), line[..<colon].utf8.count == 4, line[..<colon].lowercased() == "name" {
            line = String(line[line.index(after: colon)...])
        }
        let trimmed = line.trimmingCharacters(in: Self.quoteWhitespaceTrimSet)
            .trimmingCharacters(in: Self.trailingPunctTrimSet)
        let words = trimmed.split(whereSeparator: \.isWhitespace).prefix(maxWords)
        return NewWorkspaceName.clean(words.joined(separator: " "))
    }
}

nonisolated extension WorkspaceActivityName.Tab {
    var isEmpty: Bool {
        switch self {
        case let .chat(title, prompts): title == nil && prompts.isEmpty
        case let .terminal(folder, title): folder == nil && title == nil
        case let .browser(title): title == nil
        }
    }
}
