public import CmuxNextSettings
public import Foundation

/// The web engine that shows a page.
public nonisolated enum PageHostEngine: String, Sendable {
    case webKit = "webkit"
    case cef
}

/// One message from a page, as the engine saw it. The engine fills the frame facts from its own
/// state, never from the page's payload, so the trust check can rely on them.
public struct PageHostMessage {
    /// The URL of the document that sent the message.
    public var frameURL: URL?
    /// True when the sender is the page's top-level document.
    public var isMainFrame: Bool
    private var rawBody: Any?
    /// The envelope, JSON-compatible. Materialized lazily from ``json`` when the bridge built
    /// the message directly from UTF-8 JSON without a Foundation object graph.
    public var body: Any {
        get { rawBody ?? json?.foundationObject ?? NSNull() }
        set { rawBody = newValue }
    }
    /// The envelope as a ``JSONValue`` when the engine bridge made it off the main actor (Chromium parses
    /// each binding call off it); nil when the main actor converts ``body`` (a WebKit message is a
    /// non-Sendable object graph that only the main actor may read).
    public var json: JSONValue?

    public init(frameURL: URL?, isMainFrame: Bool, body: Any, json: JSONValue? = nil) {
        self.frameURL = frameURL
        self.isMainFrame = isMainFrame
        self.rawBody = body
        self.json = json
    }

    public init(frameURL: URL?, isMainFrame: Bool, json: JSONValue) {
        self.frameURL = frameURL
        self.isMainFrame = isMainFrame
        self.rawBody = nil
        self.json = json
    }
}

/// Answers one page message with the reply (a JSON-compatible object, or nil for none).
public typealias PageHostHandler = @MainActor (PageHostMessage) async -> Any?

/// The engine bridge of a page. Same shape as the agent pane's `PaneHostBridge` (branch
/// feat-cmux-next-pane-cef-bridge), so a CEF host implements it with the DevTools-protocol
/// binding: it carries page messages to native code and runs native pushes in the page.
/// It never handles keys: keys go through the app's one key dispatcher.
///
/// The page sees the same API on every engine:
/// `window.webkit.messageHandlers.cmuxPage.postMessage(envelope)` resolving to the reply, and
/// `window.__cmuxPageReceive(envelope)` for pushes.
@MainActor public protocol PageHostBridge: AnyObject {
    var engine: PageHostEngine { get }
    /// Starts sending page messages to `handler`. Call before the page loads.
    func install(_ handler: @escaping PageHostHandler)
    /// Runs `script` in the page's main frame, page world. Fire and forget.
    func evaluate(_ script: String)
    /// Delivers one router envelope, given as its JSON text (``PageRouter/receiveText(_:)``), to
    /// `window.__cmuxPageReceive`, in order with ``evaluate(_:)``. Fire and forget.
    func receive(_ envelopeText: String)
    /// Runs `body` in the page's main frame, page world, with `text` as its string parameter
    /// `name`, in order with ``evaluate(_:)``. Fire and forget. For a push sent at a steady rate:
    /// WebKit runs the one fixed `body` with the text as an argument, never a new script text per push.
    func evaluate(_ body: String, argument name: String, text: String)
    /// Stops answering; pending messages get no reply.
    func uninstall()
}

extension PageHostBridge {
    /// The envelope as one script text; WebKit overrides it with a fixed body (``PageRouter/receiveBody``).
    public func receive(_ envelopeText: String) {
        evaluate(PageRouter.receiveScript(text: envelopeText))
    }

    /// `body` in a function of `name`, called with `text` as a JSON string literal.
    public func evaluate(_ body: String, argument name: String, text: String) {
        var script = "((\(name)) => { \(body) })("
        JSONValue.string(text).appendCompactText(to: &script)
        script += ");"
        evaluate(script)
    }
}
