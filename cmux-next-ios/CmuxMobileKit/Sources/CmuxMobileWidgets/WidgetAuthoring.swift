import Foundation

/// What the creation flow sends an agent, and how it reads the script back.
public enum WidgetAuthoringGuide {
    /// The instructions that go with the person's request: the API, the components, the
    /// rules, and one example. The agent answers with one ```js block.
    public static func prompt(request: String, current: AgentWidgetSpec?, error: String? = nil) -> String {
        var parts: [String] = []
        parts.append("""
        You are writing a cmux iPhone Home Screen widget. Reply with a one-line title, then ONE ```js code block and nothing else.

        The script runs on the phone in a sandboxed JavaScriptCore context with no network, timers or DOM. Define:
          function render(ctx) -> ui component   (required; must be fast and pure)
          function onAction(action, value, ctx) -> new state   (optional; runs when a ui.button/ui.toggle is tapped)
        ctx: { family: "small"|"medium"|"large"|"circular"|"rectangular"|"inline", width, height, accessory, now (ms) }
        Handle every family. circular/rectangular/inline are Lock Screen: monochrome, tiny, no buttons; inline is one ui.text.
        `state` is a global object persisted between runs (keep it under 16 KB). Return it from onAction.

        Data (read-only, a snapshot the app keeps current):
          cmux.connected() -> bool (a Mac is paired)
          cmux.agents({state?, kind?}) -> [{id, name, kind: "claude"|"codex"|"chief"|"other", state: "running"|"waiting"|"idle"|"done"|"failed", workspace, mac, lastMessage, updatedAt (ms), url}]
          cmux.workspaces() -> [{id, name, mac, branch, pullRequest, unread, agents, updatedAt}]
          cmux.pullRequests() -> [{number, title, state: "open"|"draft"|"merged"|"closed", checks: "passing"|"failing"|"pending"|"none", url, workspace, branch}]
          cmux.notifications() -> [{id, title, body, kind: "question"|"permission"|"completed"|"failed"|"info", at (ms), url}]
          cmux.macs() -> [name]
          cmux.ask(prompt, {maxAgeMinutes}) -> {text|null, at, stale, pending}: an agent's cached answer; the app asks again when stale. Show a placeholder while text is null.
          cmux.open(kind, id) -> "cmux://..." link

        Components (props are optional unless named; children are arrays and may contain null):
          ui.root({background, url, spacing, align, tint, scheme}, children)   top level; background: color | ["#a","#b"] gradient | {light, dark}; scheme: "dark" | "light" when the background is fixed, so default text stays readable
          ui.vstack/hstack/zstack({spacing, align, padding, background, cornerRadius, fill}, children)
          ui.spacer(), ui.divider(), ui.link(url, children)
          ui.text(value, {style: "largeTitle|title|title2|title3|headline|subheadline|body|callout|caption|caption2|footnote", size, weight, design: "rounded|mono|serif", color, lines, minScale, textAlign})
          ui.symbol(sfSymbolName, {size, color, weight})
          ui.stat(label, value, {unit, caption, color, size, symbol})
          ui.gauge(0..1, {center, label, color, size})      ui.progress(0..1, {label, trailing, color})
          ui.badge(text, {color, filled, symbol})           ui.dot(colorOrStatus)
          ui.row({title, subtitle, status, symbol, trailing, badge, badgeColor})   a list row; status colors the dot
          ui.sparkline(numbers, {color, height})            ui.bars(numbers, {labels, color, height})
          ui.digits(value, {color, size, pad})              glowing retro scoreboard numerals
          ui.timer(ms, {style: "relative"|"timer"})          a live-updating time
          ui.empty({symbol, title, message})                 the empty state
          ui.button(title, action, {symbol, iconOnly, color, value, style: "plain"})   ui.toggle(title, action, isOn)
        Colors: accent primary secondary red orange yellow green mint teal cyan blue indigo purple pink gray white black claude codex, a status ("running", "failing"...), or "#rrggbb".
        Sizes: small 170x170, medium 364x170, large 364x382 points. Keep text short; use lines/minScale. Always draw an empty state when there is no data and a "No Mac connected" state when !cmux.connected() and the data is empty.

        Example:
        ```js
        \(WidgetStarters.scoreboard.source)
        ```
        """)
        if let current {
            parts.append("The widget's current script, to change as asked:\n```js\n\(current.source)\n```")
        }
        if let error {
            parts.append("The last script failed on the phone with: \(error). Fix it.")
        }
        parts.append("The person asked: \(request)")
        return parts.joined(separator: "\n\n")
    }

    public struct Draft: Sendable, Hashable {
        public var title: String?
        public var source: String
    }

    /// The last ```js (or ```javascript, or bare ```) block of a reply, and the line above it
    /// as a title. A reply that is only code (no fence) is taken whole when it defines render.
    public static func extract(from reply: String) -> Draft? {
        let lines = reply.components(separatedBy: "\n")
        var blocks: [(start: Int, body: [String])] = []
        var index = 0
        while index < lines.count {
            let trimmed = lines[index].trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") {
                let language = trimmed.dropFirst(3).lowercased()
                let start = index
                var body: [String] = []
                index += 1
                while index < lines.count, !lines[index].trimmingCharacters(in: .whitespaces).hasPrefix("```") {
                    body.append(lines[index])
                    index += 1
                }
                if ["", "js", "javascript", "jsx"].contains(language) { blocks.append((start, body)) }
            }
            index += 1
        }
        if let block = blocks.last(where: { $0.body.joined(separator: "\n").contains("render") }) {
            // The guide asks for a one-line title first: the reply's first line, when it is short.
            let title = lines[..<block.start]
                .map { $0.trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "#*_`:")).trimmingCharacters(in: .whitespaces) }
                .first { !$0.isEmpty }
                .flatMap { $0.count <= 40 ? $0 : nil }
            return Draft(title: title, source: block.body.joined(separator: "\n"))
        }
        if reply.contains("function render") { return Draft(title: nil, source: reply) }
        return nil
    }

    /// Runs a draft at every family against the snapshot; the first failure, if any.
    public static func validate(_ spec: AgentWidgetSpec, snapshot: CmuxWidgetSnapshot) -> WidgetRunError? {
        for family in AgentWidgetFamily.allCases {
            if case .failure(let error) = WidgetRuntime.render(spec, snapshot: snapshot, context: WidgetRenderContext(family: family)) {
                return error
            }
        }
        return nil
    }
}

/// Writes or edits a widget script for the person's words. The app supplies one backed by
/// an agent (Chief on the paired Mac or in Cloud); demo and test builds a canned one.
public protocol WidgetAuthor: Sendable {
    /// The agent's display name, shown in the chat ("Chief").
    var name: String { get }
    /// Sends the prompt to the agent and returns its whole reply.
    func reply(to prompt: String) async throws -> String
}

public struct WidgetAuthorUnavailable: Error, LocalizedError, Sendable {
    public var reason: String
    public init(reason: String) { self.reason = reason }
    public var errorDescription: String? { reason }
}

extension WidgetAuthorUnavailable {
    public static var agentOffline: Self { Self(reason: String(localized: "Chief isn't connected. Open Chief on your Mac to write widgets.", bundle: .module)) }
    public static var notSent: Self { Self(reason: String(localized: "Couldn't send your request to Chief.", bundle: .module)) }
    public static var noAnswer: Self { Self(reason: String(localized: "Chief hasn't finished this widget yet.", bundle: .module)) }
}
