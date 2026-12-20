#if DEBUG || CMUX_BENCH_HOOKS
import CmuxMetalTranscriptCore
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// `debug.metal_transcript` `inject`: a fixture's items as acpmux records, pushed into a pane's transport as if
/// its daemon sent them, so the React page and the Metal side beside it draw the same records (the parity shots).
/// The mapping is the Mac baseline harness's (webviews bench/metal-baseline/fixtureRecords.ts): a prompt is a
/// `user_message` (the turn before it ends with a `turn_result`), text and thoughts are chunks, a tool is an
/// `execute` call with its output, a diff an `edit` call with an ACP diff, an image a `read` call with a PNG.
nonisolated struct AgentPaneMetalInject {
    let session: String
    var seq: Int
    private var call = 0
    private var turn = 0
    /// Turn and prompt ids unique to this injection: a chat's own turns are `t1`, `p1`, ..., and the page takes a
    /// prompt with an id it already has for that prompt again (it drew no bubble for the verifier's injected one).
    private let ids: String
    private(set) var frames: [String] = []

    init(session: String, after seq: Int) {
        self.session = session
        self.seq = seq
        ids = "inject-\(seq)-"
    }

    mutating func add(_ items: [TranscriptItem]) {
        for item in items {
            let text = String(decoding: item.text, as: UTF8.self)
            if item.role == .user {
                if turn > 0 { put("mux", "turn_result", ["status": "completed", "stopReason": "end_turn", "turnId": "\(ids)t\(turn)"]) }
                turn += 1
                put("mux", "user_message", ["text": text, "turnId": "\(ids)t\(turn)", "promptId": "\(ids)p\(turn)"])
                put("mux", "turn_started", ["turnId": "\(ids)t\(turn)"])
                continue
            }
            let next: [String: Any]
            switch item.kind {
            case .text: next = ["sessionUpdate": "agent_message_chunk", "content": ["type": "text", "text": text]]
            case .thought: next = ["sessionUpdate": "agent_thought_chunk", "content": ["type": "text", "text": text]]
            case .tool:
                let command = item.title.hasPrefix("Run `") ? String(item.title.dropFirst(5).dropLast()) : item.title
                next = tool(item, kind: "execute", extra: [
                    "rawInput": ["command": command],
                    "content": [["type": "content", "content": ["type": "text", "text": text]] as [String: Any]],
                ])
            case .diff:
                let (path, before, after) = Self.sides(text)
                next = tool(item, kind: "edit", extra: [
                    "locations": [["path": path]], "rawInput": ["file_path": path],
                    "content": [["type": "diff", "path": path, "oldText": before, "newText": after]],
                ])
            case .image:
                var image = item
                image.title = "Read \(text)"
                next = tool(image, kind: "read", extra: [
                    "locations": [["path": "/home/dev/cmux/\(text)"]],
                    "content": [["type": "content", "content": ["type": "image", "mimeType": "image/png",
                                                                "data": Self.png(item.imageSize)]] as [String: Any]],
                ])
            }
            update(next)
        }
    }

    /// A fixture's pictures as the chat draws them: each is the `read` call `inject` sends for it, which the chat
    /// draws as its "Read <path>" row with the picture as its chip (``AgentPaneMetalRecords``), with that PNG.
    static func pictureRows(_ items: [TranscriptItem]) -> (items: [TranscriptItem], images: [(id: String, base64: String)]) {
        var images: [(id: String, base64: String)] = []
        let rows = items.map { item -> TranscriptItem in
            guard item.kind == .image, item.role == .assistant else { return item }
            let name = String(decoding: item.text, as: UTF8.self)
            // At most 200 pictures, each at the 320 wide the opened row draws (the huge sets hold thousands).
            if images.count < 200 {
                let scale = min(1, 320 / max(1, item.imageSize.width))
                images.append((item.id, png(CGSize(width: item.imageSize.width * scale, height: item.imageSize.height * scale))))
            }
            return TranscriptItem(id: item.id, role: .assistant, kind: .tool, title: "Read /home/dev/cmux/\(name)",
                                  status: item.status, string: "", imageSize: item.imageSize)
        }
        return (rows, images)
    }

    /// `kinds: "table-tool"`: a Shell call whose output is a wide table (AgentPaneMetalShellTests'), after its prompt,
    /// so both sides draw a table that stays unwrapped.
    static var tableTool: [TranscriptItem] {
        let wide = String(repeating: "x", count: 400)
        return [
            TranscriptItem(id: "table-prompt", role: .user, kind: .text, string: "List the processes"),
            TranscriptItem(id: "table-tool", role: .assistant, kind: .tool, title: "Run `ps -e`", status: .completed,
                           string: "PID   COMMAND\n1     launchd \(wide)\n2     sh"),
        ]
    }

    mutating func finishTurn() {
        if turn > 0 { put("mux", "turn_result", ["status": "completed", "stopReason": "end_turn", "turnId": "\(ids)t\(turn)"]) }
    }

    private mutating func tool(_ item: TranscriptItem, kind: String, extra: [String: Any]) -> [String: Any] {
        call += 1
        var update: [String: Any] = ["sessionUpdate": "tool_call", "toolCallId": "inject-\(seq)-\(call)", "title": item.title,
                                     "kind": kind, "status": item.status == .failed ? "failed" : "completed"]
        for (key, value) in extra { update[key] = value }
        return update
    }

    private mutating func update(_ update: [String: Any]) {
        put("in", update["sessionUpdate"] as? String ?? "", ["method": "session/update",
                                                             "params": ["sessionId": session, "update": update] as [String: Any]])
    }

    private mutating func put(_ dir: String, _ kind: String, _ msg: [String: Any]) {
        seq += 1
        let params: [String: Any] = ["sessionId": session, "seq": seq, "at": Int(Date().timeIntervalSince1970 * 1000) + seq,
                                     "dir": dir, "kind": kind, "msg": msg]
        let frame: [String: Any] = ["jsonrpc": "2.0", "method": "_acpmux/event", "params": params]
        if let data = try? JSONSerialization.data(withJSONObject: frame) { frames.append(String(decoding: data, as: UTF8.self)) }
    }

    /// A unified diff's old and new text: context lines on both sides, `-` old only, `+` new only.
    static func sides(_ unified: String) -> (String, String, String) {
        var old: [Substring] = [], new: [Substring] = []
        var file = "src/file.rs"
        for line in unified.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.hasPrefix("+++ ") { file = String(line.dropFirst(4)).replacingOccurrences(of: "b/", with: ""); continue }
            if line.hasPrefix("--- ") || line.hasPrefix("@@") { continue }
            switch line.first {
            case "-": old.append(line.dropFirst())
            case "+": new.append(line.dropFirst())
            default: old.append(line.dropFirst()); new.append(line.dropFirst())
            }
        }
        return ("/home/dev/cmux/\(file)", old.joined(separator: "\n") + "\n", new.joined(separator: "\n") + "\n")
    }

    /// A plain w x h PNG (a gray window with a darker title bar), base64.
    static func png(_ size: CGSize) -> String {
        let width = max(16, Int(size.width)), height = max(16, Int(size.height))
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return "" }
        context.setFillColor(CGColor(srgbRed: 0.82, green: 0.84, blue: 0.88, alpha: 1)) // colour-allow: a debug fixture image's pixels
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.setFillColor(CGColor(srgbRed: 0.55, green: 0.58, blue: 0.64, alpha: 1)) // colour-allow: a debug fixture image's pixels
        context.fill(CGRect(x: 0, y: height - 28, width: width, height: 28))
        context.fill(CGRect(x: 0, y: 0, width: width / 5, height: height - 28))
        guard let image = context.makeImage() else { return "" }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data as CFMutableData, UTType.png.identifier as CFString, 1, nil) else { return "" }
        CGImageDestinationAddImage(destination, image, nil)
        CGImageDestinationFinalize(destination)
        return (data as Data).base64EncodedString()
    }
}
#endif
