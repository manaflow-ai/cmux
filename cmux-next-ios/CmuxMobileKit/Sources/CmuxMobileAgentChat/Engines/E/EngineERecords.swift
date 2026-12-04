#if os(iOS)
import CmuxAgentQuestion
import Foundation
import ImageIO

/// A JSON object as the page reads it (JSONSerialization's types).
typealias EngineEJSON = [String: Any]

/// What a log record is drawn from: one part of a turn the chat had when the log took it (`EngineELog`).
enum EngineEPart: Hashable {
    /// The turn's prompt (`user_message`).
    case prompt
    /// `turn_started`.
    case started
    /// The turn's item at this index.
    case item(Int)
    /// The answer to the ask at this index (`permission_decision`).
    case decision(Int)
    /// `turn_result`, once the turn ended.
    case result
}

/// The acpmux session log records (`direct/records.ts` `EventRecord`: `{sessionId, seq, at, dir, kind, msg}`) that
/// stand for the chat store's turns, so the Mac's chat page draws the store's chat as it draws a daemon's. The
/// store stays the one source: these are derived from its turns, never kept apart from them.
enum EngineERecords {
    /// The parts of `turn`, in the order the daemon logs them, each with its record kind and time.
    static func parts(of turn: AgentTurn) -> [(part: EngineEPart, kind: String, at: Date)] {
        var out: [(EngineEPart, String, Date)] = []
        let start = turn.startedAt ?? turn.promptAt
        if !turn.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !turn.attachments.isEmpty {
            out.append((.prompt, "user_message", turn.promptAt))
        }
        out.append((.started, "turn_started", start))
        for (index, item) in turn.items.enumerated() {
            guard let kind = kind(of: item) else { continue }
            out.append((.item(index), kind, itemTime(item) ?? start))
            if decision(of: item) != nil { out.append((.decision(index), "permission_decision", itemEnd(item) ?? start)) }
        }
        if turn.status != .running { out.append((.result, "turn_result", turn.endedAt ?? start)) }
        return out
    }

    /// The record kind an item is logged as; nil for an item the page has no record for here.
    static func kind(of item: TurnItem) -> String? {
        switch item {
        case .message: "agent_message_chunk"
        case .thought: "agent_thought_chunk"
        case .tool: "tool_call"
        case .permission, .question: "permission_request"
        case .steer: "user_message"
        // Subagents come from their own sessions' records, which this host does not keep (v1).
        case .subagents: nil
        }
    }

    private static func itemTime(_ item: TurnItem) -> Date? {
        switch item {
        case .tool(let call): call.startedAt
        case .steer(let message): message.at
        default: nil
        }
    }

    private static func itemEnd(_ item: TurnItem) -> Date? {
        if case .tool(let call) = item { return call.endedAt }
        return nil
    }

    /// The `permission_decision` body of an ask that was answered, or nil for an open ask or another item.
    static func decision(of item: TurnItem) -> EngineEJSON? {
        switch item {
        case .permission(let record):
            guard let resolution = record.resolution else { return nil }
            var msg: EngineEJSON = ["permissionId": record.request.id]
            if case .chose(let option) = resolution { msg["optionId"] = option.id }
            return msg
        case .question(let question):
            switch question.state {
            case .pending: return nil
            case .cancelled: return ["permissionId": question.id]
            case .answered(let answer):
                var msg: EngineEJSON = ["permissionId": question.id, "optionId": question.source.answerOption ?? "allow_once"]
                if let answers = (try? question.reply(answer))?.answers { msg["answers"] = foundation(answers) }
                return msg
            }
        default:
            return nil
        }
    }

