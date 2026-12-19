// DEBUG and Demo builds only: the shared transcript fixtures as the stress Mac's journal (the old-vs-Metal baseline).
#if DEBUG
import CmuxMobileAgentChat
import Foundation
#if canImport(UIKit)
import UIKit
#endif

/// The transcripts `Packages/Shared/CmuxMetalTranscript/Fixtures/transcript_fixtures.py` writes (one JSON item a line),
/// put in the stress Mac's journal as acpmux records, so the iPhone's transcript reads them through the same hub, store
/// and rows as a paired Mac's chat (the baseline the Metal transcript is measured against).
///
/// `CMUX_MOBILE_STRESS_FIXTURE=PATH`: the bench's chat (the first seeded one) opens on that fixture instead of the
/// recorded turns. `CMUX_MOBILE_STRESS_FIXTURE_STREAM=PATH`: the `stream` fixture's text, which the
/// ``StressCodexMac/Stream/fixture(pauseMs:)`` stream appends to a new answer. A PATH that is not absolute is in the
/// app's Documents.
///
/// Each user item starts a turn (`user_message`, `turn_started`) and the assistant items after it are that turn's
/// records, as acpmux journals an agent's: `text` an `agent_message_chunk` (in 64 KB pieces of one message, as a
/// streamed answer is journaled), `thought` an `agent_thought_chunk`, `tool` an `execute` tool call with its output,
/// `diff` an `edit` tool call with ACP's `{type: "diff", path, oldText, newText}` (the unified diff's old and new
/// sides), `image` a `read` tool call that returned a PNG of the item's size.
enum StressTranscriptFixture {
    struct Item: Decodable {
        var id: String
        var role: String
        var kind: String
        var title: String?
        var status: String?
        var text: String
        var w: Int?
        var h: Int?
    }

    /// One turn of the journal: the person's prompt and the agent's records.
    struct Turn {
        var prompt: String
        var records: [JSONValue]
    }

    static var historyPath: String? { ProcessInfo.processInfo.environment["CMUX_MOBILE_STRESS_FIXTURE"].flatMap { $0.isEmpty ? nil : $0 } }
    static var streamPath: String? { ProcessInfo.processInfo.environment["CMUX_MOBILE_STRESS_FIXTURE_STREAM"].flatMap { $0.isEmpty ? nil : $0 } }

    static func url(_ path: String) -> URL {
        if path.hasPrefix("/") { return URL(fileURLWithPath: path) }
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return documents.appending(path: path)
    }

    static func load(_ path: String) -> [Item] {
        guard let data = try? Data(contentsOf: url(path), options: .mappedIfSafe) else {
            NSLog("%@", "CHATBENCH error no fixture at \(path)")
            return []
        }
        let decoder = JSONDecoder()
        var items: [Item] = []
        var start = data.startIndex
        while start < data.endIndex {
            let end = data[start...].firstIndex(of: 0x0A) ?? data.endIndex
            if end > start, let item = try? decoder.decode(Item.self, from: data[start..<end]) { items.append(item) }
            start = end < data.endIndex ? data.index(after: end) : end
        }
        return items
    }

    /// The fixture's turns (items before the first user item open a turn of their own).
    static func turns(_ items: [Item]) -> [Turn] {
        var turns: [Turn] = []
        for item in items {
            if item.role == "user" {
                turns.append(Turn(prompt: item.text, records: []))
                continue
            }
            if turns.isEmpty { turns.append(Turn(prompt: "", records: [])) }
            turns[turns.count - 1].records += records(item)
        }
        return turns
    }

    static func update(_ fields: [String: JSONValue]) -> JSONValue {
        let kind = fields["sessionUpdate"]?.stringValue ?? ""
        return .object([
            "dir": .string("in"), "kind": .string(kind),
            "msg": .object(["jsonrpc": .string("2.0"), "method": .string("session/update"),
                            "params": .object(["sessionId": .string(""), "update": .object(fields)])]),
        ])
    }

