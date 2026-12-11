// DEBUG and Demo builds only: the stress Mac's event turns and worst-case answers.
#if DEBUG
import CmuxMobileAgentChat
import Foundation
#if canImport(ImageIO)
import CoreGraphics
import ImageIO
#endif

/// One answer with one thing arriving in the middle of it (``StressCodexMac/Stream/event(_:)``), for the
/// chat scroll bench's `ev…` passes: text streams at a steady 75 words a second, the event comes
/// about 2.5 s in, and the text goes on after it. And the answers of its `worst…` passes: one block
/// far larger than any recorded turn holds.
extension StressCodexMac {
    /// How late an event turn's prompt image comes (`CMUX_MOBILE_STRESS_IMAGE_MS`, 2,000 ms).
    static let imageDelayMs = ProcessInfo.processInfo.environment["CMUX_MOBILE_STRESS_IMAGE_MS"].flatMap(Int.init) ?? 2000

    private static let words = ["the", "retry", "budget", "is", "**per host**,", "with", "*full jitter*", "between", "attempts;", "`frame.rs`",
                                "costs", "five", "and", "six", "a", "turn,", "holds,", "snake_case", "stays,", "[the policy](https://example.com/retry)",
                                "says", "~~never~~", "once", "when", "rows", "keep", "their", "place", "under"]

    private static func record(_ update: JSONValue, kind: String, pauseMs: Double, mux: JSONValue? = nil) -> JSONValue {
        var params: [String: JSONValue] = ["sessionId": .string(""), "update": update]
        if let mux { params["_meta"] = .object(["acpmux": mux]) }
        return .object([
            "dir": .string("in"), "kind": .string(kind), "pauseMs": .number(pauseMs),
            "msg": .object(["jsonrpc": .string("2.0"), "method": .string("session/update"), "params": .object(params)]),
        ])
    }

    private static func chunk(_ text: String, id: String, pauseMs: Double, subagent: String? = nil) -> JSONValue {
        record(.object(["content": .object(["text": .string(text), "type": .string("text")]),
                        "messageId": .string(id), "sessionUpdate": .string("agent_message_chunk")]),
               kind: "agent_message_chunk", pauseMs: pauseMs, mux: subagent.map { .object(["subagent": .string($0)]) })
    }

    /// `count` deltas of three words, one every `pauseMs`, a new paragraph every 45 words.
    private static func prose(_ count: Int, id: String, from start: Int = 0, pauseMs: Double = 40, subagent: String? = nil) -> [JSONValue] {
        (0..<count).map { index in
            var text = (0..<3).map { words[(start + (index * 3 + $0) * 7) % words.count] }.joined(separator: " ")
            text += index % 15 == 14 ? ".\n\n" : " "
            return chunk(text, id: id, pauseMs: pauseMs, subagent: subagent)
        }
    }

    /// `text` in deltas of about `bytes`, cut at a space or a line end, one every `pauseMs`.
    private static func streamed(_ text: String, id: String, bytes: Int, pauseMs: Double) -> [JSONValue] {
        var records: [JSONValue] = []
        var piece = ""
        var size = 0
        for character in text {
            piece.append(character)
            size += character.utf8.count
            if size >= bytes, character == " " || character == "\n" {
                records.append(chunk(piece, id: id, pauseMs: pauseMs))
                piece = ""
                size = 0
            }
        }
        if !piece.isEmpty { records.append(chunk(piece, id: id, pauseMs: pauseMs)) }
        return records
    }

    private static func mux(_ kind: String, _ msg: [String: JSONValue], pauseMs: Double) -> JSONValue {
        .object(["dir": .string("mux"), "kind": .string(kind), "pauseMs": .number(pauseMs), "msg": .object(msg)])
    }

    private static let done: JSONValue = .object(["status": .string("completed")])

