public import Foundation

/// The driver runner's protocol (cmux-next-ios/PhoneDriverRunner/PROTOCOL.md). Each request is a frame: a 4-byte
/// big-endian length and a JSON object with "cmd". Each reply is two frames: a JSON object with "ok" (and "error",
/// "code" when not ok) and a payload (empty, or a screenshot's bytes).
public struct PhoneDriverWire {
    public init() {}
    /// The phone-side port the runner listens on.
    public static let port: UInt16 = 47_391
    /// Replies larger than this are refused (a screenshot of the biggest display is about 6 MB).
    static let maxFrame = 64 << 20
    /// How long the Mac waits for the runner's reply to one request before it gives up on the runner. Every
    /// request the runner serves answers in well under a second; typing and gestures add their own length.
    public static let replyTimeout: TimeInterval = 15

    /// The reply timeout for `request`: `base`, plus a gesture's duration, plus a tenth of a second for each
    /// character typed or key repeated (the runner types about 60 a second).
    public static func timeout(for request: [String: Any], base: TimeInterval = replyTimeout) -> TimeInterval {
        var seconds = base + (request["seconds"] as? Double ?? 0) + (request["hold"] as? Double ?? 0)
        if let text = request["text"] as? String { seconds += Double(text.count) / 10 }
        if let count = request["repeat"] as? Int { seconds += Double(count) / 10 }
        return seconds
    }

    public static func frame(_ request: [String: Any]) throws -> Data {
        let json = try JSONSerialization.data(withJSONObject: request, options: [.sortedKeys])
        var data = Data(capacity: 4 + json.count)
        withUnsafeBytes(of: UInt32(json.count).bigEndian) { data.append(contentsOf: $0) }
        data.append(json)
        return data
    }

    static func length(_ header: Data) throws -> Int {
        guard header.count == 4 else { throw PhoneError.unreadable(what: "the iPhone driver's answer") }
        let length = header.reduce(0) { $0 << 8 | Int($1) }
        guard length <= maxFrame else { throw PhoneError.unreadable(what: "the iPhone driver's answer (too large)") }
        return length
    }

    /// Reads one reply from `socket`: the JSON object and the payload.
    static func readReply(_ socket: PhoneSocket) throws -> PhoneDriverReply {
        let json = try socket.read(exactly: try length(try socket.read(exactly: 4)))
        let payload = try socket.read(exactly: try length(try socket.read(exactly: 4)))
        return try PhoneDriverReply(json: json, payload: payload)
    }

    /// The request for one input in the interface's points, or nil when the runner does not do it (the driver
    /// answers ``PhoneError/unsupported(mode:what:)``).
    public static func request(for input: PhoneInput) -> [String: Any]? {
        switch input {
        case .tap(let p): ["cmd": "tap", "x": p.x, "y": p.y]
        case .doubleTap(let p): doubleTap(p)
        case .longPress(let p, let seconds): longPress(p, seconds: seconds)
        case .drag(let from, let to, let seconds, let hold): drag(from: from, to: to, seconds: seconds, hold: hold)
        case .key(let key, let modifiers, let count): self.key(key.rawValue, modifiers: modifiers.names, repeat: count)
        case .swipe(let from, let to, let seconds):
            ["cmd": "swipe", "from_x": from.x, "from_y": from.y, "to_x": to.x, "to_y": to.y, "seconds": seconds]
        case .text(let text): ["cmd": "type", "text": text]
        case .button(let button):
            switch button {
            case .home, .lock, .volumeUp, .volumeDown, .appSwitch: ["cmd": "button", "button": button.rawValue]
            case .siri, .back: nil
            }
        case .openURL(let url): ["cmd": "openURL", "url": url.absoluteString]
        case .launch(let bundle): ["cmd": "launch", "bundleId": bundle]
        case .pasteboard, .appearance, .location, .locale, .install, .softwareKeyboard: nil
        }
    }

    /// Double tap, long press, drag and keys: the inputs iPhone Use adds (PhoneInput gains them on the app side).
    public static func doubleTap(_ p: PhonePoint) -> [String: Any] { ["cmd": "doubleTap", "x": p.x, "y": p.y] }
    public static func longPress(_ p: PhonePoint, seconds: Double) -> [String: Any] {
        ["cmd": "longPress", "x": p.x, "y": p.y, "seconds": seconds]
    }
    public static func drag(from: PhonePoint, to: PhonePoint, seconds: Double, hold: Double) -> [String: Any] {
        ["cmd": "drag", "from_x": from.x, "from_y": from.y, "to_x": to.x, "to_y": to.y, "seconds": seconds, "hold": hold]
    }
    /// `key`: return, delete, escape, tab, space, up, down, left, right, home, end, or one character.
    /// `modifiers`: shift, control, option, command.
    public static func key(_ key: String, modifiers: [String] = [], repeat count: Int = 1) -> [String: Any] {
        ["cmd": "key", "key": key, "modifiers": modifiers, "repeat": max(count, 1)]
    }

    /// The runner's tree node (frame as [x, y, width, height] in points) as a ``PhoneElement``.
    public static func element(_ node: [String: Any]) -> PhoneElement {
        let frame = (node["frame"] as? [NSNumber])?.map(\.doubleValue) ?? []
        return PhoneElement(
            role: node["type"] as? String ?? "Other",
            label: node["label"] as? String ?? "",
            identifier: node["identifier"] as? String ?? "",
            value: node["value"] as? String ?? "",
            frame: frame.count == 4 ? PhoneRect(x: frame[0], y: frame[1], width: frame[2], height: frame[3])
                                    : PhoneRect(x: 0, y: 0, width: 0, height: 0),
            children: (node["children"] as? [[String: Any]] ?? []).map(element)
        )
    }
}

/// One reply from the runner: its JSON object (kept as bytes, so the reply crosses threads) and its payload.
public struct PhoneDriverReply: Sendable {
    public let json: Data
    public let payload: Data

    init(json: Data, payload: Data) throws {
        guard (try JSONSerialization.jsonObject(with: json)) is [String: Any] else {
            throw PhoneError.unreadable(what: "the iPhone driver's answer")
        }
        self.json = json
        self.payload = payload
    }

    public var fields: [String: Any] { (try? JSONSerialization.jsonObject(with: json)) as? [String: Any] ?? [:] }

    public var ok: Bool { fields["ok"] as? Bool == true }

    /// The reply, or the runner's refusal as an error (its "code": unauthorized, unsupported, bad_request, ...).
    func checked() throws -> PhoneDriverReply {
        let fields = fields
        guard fields["ok"] as? Bool == true else {
            throw PhoneDriverError.refused(code: fields["code"] as? String ?? "failed", message: fields["error"] as? String ?? "")
        }
        return self
    }
}

public enum PhoneDriverError: Error, Sendable, Hashable, CustomStringConvertible {
    /// The runner answered not ok.
    case refused(code: String, message: String)
    /// The runner did not start or could not be reached; `step` is what the person should do (or nil).
    case notReachable(detail: String)

    public var description: String {
        switch self {
        case .refused(let code, let message): "the iPhone driver refused (\(code)): \(message)"
        case .notReachable(let detail): "the iPhone driver is not reachable: \(detail)"
        }
    }
}