    static func records(_ item: Item) -> [JSONValue] {
        func text(_ value: String) -> JSONValue { .object(["type": .string("text"), "text": .string(value)]) }
        switch item.kind {
        case "thought":
            return [update(["sessionUpdate": .string("agent_thought_chunk"), "content": text(item.text)])]
        case "tool":
            return [update([
                "sessionUpdate": .string("tool_call"), "toolCallId": .string("fx-" + item.id), "kind": .string("execute"),
                "title": .string(item.title ?? "Run"), "status": .string(item.status ?? "completed"),
                "content": .array([.object(["type": .string("content"), "content": text(item.text)])]),
                "rawInput": .object(["command": .string(item.title ?? "")]),
            ])]
        case "diff":
            var old: [Substring] = [], new: [Substring] = []
            for line in item.text.split(separator: "\n", omittingEmptySubsequences: false) {
                guard let mark = line.first else { continue }
                switch mark {
                case " ": old.append(line.dropFirst()); new.append(line.dropFirst())
                case "-" where !line.hasPrefix("---"): old.append(line.dropFirst())
                case "+" where !line.hasPrefix("+++"): new.append(line.dropFirst())
                default: break
                }
            }
            return [update([
                "sessionUpdate": .string("tool_call"), "toolCallId": .string("fx-" + item.id), "kind": .string("edit"),
                "title": .string(item.title ?? "Edit"), "status": .string(item.status ?? "completed"),
                "locations": .array([.object(["path": .string("src/transcript/layout.rs")])]),
                "content": .array([.object([
                    "type": .string("diff"), "path": .string("src/transcript/layout.rs"),
                    "oldText": .string(old.joined(separator: "\n")), "newText": .string(new.joined(separator: "\n")),
                ])]),
            ])]
        case "image":
            return [update([
                "sessionUpdate": .string("tool_call"), "toolCallId": .string("fx-" + item.id), "kind": .string("read"),
                "title": .string("Read " + item.text), "status": .string("completed"),
                "content": .array([.object(["type": .string("content"), "content": .object([
                    "type": .string("image"), "mimeType": .string("image/png"), "data": .string(png(item.w ?? 640, item.h ?? 360)),
                ])])]),
            ])]
        default:
            return pieces(item.text, bytes: 64 << 10).map { piece in
                update(["sessionUpdate": .string("agent_message_chunk"), "messageId": .string("fx-" + item.id), "content": text(piece)])
            }
        }
    }

    /// `text` in pieces of about `bytes`, each cut after a newline (always a character boundary), or whole.
    static func pieces(_ text: String, bytes: Int) -> [String] {
        let utf8 = text.utf8
        guard utf8.count > bytes else { return [text] }
        var out: [String] = []
        var start = utf8.startIndex
        while start < utf8.endIndex {
            guard let limit = utf8.index(start, offsetBy: bytes, limitedBy: utf8.endIndex), limit < utf8.endIndex else {
                out.append(String(text[start...]))
                break
            }
            var cut = limit
            while cut > start, utf8[utf8.index(before: cut)] != 0x0A { cut = utf8.index(before: cut) }
            if cut == start {
                // No newline in the piece: on to the next one (a newline is always a boundary).
                cut = utf8[limit...].firstIndex(of: 0x0A).map { utf8.index(after: $0) } ?? utf8.endIndex
            }
            out.append(String(text[start..<cut]))
            start = cut
        }
        return out
    }

    /// The process's memory footprint (what jetsam counts), in MB.
    static func footprintMB() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return result == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : 0
    }

    private static let pngLock = NSLock()
    nonisolated(unsafe) private static var pngs: [Int: String] = [:]

    /// A screenshot-like PNG of `width` × `height` (bands and boxes, so it decodes as a real image does), base64.
    static func png(_ width: Int, _ height: Int) -> String {
        let key = width << 16 | height
        pngLock.lock()
        defer { pngLock.unlock() }
        if let cached = pngs[key] { return cached }
        var encoded = ""
        #if canImport(UIKit)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format)
        let data = renderer.pngData { context in
            UIColor(white: 0.12, alpha: 1).setFill()
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            for band in 0..<12 {
                UIColor(hue: CGFloat(band) / 12, saturation: 0.5, brightness: 0.8, alpha: 1).setFill()
                context.fill(CGRect(x: 16, y: 16 + band * (height - 32) / 12, width: (width - 32) * (band + 4) / 16,
                                    height: max(4, (height - 32) / 24)))
            }
        }
        encoded = data.base64EncodedString()
        #endif
        pngs[key] = encoded
        return encoded
    }

    /// The `stream` fixture's text as one answer, in pieces of about 40 bytes cut at a space or newline (as the stress
    /// Mac's giant answer streams), one every `pauseMs`.
    static func streamTurn(pauseMs: Double) -> StressCodexMac.Turn {
        let text = streamPath.flatMap { load($0).first?.text } ?? "no stream fixture (CMUX_MOBILE_STRESS_FIXTURE_STREAM)"
        var records: [JSONValue] = []
        var chunk = ""
        func emit() {
            guard !chunk.isEmpty else { return }
            guard case .object(var fields) = update([
                "sessionUpdate": .string("agent_message_chunk"), "messageId": .string("fixture_stream"),
                "content": .object(["type": .string("text"), "text": .string(chunk)]),
            ]) else { return }
            fields["pauseMs"] = .number(pauseMs)
            records.append(.object(fields))
            chunk = ""
        }
        for character in text {
            chunk.append(character)
            if chunk.utf8.count >= 40, character == " " || character == "\n" { emit() }
        }
        emit()
        return StressCodexMac.Turn(prompt: "bench: the stream fixture", records: records,
                                   result: .object(["status": .string("completed")]), afterAllow: nil, afterDecline: nil)
    }
}
#endif
