import CmuxNextSettings

/// A reference to one object (`--target tab-group:g1`), in wire form.
public struct ControlTargetRef: Sendable, Hashable, CustomStringConvertible {
    /// Target kind as its CLI prefix (`workspace-group`).
    public var kind: String
    public var id: String

    public init(kind: String, id: String) {
        self.kind = kind
        self.id = id
    }

    public var description: String { "\(kind):\(id)" }

    var json: JSONValue { .object(["kind": .string(kind), "id": .string(id)]) }
}

/// A validated argument value.
public enum ControlValue: Sendable, Hashable {
    case string(String)
    case int(Int)
    case bool(Bool)
    case target(ControlTargetRef)

    var json: JSONValue {
        switch self {
        case .string(let value): .string(value)
        case .int(let value): JSONValue(value)
        case .bool(let value): .bool(value)
        case .target(let ref): .string(ref.description)
        }
    }
}

/// A tab id (`tab_…`), or the surface UUID the cmux CLI prints (the same 32 hex digits, with
/// dashes), as the tab id (`resources`, `agent.chat.perf`).
public func normalizedControlTabID(_ raw: String) -> String {
    guard !raw.hasPrefix("tab_") else { return raw }
    let utf8 = raw.utf8
    guard utf8.count >= 32 else { return raw }
    var out = [UInt8](repeating: 0, count: 36)
    out[0] = 0x74 // t
    out[1] = 0x61 // a
    out[2] = 0x62 // b
    out[3] = 0x5F // _
    var hexCount = 0
    for byte in utf8 {
        if byte == 0x2D { continue } // -
        if byte >= 0x80 {
            let hex = raw.replacingOccurrences(of: "-", with: "").lowercased()
            guard hex.count == 32, hex.allSatisfy(\.isHexDigit) else { return raw }
            return "tab_" + hex
        }
        let lowered: UInt8
        if (byte >= 0x30 && byte <= 0x39) || (byte >= 0x61 && byte <= 0x66) {
            lowered = byte
        } else if byte >= 0x41 && byte <= 0x46 {
            lowered = byte | 0x20
        } else {
            return raw
        }
        guard hexCount < 32 else { return raw }
        out[4 + hexCount] = lowered
        hexCount += 1
    }
    guard hexCount == 32 else { return raw }
    return String(decoding: out, as: UTF8.self)
}