    /// The turn of `kind` (the bench's `ev…` and `worst…` passes name them).
    static func eventTurn(_ kind: String, serial: Int, asking: Turn?) -> Turn {
        let before = prose(62, id: "ev_a")
        let after = prose(100, id: "ev_b", from: 5)
        var turn = Turn(prompt: "bench: \(kind) mid-stream", records: before + after, result: done, afterAllow: nil, afterDecline: nil)
        switch kind {
        case "perm":
            // A recorded turn's own approval, with text before it and after the answer.
            guard let asking, let allow = asking.afterAllow else { break }
            turn.records = before + asking.records
            turn.afterAllow = Tail(records: allow.records + after, result: done)
            turn.afterDecline = Tail(records: (asking.afterDecline?.records ?? []) + after, result: done)
        case "question":
            func option(_ label: String, _ about: String) -> JSONValue { .object(["label": .string(label), "description": .string(about)]) }
            let questions: JSONValue = .array([
                .object(["question": .string("Where should the backoff start?"), "header": .string("Backoff"), "multiSelect": .bool(false),
                         "options": .array([option("250 ms", "What the dialer does today."), option("500 ms", "Half as many attempts in the first second."),
                                            option("1 s", "The slowest start; the fewest wasted dials.")])]),
                .object(["question": .string("Which hosts keep the old timer?"), "header": .string("Hosts"), "multiSelect": .bool(true),
                         "options": .array([option("Relay", "The TURN relays."), option("Direct", "Hosts on the same network.")])]),
            ])
            let request: JSONValue = .object([
                "toolCall": .object(["toolCallId": .string("ev_q"), "title": .string("Question"), "kind": .string("other"),
                                     "_meta": .object(["claude": .object(["tool": .string("AskUserQuestion")])]),
                                     "rawInput": .object(["questions": questions])]),
                "options": .array([
                    .object(["optionId": .string("allow_once"), "name": .string("Answer"), "kind": .string("allow_once")]),
                    .object(["optionId": .string("reject_once"), "name": .string("Reject"), "kind": .string("reject_once")]),
                ]),
            ])
            turn.records = before + [mux("permission_request", ["permissionId": .string("ev_pq"), "request": request], pauseMs: 40)]
            let decision = mux("permission_decision", ["permissionId": .string("ev_pq")], pauseMs: 0)
            turn.afterAllow = Tail(records: [decision] + after, result: done)
            turn.afterDecline = Tail(records: [decision] + after, result: done)
        case "steer", "stop":
            // Twelve seconds of text: the bench steers a message in, or stops the turn, part way.
            turn.records = prose(300, id: "ev_a")
        case "fail":
            // The model's request is retried twice, and the turn fails.
            turn.records = before + [mux("turn_retrying", ["attempt": .number(1), "maxRetries": .number(3), "errorStatus": .number(529), "line": .string("busy")], pauseMs: 40),
                                     mux("turn_retrying", ["attempt": .number(2), "maxRetries": .number(3), "errorStatus": .number(529), "line": .string("busy")], pauseMs: 1500)]
                + prose(25, id: "ev_b", from: 5)
            turn.result = .object(["status": .string("failed"), "errorText": .string("The model is overloaded. Try again in a moment. (529)")])
        case "subagent":
            // A subagent starts, streams its own answer and a tool call inside its row for 3.5 s, and ends.
            let id = "ev-sub-\(serial)"
            func agents(_ state: String) -> JSONValue {
                .object(["subagents": .array([.object(["id": .string(id), "name": .string("Explore"), "task": .string("Find where the dialer backs off"),
                                                       "state": .string(state), "toolCallId": .string("ev_sub")])])])
            }
            let spawn = record(.object(["sessionUpdate": .string("tool_call"), "toolCallId": .string("ev_sub"), "title": .string("Agent"),
                                        "kind": .string("other"), "status": .string("in_progress")]),
                               kind: "tool_call", pauseMs: 40, mux: agents("running"))
            let read = record(.object(["sessionUpdate": .string("tool_call"), "toolCallId": .string("ev_sub_read"), "title": .string("Read src/net/dialer.rs"),
                                       "kind": .string("read"), "status": .string("completed")]),
                              kind: "tool_call", pauseMs: 60, mux: .object(["subagent": .string(id)]))
            let end = record(.object(["sessionUpdate": .string("tool_call_update"), "toolCallId": .string("ev_sub"), "status": .string("completed")]),
                             kind: "tool_call_update", pauseMs: 60, mux: agents("completed"))
            turn.records = before + [spawn] + prose(30, id: "ev_s1", from: 3, pauseMs: 50, subagent: id) + [read]
                + prose(40, id: "ev_s2", from: 9, pauseMs: 50, subagent: id) + [end] + after
        case "image":
            // The prompt sent a screenshot; its bytes come `imageDelayMs` after the row asks for them.
            turn.promptImages = [.object(["id": .string("ev-image-\(serial)"), "name": .string("screen.png")])]
            turn.records = prose(200, id: "ev_a")
        case "big200k":
            // One message of 200 KB: twenty paragraphs of 10 KB, 4 KB a delta.
            var text = ""
            for paragraph in 0..<20 {
                var words = 0
                var body = ""
                while body.utf8.count < 10_000 {
                    body += Self.words[(paragraph + words * 7) % Self.words.count] + " "
                    words += 1
                }
                text += body + "\n\n"
            }
            turn.records = streamed(text, id: "ev_a", bytes: 4000, pauseMs: 20)
        case "code5k":
            var text = "A code block of 5,000 lines:\n\n```swift\n"
            for line in 1...5000 {
                text += "    let value\(line) = store.rows[\(line)].height + measure(rows[\(line)], width: width) // line \(line)\n"
            }
            turn.records = streamed(text + "```\n\nThat is all of it.\n", id: "ev_a", bytes: 8000, pauseMs: 20)
        case "table60":
            var text = "A table of 60 columns and 40 rows:\n\n|" + (1...60).map { " C\($0) |" }.joined() + "\n|" + String(repeating: " ---: |", count: 60) + "\n"
            for row in 1...40 { text += "|" + (1...60).map { " \(row * $0) |" }.joined() + "\n" }
            turn.records = streamed(text + "\nThat is the table.\n", id: "ev_a", bytes: 2000, pauseMs: 20)
        case "edits40":
            // Forty files edited in one turn, each call with its diff.
            var records = prose(10, id: "ev_a")
            for file in 1...40 {
                let path = "/Users/me/Development/api-server/src/store/row\(file).rs"
                let old = (1...12).map { "    let value\($0) = rows[\($0)].height; // file \(file)" }.joined(separator: "\n")
                let new = (1...12).map { "    let value\($0) = measure(rows[\($0)], width); // file \(file), edited" }.joined(separator: "\n")
                records.append(record(.object([
                    "sessionUpdate": .string("tool_call"), "toolCallId": .string("ev_edit_\(file)"), "title": .string("Edit src/store/row\(file).rs"),
                    "kind": .string("edit"), "status": .string("completed"),
                    "content": .array([.object(["type": .string("diff"), "path": .string(path), "oldText": .string(old), "newText": .string(new)])]),
                    "locations": .array([.object(["path": .string(path)])]),
                ]), kind: "tool_call", pauseMs: 80))
            }
            turn.records = records + prose(40, id: "ev_b", from: 5)
        case "fast120":
            // The fastest stream: 2,000 characters a second for 120 s (240 KB), in sections of the 4,000-word answer's shape.
            var text = ""
            var number = 1
            while text.utf8.count < 240_000 {
                text += "## Section \(number): a fast stream\n\n"
                for paragraph in 0..<3 {
                    text += (0..<70).map { Self.words[(number + paragraph + $0 * 7) % Self.words.count] }.joined(separator: " ") + ".\n\n"
                }
                for item in 1...6 { text += "- `row \(number).\(item)`: " + (0..<8).map { Self.words[(item + $0 * 7) % Self.words.count] }.joined(separator: " ") + ".\n" }
                text += "\n```swift\n"
                for line in 1...10 { text += "    let height\(line) = measure(rows[\(number * 100 + line)], width: width) // section \(number)\n" }
                text += "```\n\n| File | Before | After |\n| --- | ---: | ---: |\n"
                for row in 1...6 { text += "| `src/store/row\(number)_\(row).rs` | \(row * 7) ms | \(row) ms |\n" }
                text += "\n"
                number += 1
            }
            turn.records = streamed(text, id: "ev_a", bytes: 80, pauseMs: 40)
        default:
            break
        }
        return turn
    }

    /// An event turn's prompt image (`ev-image-N`), base64: a 1,200 x 900 PNG drawn here. Nil for any other id.
    static func eventImage(_ id: String) -> String? {
        guard id.hasPrefix("ev-image-") else { return nil }
        #if canImport(ImageIO)
        let width = 1200, height = 900
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.setFillColor(red: 0.19, green: 0.69, blue: 0.78, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
        for band in 0..<9 { context.fill(CGRect(x: 60, y: 60 + band * 95, width: 1080 - band * 90, height: 40)) }
        guard let image = context.makeImage() else { return nil }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return (data as Data).base64EncodedString()
        #else
        return nil
        #endif
    }
}
#endif
