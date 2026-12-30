import CmuxNextCompat
import CmuxNextSettings
import Foundation

/// The JSON shapes ``ChromiumPageHostBridge`` reads and writes. Pure, so tests check each shape.
nonisolated struct ChromiumPageHostWire {
    /// A `Runtime.bindingCalled` event.
    struct BindingCall: Equatable {
        var name: String
        var payload: String
        var contextID: Int

        /// Nil unless `event` is a `Runtime.bindingCalled` message.
        init?(event: String) {
            guard DevToolsMessageHead(json: event).method == "Runtime.bindingCalled",
                  let root = try? JSONValue.parse(utf8: event),
                  case .object(let message) = root,
                  message["method"]?.stringValue == "Runtime.bindingCalled",
                  case .object(let params)? = message["params"],
                  let name = params["name"]?.stringValue,
                  let payload = params["payload"]?.stringValue,
                  let context = params["executionContextId"]?.intValue
            else { return nil }
            self.name = name
            self.payload = payload
            contextID = context
        }
    }

    /// The page script's payload: `{name, seq?, body}`.
    struct Message {
        var name: String
        /// Set for the replying handler.
        var seq: Int?
        private let bodyValue: JSONValue
        /// Lazily bridges ``bodyValue`` to Foundation objects only for fire-and-forget callers or tests;
        /// replying page calls read ``json`` directly without allocating `NSDictionary`/`NSArray` graphs.
        var body: Any { bodyValue.foundationObject }
        /// The replying handler's envelope as the router reads it, made here with the parse (off the main
        /// actor, ``ChromiumPageHostBridge``): the main actor converts nothing of a page call's payload.
        var json: JSONValue?

        init?(payload: String) {
            guard let root = try? JSONValue.parse(utf8: payload),
                  case .object(let object) = root,
                  let name = object["name"]?.stringValue,
                  let body = object["body"] else { return nil }
            let seq = object["seq"]?.intValue
            if let seq, seq <= 0 { return nil }
            self.name = name
            self.seq = seq
            self.bodyValue = body
            json = seq == nil ? nil : body
        }

        @MainActor func pageHostMessage(sender: Sender) -> PageHostMessage {
            if let json { return PageHostMessage(frameURL: sender.url, isMainFrame: sender.isTop, json: json) }
            return PageHostMessage(frameURL: sender.url, isMainFrame: sender.isTop, body: body, json: nil)
        }
    }

    /// What the bridge asks a context to learn who sent its messages (``Sender``).
    static let senderExpression = "[location.href, window === window.top]"

    /// The `Runtime.evaluate` result of `[location.href, window === window.top]`.
    struct Sender: Equatable {
        var url: URL?
        var isTop: Bool

        init(url: URL?, isTop: Bool) {
            self.url = url
            self.isTop = isTop
        }

        init?(evaluation json: String) {
            guard let object = ChromiumPageHostWire.object(json), object["exceptionDetails"] == nil,
                  let result = object["result"] as? [String: Any],
                  let value = result["value"] as? [Any], value.count == 2,
                  let href = value[0] as? String, let isTop = value[1] as? Bool
            else { return nil }
            url = URL(string: href)
            self.isTop = isTop
        }
    }

    /// The document event a raw DevTools event means: a main-frame `Page.frameNavigated` is a
    /// committed document, `Page.loadEventFired` a finished one; nil for any other message.
    static func documentEvent(_ json: String) -> PageChromiumEvent? {
        let method = DevToolsMessageHead(json: json).method
        guard method == "Page.frameNavigated" || method == "Page.loadEventFired",
              let object = object(json), object["id"] == nil, let method = object["method"] as? String else { return nil }
        switch method {
        case "Page.loadEventFired":
            return .finished
        case "Page.frameNavigated":
            guard let params = object["params"] as? [String: Any], let frame = params["frame"] as? [String: Any],
                  frame["parentId"] == nil else { return nil }
            let fragment = frame["urlFragment"] as? String ?? ""
            return .committed((frame["url"] as? String).flatMap { URL(string: $0 + fragment) })
        default:
            return nil
        }
    }

    /// Whether a `Runtime.evaluate` result (by value) is the boolean `true`.
    static func evaluationIsTrue(_ json: String) -> Bool {
        guard let object = object(json), object["exceptionDetails"] == nil,
              let result = object["result"] as? [String: Any] else { return false }
        return result["value"] as? Bool == true
    }

    /// The string a `Runtime.evaluate` with `returnByValue` returned, nil for an exception or
    /// another type.
    static func evaluationString(_ json: String) -> String? {
        guard let object = object(json), object["exceptionDetails"] == nil,
              let result = object["result"] as? [String: Any] else { return nil }
        return result["value"] as? String
    }

    static func object(_ json: String) -> [String: Any]? {
        guard let data = json.data(using: .utf8) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    @inline(__always)
    private static func hexNibble(_ v: UInt8) -> UInt8 {
        v < 10 ? (0x30 &+ v) : (0x57 &+ v)
    }

    /// A JavaScript string literal (JSON is a subset of JavaScript), byte-compatible with
    /// `JSONSerialization.data(withJSONObject: [value])` without ObjC array/data bridging.
    static func jsonString(_ value: String) -> String {
        var copy = value
        return copy.withUTF8 { buf in
            let count = buf.count
            var extra = 0
            for b in buf {
                if b == 0x22 || b == 0x5C || b == 0x2F || b == 0x08 || b == 0x0C || b == 0x0A || b == 0x0D || b == 0x09 {
                    extra += 1
                } else if b < 0x20 {
                    extra += 5
                }
            }
            let total = count + extra + 2
            return String(unsafeUninitializedCapacity: total) { dst in
                dst[0] = 0x22 // '"'
                var w = 1
                if extra == 0 {
                    for i in 0..<count { dst[w] = buf[i]; w += 1 }
                } else {
                    for i in 0..<count {
                        let b = buf[i]
                        switch b {
                        case 0x22: dst[w] = 0x5C; dst[w + 1] = 0x22; w += 2
                        case 0x5C: dst[w] = 0x5C; dst[w + 1] = 0x5C; w += 2
                        case 0x2F: dst[w] = 0x5C; dst[w + 1] = 0x2F; w += 2
                        case 0x08: dst[w] = 0x5C; dst[w + 1] = 0x62; w += 2
                        case 0x0C: dst[w] = 0x5C; dst[w + 1] = 0x66; w += 2
                        case 0x0A: dst[w] = 0x5C; dst[w + 1] = 0x6E; w += 2
                        case 0x0D: dst[w] = 0x5C; dst[w + 1] = 0x72; w += 2
                        case 0x09: dst[w] = 0x5C; dst[w + 1] = 0x74; w += 2
                        case 0x00..<0x20:
                            dst[w] = 0x5C; dst[w + 1] = 0x75; dst[w + 2] = 0x30; dst[w + 3] = 0x30
                            dst[w + 4] = hexNibble(b >> 4); dst[w + 5] = hexNibble(b & 0x0F)
                            w += 6
                        default:
                            dst[w] = b; w += 1
                        }
                    }
                }
                dst[w] = 0x22
                return w + 1
            }
        }
    }

    /// The reply call: the reply as JSON (`null` for none); a reply that is not JSON becomes the
    /// host's failure envelope, so the page's promise still settles.
    static func resolveExpression(seq: Int, reply: Any?) -> String {
        let value: String
        if let reply, !(reply is NSNull) {
            // `JSONSerialization` raises an Objective-C exception (it does not throw) for a value
            // that is not JSON, such as a `Date`: check first, wrapped in an array so a bare string
            // or number counts too.
            let invalid = #"{"ok":false,"error":{"code":"native.invalid_reply","userMessage":"Invalid reply"}}"#
            value = JSONSerialization.isValidJSONObject([reply])
                ? (try? JSONSerialization.data(withJSONObject: reply, options: [.fragmentsAllowed]))
                    .flatMap { String(data: $0, encoding: .utf8) } ?? invalid
                : invalid
        } else {
            value = "null"
        }
        return "globalThis.\(ChromiumPageHostBridge.resolveName)?.(\(seq), \(value));"
    }
}

extension ChromiumPageHostBridge {
    /// DevTools events after which a context number may name another document's context.
    nonisolated static func endsContexts(_ method: String?) -> Bool {
        method == "Page.frameNavigated" || method == "Runtime.executionContextsCleared" || method == "Runtime.executionContextDestroyed"
    }

    /// A binding call, parsed off the caller's actor.
    nonisolated enum ParsedCall {
        case call(ChromiumPageHostWire.Message, context: Int)
        case refused
        /// Another binding's call, or no binding call at all.
        case other
    }

    /// The parse makes its result and keeps no reference to it, so the result is `sending`.
    @concurrent
    nonisolated static func parse(_ json: String) async -> sending ParsedCall {
        guard let call = ChromiumPageHostWire.BindingCall(event: json), call.name == bindingName else { return .other }
        guard call.payload.utf8.count <= maximumPayloadBytes,
              let message = ChromiumPageHostWire.Message(payload: call.payload) else { return .refused }
        return .call(message, context: call.contextID)
    }
}
