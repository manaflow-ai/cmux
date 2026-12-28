public import CmuxNextCompat
public import Foundation

/// Turns design mode's page messages into composer cards for one tab, remembering which
/// highlights it already sent so a snapshot that only scrolled sends nothing.
///
/// The messages are the ones classic's `BrowserDesignModeRuntime.js` posts to
/// `cmuxDesignMode`: `{type: "snapshot", snapshot: {selections: [...]}}` after every change.
/// A highlight is keyed by its first selector (a drawn region by `@annotation(<id>)`); one that
/// leaves the snapshot is forgotten, so highlighting it again sends it again under the same id.
///
/// ```swift
/// var cards = BrowserDesignModeCards()
/// for card in cards.receive(message, pageURL: tab.state.url) { send(card) }
/// ```
public nonisolated struct BrowserDesignModeCards: Sendable {
    private static let leadingNumberRegex = try? NSRegularExpression(pattern: "^\\d+\\.\\s*")
    private static let variationSelectorRegex = try? NSRegularExpression(pattern: #"data-testid="cmux-variation-(\d+)(-title)?""#)
    /// Per pick key the latest snapshot holds: its card id and what its card says that can change
    /// (the edits, the comment and the pin's number), so a change of any of them replaces the card.
    private var sent: [String: Sent] = [:]

    private struct Sent: Sendable, Equatable {
        var id: String
        var edits: String
        var comment: String
        var number: Int
        /// The card as last sent, for Send to agent (``card(at:)``).
        var card: BrowserDesignModeCard
    }

    public init() {}

    /// The cards for highlights in `message` (`{type: "snapshot", snapshot}`) not sent before, and
    /// for highlights whose edits changed.
    /// - Parameters:
    ///   - message: One page message as JSON.
    ///   - pageURL: The tab's page, named on each card.
    /// - Returns: Cards in highlight order; none for any other message.
    public mutating func receive(_ message: Data, pageURL: URL?) -> [BrowserDesignModeCard] {
        change(message, pageURL: pageURL).cards
    }

    /// What `message` changed: new cards, cards whose edits changed (same id, so the chip is
    /// replaced), and the ids of cards whose highlight left the page. The page's edits (style and
    /// text, `edits` and `css_diff`) belong to its selected element, the last selection.
    public mutating func change(_ message: Data, pageURL: URL?) -> BrowserDesignModeChange {
        guard let body = Self.object(message), body["type"] as? String == "snapshot",
              let snapshot = body["snapshot"] as? [String: Any] else { return BrowserDesignModeChange(cards: [], removed: []) }
        let selections = ((snapshot["selections"] as? [[String: Any]]) ?? []).filter {
            ($0["selector"] as? String).map { !$0.isEmpty } ?? false
        }
        let edits = Self.editsText(snapshot)
        var next: [String: Sent] = [:]
        var cards: [BrowserDesignModeCard] = []
        for (index, selection) in selections.enumerated() {
            guard let key = selection["selector"] as? String else { continue }
            let selected = index == selections.count - 1
            let old = sent[key]
            // An element no longer selected keeps the edits it was sent with.
            let mine = selected ? edits : (old?.edits ?? "")
            let comment = ((selection["comment"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let number = (selection["number"] as? NSNumber)?.intValue ?? index + 1
            if let old, old.edits == mine, old.comment == comment, old.number == number {
                next[key] = old
                continue
            }
            let card = Self.card(selection, key: key, pageURL: pageURL, edits: mine, comment: comment, number: number)
            next[key] = Sent(id: card.id, edits: mine, comment: comment, number: number, card: card)
            cards.append(card)
        }
        let removed = sent.filter { next[$0.key] == nil }.map(\.value.id).sorted()
        sent = next
        return BrowserDesignModeChange(cards: cards, removed: removed)
    }

    /// The page selector of card `id` (to take its pick off the page when the chat lets it go),
    /// nil for a card this tab does not hold.
    public func selector(of id: String) -> String? {
        sent.first { $0.value.id == id }?.key
    }

    /// The card the latest snapshot holds for the pick at `selector`; nil for one this tab does not hold.
    public func card(at selector: String) -> BrowserDesignModeCard? {
        sent[selector]?.card
    }

    /// What a pick's thread asks of the app (comment threads, `diff-comments-threads-v1`): the page posts
    /// `{type: "send_requested", selector}` for Command-Return in a pick's bubble, and
    /// `{type: "thread_resolve", selector}` for its thread card's Resolve, each only for a real key
    /// or click. Nil for any other message.
    public static func threadRequest(_ message: Data) -> BrowserDesignModeThreadRequest? {
        guard let body = object(message), let selector = body["selector"] as? String, !selector.isEmpty else { return nil }
        switch body["type"] as? String {
        case "send_requested": return .send(selector: selector)
        case "thread_resolve": return .resolve(selector: selector)
        default: return nil
        }
    }

    /// The runtime call that completes a drawn region (`annotation_capture_requested`): cmux-next
    /// crops regions from its own page capture, so the stroke's bounds are the region. Nil for any
    /// other message.
    public static func captureCompletion(_ message: Data) -> String? {
        guard let body = object(message), body["type"] as? String == "annotation_capture_requested",
              let request = body["request"] as? [String: Any], let id = request["id"] as? String,
              let bounds = request["stroke_bounds"] as? [String: Any],
              let viewport = request["viewport"] as? [String: Any] else { return nil }
        let quoted = (try? JSONSerialization.data(withJSONObject: [id])).flatMap { String(data: $0, encoding: .utf8) }
            .map { String($0.dropFirst().dropLast()) } ?? "\"\""
        let values = [number(bounds["x"]), number(bounds["y"]), number(bounds["width"]), number(bounds["height"]),
                      number(request["scroll_x"]), number(request["scroll_y"]),
                      number(viewport["width"]), number(viewport["height"])]
        return "globalThis.__cmuxDesignMode?.completeAnnotationCapture(\(quoted), "
            + values.map { "\($0)" }.joined(separator: ", ") + "); true"
    }

    /// Every card the latest snapshot holds, in pin order: what Send delivers.
    public var all: [BrowserDesignModeCard] {
        sent.values.map(\.card).sorted { ($0.number, $0.id) < ($1.number, $1.id) }
    }

    /// What the dock's Send asks of the app: `{type: "send_all", target}` sends every pick to target
    /// `target` (nil: the default), `{type: "send_targets_requested"}` asks for the target list. Nil for
    /// any other message.
    public static func sendRequest(_ message: Data) -> BrowserDesignModeSendRequest? {
        guard let body = object(message) else { return nil }
        switch body["type"] as? String {
        case "send_all": return .send(target: (body["target"] as? String).flatMap { $0.isEmpty ? nil : $0 })
        case "send_targets_requested": return .targets
        default: return nil
        }
    }

    /// Forgets what was sent (a new document) without taking cards out.
    public mutating func reset() { sent = [:] }

    /// Forgets every card and returns their ids, to take them out (design mode turned off).
    public mutating func removeAll() -> [String] {
        defer { sent = [:] }
        return sent.values.map(\.id).sorted()
    }

    /// The edits as the agent reads them: the CSS diff, then each text change.
    private static func editsText(_ snapshot: [String: Any]) -> String {
        var lines: [String] = []
        if let css = snapshot["css_diff"] as? String, !css.isEmpty { lines.append(css) }
        for edit in (snapshot["edits"] as? [[String: Any]]) ?? [] where edit["kind"] as? String == "text" {
            let before = (edit["original_value"] as? String) ?? "", after = (edit["value"] as? String) ?? ""
            lines.append("Text changed from \"\(before)\" to \"\(after)\"")
        }
        return lines.joined(separator: "\n")
    }

    /// True for the page's `exit_requested` (Escape with nothing highlighted).
    public static func isExitRequest(_ message: Data) -> Bool {
        object(message)?["type"] as? String == "exit_requested"
    }

    private static func object(_ data: Data) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    private static func card(_ selection: [String: Any], key: String, pageURL: URL?, edits: String,
                             comment: String, number: Int) -> BrowserDesignModeCard {
        let tag = (selection["tag_name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "element"
        let host = pageURL.map { $0.isFileURL ? $0.lastPathComponent : ($0.host() ?? $0.absoluteString) } ?? ""
        let bounds = selection["bounds"] as? [String: Any]
        let viewport = selection["viewport"] as? [String: Any]
        let picked = pickedVariation(selection, key: key)
        var text = agentText(selection, key: key, tag: tag, pageURL: pageURL, comment: comment, number: number)
        if !edits.isEmpty { text += "\nEdits made in design mode:\n" + edits }
        if let picked {
            let title = ((selection["text_content"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let stripped = Self.leadingNumberRegex?.stringByReplacingMatches(in: title, range: NSRange(title.startIndex..., in: title), withTemplate: "") ?? title
            text = "Picked design variation \(picked)" + (stripped.isEmpty ? "" : ": \(stripped)") + "\n\n" + text
        }
        return BrowserDesignModeCard(
            id: BrowserDesignModeCard.id(selector: key, pageURL: pageURL),
            name: Strings.designModeCardName(number: number, comment: comment, tag: tag, host: host),
            text: text,
            bounds: CGRect(x: Self.number(bounds?["x"]), y: Self.number(bounds?["y"]),
                           width: Self.number(bounds?["width"]), height: Self.number(bounds?["height"])),
            viewportWidth: Self.number(viewport?["width"]),
            pickedVariation: picked,
            comment: comment,
            number: number,
            selector: key,
            quote: String(((selection["text_content"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines).prefix(1000))
        )
    }

    /// The variation a gallery tile names (`data-testid="cmux-variation-<n>"`, or its caption's
    /// `cmux-variation-<n>-title`, scripts/cmux-next/design-variations.py); nil for other elements.
    private static func pickedVariation(_ selection: [String: Any], key: String) -> Int? {
        let selectors = [key] + ((selection["selectors"] as? [String]) ?? [])
        for selector in selectors {
            guard let match = Self.variationSelectorRegex?.firstMatch(in: selector, range: NSRange(selector.startIndex..., in: selector)),
                  let numberRange = Range(match.range(at: 1), in: selector) else { continue }
            return Int(selector[numberRange])
        }
        return nil
    }

    /// What the agent reads. Plain English on purpose: it is prompt text for the agent, not UI. The
    /// pick's number (its pin on the page) and the person's comment come first, so several picks
    /// sent together read as a numbered list of asks.
    private static func agentText(_ selection: [String: Any], key: String, tag: String, pageURL: URL?,
                                  comment: String, number: Int) -> String {
        var lines = ["Design mode highlight from the cmux browser.", "Pick: \(number)"]
        if !comment.isEmpty { lines.append("Comment: \(comment)") }
        if let pageURL { lines.append("Page: \(pageURL.absoluteString)") }
        lines.append("Element: <\(tag)>")
        lines.append("Selector: \(key)")
        let selectors = (selection["selectors"] as? [String]) ?? []
        if selectors.count > 1 { lines.append("Other selectors: " + selectors.dropFirst().joined(separator: " | ")) }
        if let xpath = selection["xpath"] as? String, !xpath.isEmpty { lines.append("XPath: \(xpath)") }
        if let components = selection["react_components"] as? [String], !components.isEmpty {
            lines.append("React components: " + components.joined(separator: " > "))
        }
        if let source = selection["source_location"] as? [String: Any],
           let file = source["file"] as? String, let line = source["line"] {
            let column = (source["column"] as? NSNumber).map { ":\($0.intValue)" } ?? ""
            lines.append("Component source: \(file):\(line)\(column)")
        } else {
            lines.append("Component source: unavailable")
        }
        if let text = selection["text_content"] as? String, !text.isEmpty { lines.append("Text: \(text)") }
        if let styles = selection["computed_styles"] as? [String: Any], !styles.isEmpty {
            lines.append("Computed styles:")
            for name in styles.keys.sorted() { lines.append("  \(name): \(styles[name].map { "\($0)" } ?? "")") }
        }
        if let snippet = selection["dom_snippet"] as? String, !snippet.isEmpty {
            lines.append("HTML:")
            lines.append(snippet)
        }
        return lines.joined(separator: "\n")
    }

    private static func number(_ value: Any?) -> Double {
        (value as? NSNumber)?.doubleValue ?? 0
    }
}

/// A pick's thread request from the page (``BrowserDesignModeCards/threadRequest(_:)``).
public nonisolated enum BrowserDesignModeThreadRequest: Sendable, Equatable {
    /// Command-Return in the pick's bubble: send it to the agent as a comment thread.
    case send(selector: String)
    /// The thread card's Resolve: the thread is done.
    case resolve(selector: String)
}

/// The dock's Send request from the page (``BrowserDesignModeCards/sendRequest(_:)``).
public nonisolated enum BrowserDesignModeSendRequest: Sendable, Equatable {
    /// Send (or Command-Return): every pick to `target`, an id from the list the app gave; nil for the default.
    case send(target: String?)
    /// The caret's menu opened: the app gives the targets again (panes come and go).
    case targets
}
