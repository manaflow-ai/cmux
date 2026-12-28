import Foundation

/// The frames the agent pane may send to acpmux through the host's socket (``AgentPaneTransport``).
/// Default deny: a method not listed here never reaches the daemon.
///
/// The list is exactly what the pane sends today over its connection with the app's native git
/// route, read from `webviews/src/agent-session/acpmux`: every `this.request(...)` and raw
/// `socket.send` in `direct.ts`, plus `handoff/protocol.ts` `HANDOFF_OPS`,
/// `permissions/protocol.ts` `PERMISSION_GROUP_OPS`, `operations.ts` `FORK_OP` and `direct.ts`
/// `PREWARM_METHOD`. Not listed: `git.diff`, `git.status`, `git.checkpoint.diff` and
/// `file.search`, which go to the socket only in mock mode (`gitRoute == "daemon"`, an in-page
/// daemon that never uses this transport); the app sends them to the host bridge instead.
/// The pane sends no JSON-RPC responses, so a frame without a method is refused too.
/// Review: the protocol/origin lead (ad349). Changing the list needs that review.
///
/// The tables (`requests`, `notifications`, the scope tables, `gestureRules`, `settingMethods`,
/// `knownParams`, `replyShapedMethods`) are generated from cmux-tui/crates/cmux-agent-pane-policy/policy.json
/// at every build (AgentPanePolicyPlugin, scripts/cmux-next/gen-agent-pane-policy-swift.py): edit them there.
nonisolated enum AcpmuxPaneMethods {
    /// The first frame of every connection, and only the first.
    public static let initialize = "initialize"

    /// The top-level keys of a page frame (direct.ts sends no others).
    static let frameKeys: Set<String> = ["jsonrpc", "id", "method", "params"]

    /// Longest frame the page may send (a prompt with attachments is the largest).
    public static let maximumFrameBytes = 32 << 20

    /// What the relay does with one page frame.
    public nonisolated enum Decision: Equatable, Sendable {
        /// Send `text` (the first frame with the LocalApp token added when there is one).
        case send(String)
        /// Refuse it. `requestID` is the JSON-RPC id of a refused request (its raw JSON), so the
        /// relay can answer it with an error frame instead of leaving the page waiting. `detail`:
        /// which rule the frame broke (``paramsRuleViolation(_:modeFields:)``), for the log and the
        /// refusal's `data.detail`.
        case refuse(AgentPaneTransportError, method: String?, requestID: String?, detail: String? = nil)
    }

    /// The decision for `text`, the page's `isFirst` frame or a later one.
    public static func decide(_ text: String, isFirst: Bool, localAppToken: String?) -> Decision {
        switch decideFrame(text, isFirst: isFirst) {
        case .failure(let refusal): return refusal.decision
        case .success(let page):
            guard isFirst, let localAppToken else { return .send(text) }
            let object = withLocalAppToken(page, localAppToken)
            guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.withoutEscapingSlashes]) else {
                return .refuse(.invalidFrame, method: object["method"] as? String, requestID: object["id"].flatMap(rawID))
            }
            return .send(String(decoding: data, as: UTF8.self))
        }
    }

    /// A refused page frame, as an error value.
    public nonisolated struct Refusal: Error, Sendable {
        public var decision: Decision
    }

    /// The one parse of a page frame that every rule reads (ad349): the duplicate check before it,
    /// then the allowlist and C1. The rules read the page's own frame; the LocalApp token goes into
    /// the first frame after them (``withLocalAppToken(_:_:)``).
    static func decideFrame(_ text: String, isFirst: Bool) -> Result<[String: Any], Refusal> {
        func refuse(_ error: AgentPaneTransportError, _ method: String?, _ id: String?) -> Result<[String: Any], Refusal> {
            .failure(Refusal(decision: .refuse(error, method: method, requestID: id)))
        }
        guard text.utf8.count <= maximumFrameBytes else { return refuse(.frameTooLarge, nil, nil) }
        // Before any parse: Foundation would keep one of two duplicate keys, the daemon the other.
        switch AcpmuxJSONKeys.verdict(text) {
        case .clean: break
        case .malformed: return refuse(.invalidFrame, nil, nil)
        case .duplicate:
            let (method, id) = identity(text)
            return refuse(.duplicateKey, method, id)
        }
        guard let object = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any],
              object["jsonrpc"] as? String == "2.0" else { return refuse(.invalidFrame, nil, nil) }
        let id = object["id"].flatMap(rawID)
        // Only the keys the pane sends (cx-6o0): a `result` or `error` would make a request read as
        // a response, and the daemon might act on any other key it knows.
        guard Set(object.keys).isSubset(of: frameKeys) else { return refuse(.invalidFrame, object["method"] as? String, id) }
        guard let method = object["method"] as? String else { return refuse(.methodRefused, nil, nil) }
        // C1: no page frame may make the harness spawn a command.
        if let params = object["params"], carriesServers(params) { return refuse(.mcpServersRefused, method, id) }
        if isFirst {
            guard method == initialize, id != nil else { return refuse(.firstFrameNotInitialize, method, id) }
            return .success(object)
        }
        let allowed = id == nil ? notifications.contains(method) : requests.contains(method)
        return allowed ? .success(object) : refuse(.methodRefused, method, id)
    }

    /// The first frame with the LocalApp token in `_meta.acpmux` (the host's own token; the page
    /// never sees it). Any `personKey` the page put there is removed: the key never crosses the
    /// socket (cx-fcaq); the host proves it after this frame (``AgentPaneTransport``).
    static func withLocalAppToken(_ object: [String: Any], _ token: String) -> [String: Any] {
        var object = object
        var params = object["params"] as? [String: Any] ?? [:]
        var meta = params["_meta"] as? [String: Any] ?? [:]
        var acpmux = meta["acpmux"] as? [String: Any] ?? [:]
        acpmux["localAppToken"] = token
        acpmux["personKey"] = nil
        meta["acpmux"] = acpmux
        params["_meta"] = meta
        object["params"] = params
        return object
    }

    /// The error frame that answers a refused request, as the daemon would answer an unknown one.
    /// `rootRequested` stays in the frame the Rust policy shares; this host no longer offers to add
    /// a refused folder as a root, so it never sets it. `detail`: acpmux's own reason (a refused
    /// Enable harness prompt), shown by the page; `reason`: why, as a code the page words.
    public static func refusal(requestID: String, error: AgentPaneTransportError, method: String?, rootRequested: Bool = false,
                               detail: String? = nil, reason: String? = nil) -> String {
        var data: [String: Any] = ["code": error.rawValue, "origin": "native"]
        if let method { data["method"] = method }
        if let detail, !detail.isEmpty { data["detail"] = String(detail.prefix(1000)) }
        if let reason { data["reason"] = reason }
        if rootRequested { data["rootRequested"] = true }
        let body: [String: Any] = ["code": -32601, "message": "Refused by the cmux host", "data": data]
        let encoded = (try? JSONSerialization.data(withJSONObject: body)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
        return #"{"jsonrpc":"2.0","id":"# + requestID + #","error":"# + encoded + "}"
    }

    /// The frames that GRANT something and so need a fresh user gesture (ad349). One switch per
    /// method; a local deny or revoke needs none. Peer trust writes always need one.
    public nonisolated enum GestureRule: Sendable {
        /// Every frame of the method (the user pressed send, picked a mode or an option).
        case always
        /// Every peer `acp.trust.set`, or a local set with a level other than `untrusted` or `unknown`.
        case whenTrusting
        /// `_acpmux/permission_respond` whose option is not a known deny.
        case whenOptionAllows
        /// `_acpmux/permission_group_respond` whose `decision` is not `deny`.
        case whenDecisionAllows
        /// A frame that carries a `prompt` (`/side <prompt>`: its side chat runs a turn).
        case whenPrompting
    }

    /// Whether a granting frame of `method` may use the current gesture: a permission allow needs
    /// the person's fresh click or permission shortcut, never a typing gesture (cx-ocdz).
    @MainActor static func answerAllowed(_ method: String?, _ gestures: AgentPaneUserGestures) -> Bool {
        // A preset approval lets agents start chats with no prompts from then on: a click, never typing.
        let answers = method == "_acpmux/permission_respond" || method == "_acpmux/permission_group_respond"
            || method == "_acpmux/plan/build" || method == "_acpmux/presets"
            || method == "_acpmux/customize_run"
        return !answers || gestures.hasFreshAnswerGesture
    }

    /// Whether `text` (a page frame the allowlist passed) grants and needs a gesture.
    /// Parsed every time: a substring test would miss an escaped method name.
    public static func needsGesture(_ text: String, options: AcpmuxPermissionOptions) -> Bool {
        needsGesture((try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any], options: options)
    }

    static func needsGesture(_ object: [String: Any]?, options: AcpmuxPermissionOptions) -> Bool {
        guard let object, let method = object["method"] as? String, let rule = gestureRules[method] else { return false }
        let params = object["params"] as? [String: Any] ?? [:]
        switch rule {
        case .always:
            return true
        case .whenTrusting:
            if params["peer"] != nil { return true }
            let level = params["level"] as? String
            return level != "untrusted" && level != "unknown"
        case .whenOptionAllows:
            guard let permission = params["permissionId"] as? String, let option = params["optionId"] as? String else { return true }
            return !options.isDeny(permissionId: permission, optionId: option)
        case .whenDecisionAllows:
            return params["decision"] as? String != "deny"
        case .whenPrompting:
            return params["prompt"] != nil
        }
    }

    /// Where a frame carries the ticket of a gesture reserved at its pick (`params._meta.cmuxGesture`).
    public static let gestureTicketKey = "cmuxGesture"

    /// Strip untrusted block metadata at every depth, retaining only a top-level upload reference.
    /// The daemon validates that the finished upload belongs to this chat. Request params._meta
    /// stays; nil means the frame is unchanged.
    static func strippingPromptMeta(_ object: [String: Any]?) -> [String: Any]? {
        guard var object, object["method"] as? String == "session/prompt", var params = object["params"] as? [String: Any],
              let prompt = params["prompt"] as? [Any] else { return nil }
        var stripped = false
        func strip(_ value: Any, acceptsUpload: Bool = false) -> Any {
            if var dictionary = value as? [String: Any] {
                let upload = acceptsUpload ? promptUploadMeta(dictionary) : nil
                if dictionary.removeValue(forKey: "_meta") != nil { stripped = true }
                for (key, child) in dictionary where child is [String: Any] || child is [Any] { dictionary[key] = strip(child) }
                if let upload { dictionary["_meta"] = upload }
                return dictionary
            }
            if let list = value as? [Any] { return list.map { strip($0) } }
            return value
        }
        let blocks = prompt.map { strip($0, acceptsUpload: true) }
        guard stripped else { return nil }
        params["prompt"] = blocks
        object["params"] = params
        return object
    }

    /// A frame's method and raw JSON-RPC id, for a refusal.
    static func identity(_ text: String) -> (method: String?, id: String?) {
        guard let object = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any] else { return (nil, nil) }
        return (object["method"] as? String, object["id"].flatMap(rawID))
    }

    /// The key whose entries ({command, args, env}) a harness spawns.
    public static let serversKey = "mcpServers"

    /// Whether `value` holds a non-empty `mcpServers` (or one that is not a list) at any depth.
    static func carriesServers(_ value: Any) -> Bool {
        if let object = value as? [String: Any] {
            for (key, inner) in object {
                if key == serversKey {
                    guard let list = inner as? [Any], list.isEmpty else { return true }
                } else if carriesServers(inner) {
                    return true
                }
            }
        } else if let list = value as? [Any] {
            return list.contains(where: carriesServers)
        }
        return false
    }

    /// A JSON-RPC id (number or string) as raw JSON.
    static func rawID(_ value: Any) -> String? {
        if let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() { return number.stringValue }
        if let string = value as? String { return encodeJSONString(string) }
        return nil
    }

    private static let hexDigits: [UInt8] = Array("0123456789abcdef".utf8)

    private static func encodeJSONString(_ string: String) -> String {
        var string = string
        return string.withUTF8 { bytes in
            let n = bytes.count
            guard let base = bytes.baseAddress else { return "\"\"" }
            var firstEscape = -1
            for i in 0..<n {
                let b = base[i]
                if b < 0x20 || b == 0x22 || b == 0x2F || b == 0x5C {
                    firstEscape = i
                    break
                }
            }
            if firstEscape < 0 {
                return String(unsafeUninitializedCapacity: n + 2) { dst in
                    guard let out = dst.baseAddress else { return 0 }
                    out[0] = 0x22
                    if n > 0 { (out + 1).initialize(from: base, count: n) }
                    out[n + 1] = 0x22
                    return n + 2
                }
            }
            var out: [UInt8] = []
            out.reserveCapacity(n + 8)
            out.append(0x22)
            var chunkStart = 0
            for i in firstEscape..<n {
                let b = base[i]
                if b >= 0x20 && b != 0x22 && b != 0x2F && b != 0x5C { continue }
                if i > chunkStart { out.append(contentsOf: UnsafeBufferPointer(start: base + chunkStart, count: i - chunkStart)) }
                out.append(0x5C)
                switch b {
                case 0x22, 0x2F, 0x5C: out.append(b)
                case 0x08: out.append(0x62)
                case 0x09: out.append(0x74)
                case 0x0A: out.append(0x6E)
                case 0x0C: out.append(0x66)
                case 0x0D: out.append(0x72)
                default:
                    out.append(0x75); out.append(0x30); out.append(0x30)
                    out.append(hexDigits[Int(b >> 4)])
                    out.append(hexDigits[Int(b & 0x0F)])
                }
                chunkStart = i + 1
            }
            if chunkStart < n { out.append(contentsOf: UnsafeBufferPointer(start: base + chunkStart, count: n - chunkStart)) }
            out.append(0x22)
            return String(decoding: out, as: UTF8.self)
        }
    }
}
