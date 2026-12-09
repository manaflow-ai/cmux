public import CmuxNextSettings
public import Foundation

/// Browser design mode picks as agent chat annotations (Lucas, 2026-12-04: each pin goes in as an
/// annotation in the same chip). Each pick is a `put` to its chat (``ViewerAnnotationRelay``) with a
/// `where` of kind `browser` (webviews annotationModel.ts `BrowserWhere`); the chats' list of the
/// tab's picks comes back, so each pin shows its number in the chat, and a pick the chat let go of
/// (its annotation removed or sent) leaves the page.
@MainActor
public final class BrowserPickAnnotations {
    /// The longest element description (`where.details`: selectors, styles, HTML) one pick sends.
    public static let maximumDetails = 12 * 1024
    /// The largest element crop one pick sends (PNG bytes); a larger one goes without its crop.
    public static let maximumCrop = 512 * 1024

    private weak var relay: ViewerAnnotationRelay?
    /// Per followed tab key: its stop, and the ids a chat has echoed, so only a pick that was in a
    /// chat and left it is released.
    private var tabs: [String: (stop: () -> Void, echoed: Set<String>)] = [:]

    public init(relay: ViewerAnnotationRelay?) { self.relay = relay }

    /// One pick as its chat annotation; `false` when no live chat of `session` takes it.
    /// - Parameters:
    ///   - id: The pick's card id (stable for its element on its page).
    ///   - quote: The element's text; ``text(quote:selector:name:)`` picks a stand-in when it is empty.
    ///   - details: What the agent reads of the element, cut to ``maximumDetails``.
    ///   - png: The element's crop: the chat's chip shows it and sends it after the prompt's text.
    public func put(id: String, quote: String, name: String, comment: String, details: String, selector: String,
                    url: URL?, png: Data?, tab: String, session: String?) -> Bool {
        change("put", id: id, quote: quote, name: name, comment: comment, details: details, selector: selector,
               url: url, png: png, tab: tab, session: session, with: [])
    }

    /// One pick sent at once to chat `session`, with the picks `with` (ids ``put(id:quote:name:comment:details:selector:url:png:tab:session:)``
    /// put there just before) in one message: the dock's Send. `false` when no live chat of `session` takes it.
    public func send(id: String, quote: String, name: String, comment: String, details: String, selector: String,
                     url: URL?, png: Data?, tab: String, session: String?, with others: [String]) -> Bool {
        change("send", id: id, quote: quote, name: name, comment: comment, details: details, selector: selector,
               url: url, png: png, tab: tab, session: session, with: others)
    }

    private func change(_ op: String, id: String, quote: String, name: String, comment: String, details: String, selector: String,
                        url: URL?, png: Data?, tab: String, session: String?, with others: [String]) -> Bool {
        guard let relay, let session, !session.isEmpty else { return false }
        let text = String(Self.text(quote: quote, selector: selector, name: name).prefix(ViewerAnnotationRelay.maximumText))
        var annotation: [String: JSONValue] = [
            "id": .string(id), "text": .string(text),
            "source": ["messageId": .string("browser:\(tab)"), "startOffset": 0, "endOffset": 0],
            "where": ["kind": "browser", "tab": .string(tab), "url": .string(url?.absoluteString ?? "about:blank"),
                      "selector": .string(selector), "details": .string(String(details.prefix(Self.maximumDetails)))],
        ]
        if let png, !png.isEmpty, png.count <= Self.maximumCrop {
            annotation["image"] = ["mimeType": "image/png", "data": .string(png.base64EncodedString())]
        }
        if !comment.isEmpty { annotation["annotation"] = .string(String(comment.prefix(ViewerAnnotationRelay.maximumText))) }
        var change: [String: JSONValue] = ["op": .string(op), "annotation": .object(annotation)]
        if !others.isEmpty { change["with"] = .array(others.map { .string($0) }) }
        return relay.annotate(.object(change), scope: .browser(tab: tab), owner: .session(session))
    }

    /// The annotation's words: the element's text, else its selector (an icon or an image has no
    /// text; the card's name repeats the pin number and the comment), else the name (a drawn region).
    static func text(quote: String, selector: String, name: String) -> String {
        let quote = quote.trimmingCharacters(in: .whitespacesAndNewlines), selector = selector.trimmingCharacters(in: .whitespacesAndNewlines)
        return !quote.isEmpty ? quote : !selector.isEmpty ? selector : name
    }

    /// Takes pick `id` out of the chat that holds it (the pick left the page).
    public func remove(id: String, tab: String) {
        _ = relay?.annotate(["op": "remove", "id": .string(id)], scope: .browser(tab: tab), owner: nil)
    }

    /// Follows tab `key`'s picks in the chats until ``stop(tab:)``: `numbers` gets each pick's chat
    /// number by selector after each change, and `released` the ids of picks a chat let go of.
    public func follow(tab key: String, numbers: @escaping @MainActor ([String: Int]) -> Void,
                       released: @escaping @MainActor ([String]) -> Void) {
        stop(tab: key)
        guard let relay else { return }
        tabs[key] = ({}, [])
        let stop = relay.listen(scope: { .browser(tab: key) }) { [weak self] value in
            let list = value["annotations"]?.arrayValue ?? []
            let ids = Set(list.compactMap { $0["id"]?.stringValue })
            let left = (self?.tabs[key]?.echoed ?? []).subtracting(ids)
            self?.tabs[key]?.echoed = ids
            numbers(Self.numbers(in: list))
            if !left.isEmpty { released(left.sorted()) }
        }
        if tabs[key] != nil { tabs[key]?.stop = stop } else { stop() }
    }

    /// Stops following tab `key`.
    public func stop(tab key: String) {
        tabs.removeValue(forKey: key)?.stop()
    }

    /// Each pick's chat number by its selector, in a chat's reported list.
    static func numbers(in list: [JSONValue]) -> [String: Int] {
        var numbers: [String: Int] = [:]
        for item in list {
            guard let selector = item["where"]?["selector"]?.stringValue, let number = item["number"]?.intValue else { continue }
            numbers[selector] = number
        }
        return numbers
    }
}