    /// The record of `part` of `turn` (without its seq), or nil when the part draws nothing.
    static func record(_ part: EngineEPart, of turn: AgentTurn, session: String) -> EngineEJSON? {
        switch part {
        case .prompt:
            var msg: EngineEJSON = ["text": turn.prompt, "promptId": turn.promptID ?? turn.id]
            let images = turn.attachments.compactMap(imageJSON)
            if !images.isEmpty { msg["images"] = images }
            return mux("user_message", msg)
        case .started:
            return mux("turn_started", [:])
        case .item(let index):
            guard turn.items.indices.contains(index) else { return nil }
            return itemRecord(turn.items[index], session: session)
        case .decision(let index):
            guard turn.items.indices.contains(index), let msg = decision(of: turn.items[index]) else { return nil }
            return mux("permission_decision", msg)
        case .result:
            var msg: EngineEJSON = ["status": turn.status.rawValue]
            if let error = turn.errorText {
                msg["error"] = error
                msg["errorText"] = error
            }
            return mux("turn_result", msg)
        }
    }

    /// The first record of an item (a message's or a thought's whole text so far, a tool call, an ask).
    static func itemRecord(_ item: TurnItem, session: String) -> EngineEJSON? {
        switch item {
        case .message(let id, let markdown):
            return messageChunk(id: id, text: markdown, session: session)
        case .thought(_, let text):
            return thoughtChunk(text, session: session)
        case .tool(let call):
            var update = toolJSON(call)
            update["sessionUpdate"] = "tool_call"
            return sessionUpdate(update, session: session)
        case .permission(let record):
            return mux("permission_request", ["permissionId": record.request.id, "request": permissionJSON(record.request, session: session)])
        case .question(let question):
            return mux("permission_request", ["permissionId": question.id, "request": questionJSON(question, session: session)])
        case .steer(let message):
            return mux("user_message", ["text": message.text, "promptId": message.promptID, "steer": true])
        case .subagents:
            return nil
        }
    }

    static func messageChunk(id: String, text: String, session: String) -> EngineEJSON {
        sessionUpdate(["sessionUpdate": "agent_message_chunk", "content": ["type": "text", "text": text], "messageId": id], session: session)
    }

    static func thoughtChunk(_ text: String, session: String) -> EngineEJSON {
        sessionUpdate(["sessionUpdate": "agent_thought_chunk", "content": ["type": "text", "text": text]], session: session)
    }

    /// A tool call's change: the whole call again (the page merges an update into the call it has).
    static func toolUpdate(_ call: ACPToolCall, session: String) -> EngineEJSON {
        var update = toolJSON(call)
        update["sessionUpdate"] = "tool_call_update"
        return sessionUpdate(update, session: session)
    }

    // MARK: Shapes

    static func mux(_ kind: String, _ msg: EngineEJSON) -> EngineEJSON {
        ["dir": "mux", "kind": kind, "msg": msg]
    }

    static func sessionUpdate(_ update: EngineEJSON, session: String) -> EngineEJSON {
        [
            "dir": "in",
            "kind": update["sessionUpdate"] as? String ?? "",
            "msg": ["method": "session/update", "params": ["sessionId": session, "update": update]],
        ]
    }

    static func toolJSON(_ call: ACPToolCall) -> EngineEJSON {
        var json: EngineEJSON = [
            "toolCallId": call.id,
            "title": call.title,
            "kind": call.kind.rawValue,
            "status": call.status.rawValue,
        ]
        if !call.content.isEmpty { json["content"] = call.content.map(contentJSON) }
        if !call.locations.isEmpty {
            json["locations"] = call.locations.map { location -> EngineEJSON in
                var out: EngineEJSON = ["path": location.path]
                if let line = location.line { out["line"] = line }
                return out
            }
        }
        if let input = call.rawInput { json["rawInput"] = foundation(input) }
        if let output = call.rawOutput { json["rawOutput"] = foundation(output) }
        return json
    }

    static func contentJSON(_ content: ACPToolCall.Content) -> EngineEJSON {
        switch content {
        case .content(let block): ["type": "content", "content": blockJSON(block)]
        case .diff(let path, let oldText, let newText):
            oldText.map { ["type": "diff", "path": path, "oldText": $0, "newText": newText] } ?? ["type": "diff", "path": path, "newText": newText]
        case .terminal(let id): ["type": "terminal", "terminalId": id]
        }
    }

