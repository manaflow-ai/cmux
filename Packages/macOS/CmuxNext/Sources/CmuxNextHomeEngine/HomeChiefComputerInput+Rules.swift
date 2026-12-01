internal import CmuxNextHomeModel
public import Foundation

/// The Rust rules' wire form of one input (cmux-home-rules `chief_settings::computer_input::Input`):
/// `{op, x, y, button, count}`, `{op, x, y}`, `{op, fromX, fromY, toX, toY}`, `{op, x, y, direction, amount}`,
/// `{op, text}` or `{op, keys}`.
nonisolated extension HomeChiefComputerInput: Codable {
    private enum Keys: String, CodingKey {
        case op, x, y, button, count, fromX, fromY, toX, toY, direction, amount, text, keys
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        switch try c.decode(String.self, forKey: .op) {
        case "click":
            self = try .click(x: c.decode(Int.self, forKey: .x), y: c.decode(Int.self, forKey: .y),
                              button: c.decode(Int.self, forKey: .button), count: c.decode(Int.self, forKey: .count))
        case "move":
            self = try .move(x: c.decode(Int.self, forKey: .x), y: c.decode(Int.self, forKey: .y))
        case "drag":
            self = try .drag(fromX: c.decode(Int.self, forKey: .fromX), fromY: c.decode(Int.self, forKey: .fromY),
                             toX: c.decode(Int.self, forKey: .toX), toY: c.decode(Int.self, forKey: .toY))
        case "scroll":
            self = try .scroll(x: c.decode(Int.self, forKey: .x), y: c.decode(Int.self, forKey: .y),
                               direction: c.decode(String.self, forKey: .direction), amount: c.decode(Int.self, forKey: .amount))
        case "type":
            self = try .type(c.decode(String.self, forKey: .text))
        case "key":
            self = try .key(c.decode(String.self, forKey: .keys))
        case let op:
            throw DecodingError.dataCorruptedError(forKey: .op, in: c, debugDescription: "no input \(op)")
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: Keys.self)
        switch self {
        case let .click(x, y, button, count):
            try c.encode("click", forKey: .op)
            try c.encode(x, forKey: .x)
            try c.encode(y, forKey: .y)
            try c.encode(button, forKey: .button)
            try c.encode(count, forKey: .count)
        case let .move(x, y):
            try c.encode("move", forKey: .op)
            try c.encode(x, forKey: .x)
            try c.encode(y, forKey: .y)
        case let .drag(fromX, fromY, toX, toY):
            try c.encode("drag", forKey: .op)
            try c.encode(fromX, forKey: .fromX)
            try c.encode(fromY, forKey: .fromY)
            try c.encode(toX, forKey: .toX)
            try c.encode(toY, forKey: .toY)
        case let .scroll(x, y, direction, amount):
            try c.encode("scroll", forKey: .op)
            try c.encode(x, forKey: .x)
            try c.encode(y, forKey: .y)
            try c.encode(direction, forKey: .direction)
            try c.encode(amount, forKey: .amount)
        case let .type(text):
            try c.encode("type", forKey: .op)
            try c.encode(text, forKey: .text)
        case let .key(keys):
            try c.encode("key", forKey: .op)
            try c.encode(keys, forKey: .keys)
        }
    }
}

extension ChiefHomeRules {
    /// Runs the cmux-home-rules op `op` on `json`, a JSON object's text the app already holds (a route's
    /// reply body), and decodes its reply.
    package nonisolated static func rule<Out: Decodable>(_ op: String, json: String) throws -> Out {
        let reply = try HomeRules.callJSON(op, json)
        do {
            return try JSONDecoder().decode(Out.self, from: Data(reply.utf8))
        } catch {
            throw HomeRulesError(op: op, code: .decode, detail: String(describing: error))
        }
    }

    /// Runs `op` on `input` and answers its reply as a JSON object (`JSONSerialization`): a route body
    /// the app sends as it is.
    package nonisolated static func ruleObject<In: Encodable>(_ op: String, _ input: In) throws -> [String: Any] {
        let request: Data
        do {
            request = try JSONEncoder().encode(input)
        } catch {
            throw HomeRulesError(op: op, code: .encode, detail: String(describing: error))
        }
        let reply = try HomeRules.callJSON(op, String(decoding: request, as: UTF8.self))
        // main-actor-ok: one input's route body or one act's args (a point, keys, a line of text or a URL).
        guard let object = (try? JSONSerialization.jsonObject(with: Data(reply.utf8))) as? [String: Any] else {
            throw HomeRulesError(op: op, code: .decode, detail: "not a JSON object")
        }
        return object
    }
}