    static func blockJSON(_ block: ACPContentBlock) -> EngineEJSON {
        switch block {
        case .text(let text): ["type": "text", "text": text]
        case .image(let mimeType, let data): ["type": "image", "mimeType": mimeType, "data": data]
        case .resourceLink(let uri, let name): ["type": "resource_link", "uri": uri, "name": name]
        }
    }

    static func permissionJSON(_ request: ACPPermissionRequest, session: String) -> EngineEJSON {
        var json: EngineEJSON = [
            "sessionId": session,
            "toolCall": toolJSON(request.toolCall),
            "options": request.options.map { ["optionId": $0.id, "name": $0.name, "kind": $0.kind.rawValue] },
        ]
        if let cwd = request.cwd { json["cwd"] = cwd }
        return json
    }

    /// A question as acpmux logs it: a permission request whose tool call carries the daemon's normalized
    /// question (`_meta.acpmux.question`), which the page reads before any harness shape.
    static func questionJSON(_ question: AgentQuestion, session: String) -> EngineEJSON {
        let items = (try? JSONEncoder().encode(question.items)).flatMap { try? JSONSerialization.jsonObject(with: $0) } ?? []
        var normalized: EngineEJSON = ["harness": question.source.harness.rawValue, "items": items]
        if let agent = question.source.agentName { normalized["agent"] = agent }
        let toolCall: EngineEJSON = [
            "toolCallId": question.source.toolCall ?? "question-\(question.id)",
            "title": question.summary,
            "kind": "other",
            "status": "pending",
            "_meta": ["acpmux": ["question": normalized]],
        ]
        let answer = question.source.answerOption ?? "allow_once"
        let reject = question.source.rejectOption ?? "reject_once"
        return [
            "sessionId": session,
            "toolCall": toolCall,
            "options": [
                ["optionId": answer, "name": "Submit", "kind": "allow_once"],
                ["optionId": reject, "name": "Decline", "kind": "reject_once"],
            ],
        ]
    }

    /// A prompt's image as acpmux names it in `user_message` (`images`); the page reads its bytes with
    /// `_acpmux/attachment`.
    static func imageJSON(_ attachment: AgentAttachment) -> EngineEJSON? {
        guard attachment.kind == .image, let data = attachment.data else { return nil }
        var json: EngineEJSON = ["id": attachment.id, "mimeType": mimeType(data), "name": attachment.name]
        if let source = CGImageSourceCreateWithData(data as CFData, nil),
           let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
           let width = properties[kCGImagePropertyPixelWidth] as? Int,
           let height = properties[kCGImagePropertyPixelHeight] as? Int {
            json["width"] = width
            json["height"] = height
        }
        return json
    }

    static func mimeType(_ data: Data) -> String {
        let head = [UInt8](data.prefix(12))
        if head.starts(with: [0x89, 0x50, 0x4E, 0x47]) { return "image/png" }
        if head.starts(with: [0xFF, 0xD8]) { return "image/jpeg" }
        if head.starts(with: [0x47, 0x49, 0x46]) { return "image/gif" }
        if head.count >= 12, head[8...11].elementsEqual([0x57, 0x45, 0x42, 0x50]) { return "image/webp" }
        return "image/heic"
    }

    static func foundation(_ value: JSONValue) -> Any {
        switch value {
        case .null: NSNull()
        case .bool(let bool): bool
        case .number(let number): number
        case .string(let string): string
        case .array(let array): array.map(foundation)
        case .object(let object): object.mapValues(foundation)
        }
    }

    static func foundation(_ value: AgentQuestionJSON) -> Any {
        switch value {
        case .null: NSNull()
        case .bool(let bool): bool
        case .number(let number): number
        case .string(let string): string
        case .array(let array): array.map(foundation)
        case .object(let object): object.mapValues(foundation)
        }
    }

    static func questionJSON(_ value: Any?) -> AgentQuestionJSON? {
        guard let value, !(value is NSNull) else { return nil }
        guard let data = try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed]) else { return nil }
        return try? AgentQuestionJSON(data: data)
    }

    static func milliseconds(_ date: Date) -> Int { Int((date.timeIntervalSince1970 * 1000).rounded()) }
}
#endif
