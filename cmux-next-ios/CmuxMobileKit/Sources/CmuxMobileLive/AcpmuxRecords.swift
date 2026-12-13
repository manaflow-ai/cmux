import CmuxAgentQuestion
import CmuxMobileAgentChat
import Foundation

/// Maps acpmux records (`Event = {sessionId, seq, at, dir, kind, msg}` from
/// `_acpmux/attach`, `_acpmux/events` and `_acpmux/event`) to chat events.
struct AcpmuxRecords {
    let sessionID: String

    /// One record's chat events (empty for records the chat does not draw).
    func map(_ record: JSONValue) -> [AgentSessionEvent] {
        let at = record["at"]?.numberValue.map { Date(timeIntervalSince1970: $0 / 1000) } ?? Date()
        let msg = record["msg"] ?? .null
        let kind = record["kind"]?.stringValue ?? ""
        switch record["dir"]?.stringValue {
        case "in":
            // eventStream form: msg = {method: session/update, params: {update}}; raw form: msg.params.update too.
            // acpmux writes subagent attribution into `params._meta.acpmux` (cmux-tui acpmux/src/subagents.rs).
            // Claude Code's raw `system/api_retry` line (acpmux logs it as `claude.system.api_retry`).
            if kind == "claude.system.api_retry" {
                let line = msg["params"] ?? msg
                return [.retrying(attempt: Int(line["attempt"]?.numberValue ?? 0),
                                  maxAttempts: Int(line["max_retries"]?.numberValue ?? 0),
                                  status: line["error_status"]?.numberValue.map { Int($0) })]
            }
            let mux = msg["params"]?["_meta"]?["acpmux"] ?? msg["_meta"]?["acpmux"]
            var events: [AgentSessionEvent] = (mux?["subagents"]?.arrayValue ?? []).compactMap {
                AgentSubagentChange($0, at: at).map(AgentSessionEvent.subagent)
            }
            guard let update = msg["params"]?["update"] ?? msg["update"] else { return events }
            // acpmux's note of a compaction of the chat's context (`direct/sessionUpdates.ts`
            // `compactionOf`): one line where it happened. A subagent's stays in its own transcript.
            if update["sessionUpdate"]?.stringValue == "compaction" {
                guard mux?["subagent"]?.stringValue == nil, let compaction = Self.compaction(update) else { return events }
                let seq = record["seq"]?.numberValue.map { String(Int($0)) } ?? UUID().uuidString
                return events + [.notice(AgentNotice(id: "compaction-\(seq)", kind: .compaction(compaction), at: at))]
            }
            // A harness's housekeeping call draws nothing on the Mac (hiddenTools.ts): its to-do
            // tool and Codex's sleep. Its updates then find no call and draw nothing either.
            if Self.isHousekeepingCall(update) { return events }
            guard let decoded = try? Self.decode(ACPSessionUpdate.self, update) else { return events }
            if let owner = mux?["subagent"]?.stringValue {
                events.append(.subagentUpdate(subagentID: owner, decoded))
            } else {
                events.append(.update(decoded))
            }
            return events
        case "mux":
            if let notice = Self.notice(kind, msg, seq: record["seq"]?.numberValue, at: at) { return [.notice(notice)] }
            var events = mux(kind, msg, at: at)
            // A fork through this turn names its record (`acp.session.fork {throughSeq}`).
            if kind == "turn_result", let turnID = msg["turnId"]?.stringValue, let seq = record["seq"]?.numberValue {
                events.append(.turnSeq(turnId: turnID, seq: Int(seq)))
            }
            // A bookmark marks the prompt's record (never a message steered into a running turn).
            if kind == "user_message", msg["steer"] != .bool(true), let turnID = msg["turnId"]?.stringValue,
               let seq = record["seq"]?.numberValue {
                events.append(.promptSeq(turnId: turnID, seq: Int(seq)))
            }
            return events
        default:
            return []
        }
    }

    /// A `compaction` session update's state, sizes and, for a failed one, why; nil for a state
    /// acpmux does not send (`compactionOf`).
    static func compaction(_ update: JSONValue) -> AgentNotice.Compaction? {
        guard let raw = update["state"]?.stringValue, let state = AgentNotice.Compaction.State(rawValue: raw) else { return nil }
        func count(_ key: String) -> Int? { update[key]?.numberValue.flatMap { $0.isFinite ? Int($0) : nil } }
        let trigger = update["trigger"]?.stringValue.flatMap { $0 == "auto" || $0 == "manual" ? $0 : nil }
        let reason = update["reason"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 }
        let error = state == .failed ? update["error"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) : nil
        return AgentNotice.Compaction(state: state, trigger: trigger, reason: reason, error: error?.isEmpty == false ? error : nil,
                                      preTokens: count("preTokens"), postTokens: count("postTokens"))
    }

    /// A mux record the Mac's pane draws as one note (`direct.ts`): `failover`, `policy_unenforced`
    /// and `host_notice` (never a recovered sleep's, `source: resume`). Nil for any other record.
    static func notice(_ kind: String, _ msg: JSONValue, seq: Double?, at: Date) -> AgentNotice? {
        let id = { (prefix: String) in "\(prefix)-\(seq.map { String(Int($0)) } ?? UUID().uuidString)" }
        switch kind {
        case "failover":
            guard let from = msg["from"]?.stringValue, let to = msg["to"]?.stringValue else { return nil }
            return AgentNotice(id: id("failover"), kind: .failover(from: from, to: to), at: at)
        case "policy_unenforced":
            guard let policy = msg["policy"]?.stringValue else { return nil }
            // acpmux's (unshown) reason says whether OpenCode's own settings decide.
            let ownSettings = msg["reason"]?.stringValue?.hasPrefix("opencode") ?? false
            return AgentNotice(id: id("policy-unenforced"), kind: .policyUnenforced(policy: policy, ownSettings: ownSettings), at: at)
        case "host_notice":
            guard msg["source"]?.stringValue != "resume",
                  let text = msg["text"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
            return AgentNotice(id: id("host-notice"), kind: .host(text), at: at)
        default:
            return nil
        }
    }

    /// A background command's end that acpmux sends its chat (hub/bg_notify.rs `PROMPT_PREFIX`).
    static let backgroundEndPrefix = AgentBackgroundEnd.promptPrefix

    /// Whether `promptID` is a background command's end, never a prompt of the person's.
    static func isBackgroundEnd(_ promptID: String) -> Bool { promptID.hasPrefix(backgroundEndPrefix) }

    /// Claude Code's to-do tools, by the name acpmux gives the call (`_meta.claude.tool`).
    private static let todoTools: Set<String> = ["TodoWrite", "TodoRead", "TaskCreate", "TaskUpdate", "TaskList", "TaskGet"]

    /// A `tool_call` the Mac's chat never draws (webviews `hiddenTools.ts`): a harness's to-do tool
    /// (Claude Code's TodoWrite, one acpmux marked `planTool`, Muse's `write_todos`; cmux keeps no
    /// to-do list) or the Codex app server's `sleep` ("Wait 45000 ms").
    static func isHousekeepingCall(_ update: JSONValue) -> Bool {
        guard update["sessionUpdate"]?.stringValue == "tool_call" else { return false }
        let meta = update["_meta"]
        if meta?["acpmux"]?["planTool"] == .bool(true) { return true }
        if let tool = meta?["claude"]?["tool"]?.stringValue, todoTools.contains(tool) { return true }
        if update["name"]?.stringValue == "write_todos" { return true }
        return meta?["codexAppServer"]?["itemType"]?.stringValue == "sleep"
    }

    /// A tool call record (`tool_call` or `tool_call_update`, the chat's or a subagent's) as the
    /// update it makes: what a cut output's whole record (``AcpmuxSessionSource/fullToolOutput(_:)``)
    /// puts in place. Nil for any other record.
    func toolCallUpdate(in record: JSONValue) -> ACPToolCallUpdate? {
        for event in map(record) {
            let update: ACPSessionUpdate
            switch event {
            case .update(let u), .subagentUpdate(_, let u): update = u
            default: continue
            }
            switch update {
            case .toolCallUpdate(let u): return u
            case .toolCall(let call):
                return ACPToolCallUpdate(toolCallId: call.id, title: call.title, kind: call.kind, status: call.status,
                                         content: call.content, locations: call.locations, rawInput: call.rawInput,
                                         rawOutput: call.rawOutput, outputCut: call.outputCut, terminalOutput: call.terminalOutput)
            default: continue
            }
        }
        return nil
    }

    func mux(_ kind: String, _ msg: JSONValue, at: Date) -> [AgentSessionEvent] {
        switch kind {
        case "user_message":
            guard let turnID = msg["turnId"]?.stringValue else { return [] }
            // The images the prompt sent (acpmux keeps their bytes; `_acpmux/attachment` reads them).
            let recorded = msg["images"]?.arrayValue ?? []
            // A video's frames, their note and labels went to the agent only (the Mac's bubble leaves them out).
            let imageNames = recorded.map { $0["name"]?.stringValue }
            let images = recorded.enumerated().compactMap { index, image -> AgentAttachment? in
                guard let id = image["id"]?.stringValue, !id.isEmpty, !AgentVideo.isFrameName(image["name"]?.stringValue) else { return nil }
                return .recordedImage(id: id, name: image["name"]?.stringValue, index: index)
            }
            let videos = Self.sentVideos(msg, recorded: recorded)
            var events: [AgentSessionEvent] = []
            if let retry = msg["_meta"]?["provenance"], retry["kind"]?.stringValue == "auto_resume",
               let previous = retry["turnId"]?.stringValue, previous != turnID {
                events.append(.turnRetried(previousTurnID: previous, turnID: turnID))
            }
            events.append(.userMessage(text: AgentVideo.withoutFrameText(msg["text"]?.stringValue ?? "", imageNames: imageNames), promptId: msg["promptId"]?.stringValue ?? turnID,
                                 turnId: turnID, attachments: images + videos, at: at))
            // A background command's end that acpmux brought the agent runs as the agent's own turn:
            // the Mac's one line, "Background task finished: <task>", not acpmux's notice as a card
            // (direct.ts `bgDoneNotice`; Aziz, 2026-12-06). A message steered in is never one.
            if msg["steer"] != .bool(true),
               let end = AgentBackgroundEnd.parse(promptID: msg["promptId"]?.stringValue, provenance: msg["_meta"]?["provenance"]) {
                events.append(.backgroundEnd(turnId: turnID, end: end))
            } else if let incoming = AgentIncoming.parse(text: msg["text"]?.stringValue ?? "", provenance: msg["_meta"]?["provenance"],
                                                         client: msg["client"]?.stringValue, fromHarness: msg["fromHarness"]?.stringValue) {
                events.append(.promptFrom(turnId: turnID, incoming: incoming))
            }
            return events
        case "queued":
            guard let promptID = msg["promptId"]?.stringValue else { return [] }
            // acpmux's inbox notice is no queued prompt of the person's (Leo, 2026-11-05: "Why is the
            // thing still queued? ... don't show these kinds of things"): it goes in by itself.
            // Nor is acpmux's own next attempt at a cut turn (`auto_resume`; a restart queues it
            // first): its words are for the agent, and the Mac draws it apart from the person's
            // prompts (direct/queue.ts `ACPMUX_KINDS`). It runs as the turn it continues.
            let origin = msg["_meta"]?["provenance"]?["kind"]?.stringValue
            if origin == "inbox_notice" || origin == "auto_resume" { return [] }
            // Nor is a background command's end acpmux brings the agent (`bg-done-<task>`, a notice
            // from acpmux, hub/bg_notify.rs): it waited behind the running turn as "[notice from
            // acpmux · WARN] Background command finished: …" chips with a clock and an X, as if the
            // person had queued them (Aziz, 2026-12-05). The Mac draws none while it waits
            // (direct.ts `bgDoneNotice`, direct/queue.ts `mergeQueue`); it runs as the agent's turn.
            if Self.isBackgroundEnd(promptID) { return [] }
            return [.queued(text: msg["text"]?.stringValue ?? "", promptId: promptID, position: Int(msg["position"]?.numberValue ?? 0))]
        case "dequeued",
             // Taken out of the queue without running (the X, a withdrawn agent message, a Stop's
             // drop: hub/queue.rs `removed_record`), or a guest's prompt the owner declined
             // (hub/queue_approve.rs): its row goes, as the Mac's does (direct.ts). Until these
             // were read, a removed prompt stayed "Queued" here for good.
             "queue_removed", "queue_declined":
            guard let promptID = msg["promptId"]?.stringValue else { return [] }
            return [.dequeued(promptId: promptID)]
        case "steer_withdrawn":
            // A steer taken back before the agent read it (hub/steer_end.rs): its bubble goes.
            guard let promptID = msg["promptId"]?.stringValue else { return [] }
            return [.steerWithdrawn(promptId: promptID)]
        case "message_superseded":
            // The harness retried its model request and sent the message again under a new id
            // (hub/stream.rs, written before the new message's first chunk): the old row goes.
            guard let old = msg["oldMessageId"]?.stringValue, !old.isEmpty else { return [] }
            return [.messageSuperseded(messageId: old)]
        case "queue_updated":
            guard let promptID = msg["promptId"]?.stringValue else { return [] }
            return [.queueUpdated(promptId: promptID, text: msg["text"]?.stringValue ?? "")]
        case "queue_order":
            guard case .array(let ids)? = msg["order"] else { return [] }
            return [.queueOrder(ids.compactMap(\.stringValue))]
        case "queue_paused":
            // Held prompts that go in again by themselves (`retrying`: other agents' messages and
            // inbox notices) pause nothing: only the person's wait for Resume.
            let reason = msg["reason"]?.stringValue
            let held = Set((msg["held"]?.arrayValue ?? []).compactMap(\.stringValue))
            let retrying = Set((msg["retrying"]?.arrayValue ?? []).compactMap(\.stringValue))
            if reason == nil, !held.isEmpty, held.isSubset(of: retrying) { return [] }
            return [.queuePaused(true, reason: reason)]
        case "queue_resumed":
            return [.queuePaused(false, reason: nil)]
        case "bookmarks":
            // Every mark after a change (acpmux `hub/bookmarks.rs`).
            guard case .array(let marks)? = msg["bookmarks"] else { return [] }
            return [.bookmarks(marks.compactMap { $0.numberValue.map { Int($0) } })]
        case "turn_started":
            guard let turnID = msg["turnId"]?.stringValue else { return [] }
            return [.turnStarted(turnId: turnID, at: at)]
        case "turn_retrying":
            // The harness retries the turn's failed model request (acpmux hub/turn_retry.rs): the
            // live line says the model is unreachable or full, never "Working" (`readTurnRetry`).
            let line = msg["line"]?.stringValue
            return [.retrying(attempt: Int(msg["attempt"]?.numberValue ?? 0), maxAttempts: Int(msg["maxRetries"]?.numberValue ?? 0),
                              status: msg["errorStatus"]?.numberValue.map { Int($0) },
                              busy: line == "busy" ? true : (line == "unavailable" ? false : nil))]
        case "turn_result":
            guard let turnID = msg["turnId"]?.stringValue else { return [] }
            let status: AgentTurn.Status = switch msg["status"]?.stringValue {
            case "cancelled": .cancelled
            case "failed": .failed
            default: .completed
            }
            return [.turnResult(turnId: turnID, status: status, errorText: msg["errorText"]?.stringValue ?? msg["error"]?.stringValue, at: at,
                                stopCause: msg["stopCause"]?.stringValue ?? (msg["detail"]?.stringValue == "stalled" ? "stalled" : nil))]
        case "permission_request":
            guard let permissionID = msg["permissionId"]?.stringValue, let request = msg["request"] else { return [] }
            return permission(permissionID, request: request).map { [$0] } ?? []
        case "permission_decision":
            guard let permissionID = msg["permissionId"]?.stringValue else { return [] }
            let outcome = msg["outcome"]
            let optionID = outcome?["outcome"]?.stringValue == "selected" ? outcome?["optionId"]?.stringValue : nil
            // A question's answers, as acpmux put them into the tool's input.
            let answers = outcome?["_meta"]?["updatedInput"]?["answers"].flatMap { try? Self.convert($0, to: AgentQuestionJSON.self) }
            return [.permissionDecision(permissionId: permissionID, optionId: optionID, answers: answers)]
        case "elevation_request":
            // A card with no nonce comes from an acpmux whose sudo cards a phone cannot approve.
            guard let id = msg["secretId"]?.stringValue, let nonce = msg["decisionNonce"]?.stringValue,
                  let instance = msg["personInstance"]?.stringValue else { return [] }
            let argv = (msg["argv"]?.arrayValue ?? []).compactMap(\.stringValue)
            let timeout = msg["timeoutSecs"]?.numberValue.map { Int($0) }
            return [.elevationRequest(AgentElevationAsk(
                id: id, argv: argv, reason: msg["reason"]?.stringValue ?? "", host: msg["host"]?.stringValue ?? "",
                timeoutSecs: timeout, nonce: nonce, instance: instance))]
        case "elevation_decision":
            guard let id = msg["secretId"]?.stringValue else { return [] }
            return [.elevationDecision(id: id)]
        default:
            return []
        }
    }

    /// The videos a `user_message` sent (`AgentVideo.sentVideos`): its text and its recorded
    /// parts' text give the frames notes, its file parts (`inlineParts`, acpmux
    /// prompt_images.rs) the links, `recorded` (its kept images) the posters.
    static func sentVideos(_ msg: JSONValue, recorded: [JSONValue]) -> [AgentAttachment] {
        let parts = msg["inlineParts"]?.arrayValue ?? []
        let texts = [msg["text"]?.stringValue ?? ""] + parts.compactMap { part in
            part["kind"]?.stringValue == "text" ? part["text"]?.stringValue : nil
        }
        let lines = texts.flatMap { $0.components(separatedBy: "\n") }
        guard lines.contains(where: { $0.hasPrefix("Frames from the video ") })
            || parts.contains(where: { AgentVideo.isVideoName($0["name"]?.stringValue ?? "") }) else { return [] }
        let links = parts.compactMap { part -> AgentVideo.SentLink? in
            guard part["kind"]?.stringValue == "file", let name = part["name"]?.stringValue,
                  let uri = part["uri"]?.stringValue, let url = URL(string: uri), url.isFileURL else { return nil }
            let path = url.path(percentEncoded: false)
            return path.hasPrefix("/") ? AgentVideo.SentLink(name: name, path: path) : nil
        }
        let images = recorded.compactMap { image -> AgentVideo.SentImage? in
            guard let id = image["id"]?.stringValue, !id.isEmpty else { return nil }
            return AgentVideo.SentImage(id: id, name: image["name"]?.stringValue)
        }
        return AgentVideo.sentVideos(lines: lines, links: links, images: images)
    }

    /// A `permission_request` body as a question (AskUserQuestion and kin) or a tool permission.
    func permission(_ permissionID: String, request: JSONValue) -> AgentSessionEvent? {
        if let json = try? Self.convert(request, to: AgentQuestionJSON.self),
           let question = AgentQuestion(permissionRequest: json, permissionId: permissionID, session: sessionID) {
            return .question(question)
        }
        guard let toolCall = request["toolCall"], let call = try? Self.decode(ACPToolCall.self, toolCall) else { return nil }
        let options = (try? Self.decode([ACPPermissionOption].self, request["options"] ?? .array([]))) ?? []
        return .permissionRequest(ACPPermissionRequest(id: permissionID, toolCall: call, options: options, cwd: request["cwd"]?.stringValue,
                                                       plan: ACPPermissionRequest.plan(toolCall: toolCall)))
    }

    /// `value` as `T`, walked straight from the parsed record (`JSONValue.decoded(as:)`), not
    /// written out as JSON and parsed again. A value it refuses goes through `JSONDecoder` once
    /// more, so nothing that decoded before stops decoding.
    static func decode<T: Decodable>(_ type: T.Type, _ value: JSONValue) throws -> T {
        do {
            return try value.decoded(as: T.self)
        } catch {
            return try JSONDecoder().decode(T.self, from: JSONEncoder().encode(value))
        }
    }

    static func convert<T: Decodable, U: Encodable>(_ value: U, to type: T.Type) throws -> T {
        try JSONDecoder().decode(T.self, from: JSONEncoder().encode(value))
    }
}

/// acpmux `SessionSummary` fields the app reads.
public struct AcpmuxSession: Hashable, Sendable, Codable {
    public var id: String
    public var name: String
    /// `title`: the chat's generated title, else its first prompt.
    public var title: String?
    /// `titleSource`: where `title` came from (`prompt`, `harness`, `generated`, `adopted`,
    /// `named`, `launched`, ...); nil from an older daemon.
    public var titleSource: String?
    public var harness: String
    public var cwd: String
    /// `peer`: the acpmux peer (another machine) the session runs on; nil for this Mac's own.
    public var peer: String?
    public var status: String
    public var indicator: String?
    public var preview: String?
    public var lastPrompt: String?
    public var pendingPermissions: Int
    public var lastSeq: Int
    /// `turnCount`: turns the chat has begun (acpmux counts one as it starts); nil from a Mac that
    /// does not say. 0 with no prompt and no last turn: the chat is empty (`isKnownEmpty`).
    public var turnCount: Int?
    public var updatedAt: Date?
    /// `lastTurn.status`: completed, cancelled or failed.
    public var lastTurnStatus: String?
    /// `lastTurn.turnId` and `lastTurn.endedAt`: the turn a Feed item is about.
    public var lastTurnID: String?
    public var lastTurnEndedAt: Date?
    /// `lastTurn.errorText`: why the last turn failed, in the agent's words.
    public var lastTurnError: String?
    /// `agentSessionId`: the harness's own session id the chat resumes or watches; Toggle Terminal and
    /// Chat pairs the chat with the terminal whose agent reports it.
    public var agentSessionID: String?
    /// `watching`: a View Only chat of a conversation another app (a terminal) runs.
    public var watching = false
    /// Archived on the Mac (its `archived` tag), read as the Chats list's page reads it.
    public var archived = false
    /// A chat list shows it (`LiveWorkspaceCreationBackend.listing`): one of this Mac's own chats
    /// with an agent, not a side chat, and not one another chat's agent started.
    public var listed = true

    /// The name a person gave the chat, or nil when it is an id the system made: the Chief's own
    /// sessions (optchat-chief names them `optchat-<home>-<n>`, `optchat-sub-<home>-a<n>`,
    /// `optchat-compact-…`; the Mac reads its roles from them, `ChiefSessionRole`). Never shown.
    public var shownName: String? {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty || name.hasPrefix("optchat-") ? nil : name
    }

    /// The chat's own name, never its prompt (issue 51331: the composer read "Reply to Take over
    /// https://github.com/manaflow-…"): `title` when its source is a real title (the harness's,
    /// a generated one, an adopted one; the Mac's `AgentTurnStates.chatTitle` trusts the same),
    /// else the session's name when a person or launcher gave it (not `claude-3`, `claude-fork-2`,
    /// nor an opaque id). A `named` or `launched` chat's `title` can be its prompt line, so its
    /// name speaks for it. Nil when the chat has no name of its own yet.
    public var chatName: String? {
        Self.chatName(title: title, titleSource: titleSource, name: shownName, harness: harness)
    }

    /// `kept`: a fork's title, the name its chat showed (acpmux titles.rs `KEPT`), so a fork reads as its chat.
    public static let realTitleSources: Set<String> = ["harness", "generated", "adopted", "kept"]

    public static func chatName(title: String?, titleSource: String?, name: String?, harness: String) -> String? {
        if let title = title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty,
           let titleSource, realTitleSources.contains(titleSource) { return title }
        guard let name = name?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else { return nil }
        let bare = name.split(separator: "/", omittingEmptySubsequences: false).last.map(String.init) ?? name
        let parts = bare.split(separator: "-", omittingEmptySubsequences: false)
        let digits = { (part: Substring) in !part.isEmpty && part.allSatisfy { ("0"..."9").contains($0) } }
        // `<harness>`, `<harness>-3`, `<harness>-fork-2`: the mux's own names.
        if let first = parts.first, first.lowercased() == harness.lowercased() || harness.lowercased().hasPrefix(first.lowercased() + "-"),
           parts.dropFirst().allSatisfy({ $0 == "fork" || digits($0) }) { return nil }
        // An opaque id (`dispatch-019a3f2e`, a uuid), as the Mac's `isOpaqueName`.
        let words = bare.split(whereSeparator: { "-_.".contains($0) })
        if words.count > 1, let last = words.last, digits(last) { return nil }
        if words.contains(where: { $0.count >= 6 && $0.allSatisfy(\.isHexDigit) && $0.contains { ("0"..."9").contains($0) } }) {
            return nil
        }
        return name
    }

    /// The Mac's row says the chat has no turn: none begun, none ended, no prompt, nothing running or
    /// waiting. False when the row does not carry `turnCount`.
    public var isKnownEmpty: Bool {
        turnCount == 0 && lastPrompt == nil && lastTurnStatus == nil && pendingPermissions == 0 && status == "idle"
    }

    /// What a list calls the chat: its name, else the agent ("Claude", "Codex").
    public var displayName: String { shownName ?? DaemonTree.agentName(harness) }

    init?(_ value: JSONValue) {
        guard let id = value["sessionId"]?.stringValue else { return nil }
        self.id = id
        name = value["name"]?.stringValue ?? ""
        title = value["title"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 }
        titleSource = value["titleSource"]?.stringValue
        harness = value["harness"]?.stringValue ?? "agent"
        cwd = value["cwd"]?.stringValue ?? ""
        peer = value["peer"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 }
        status = value["status"]?.stringValue ?? "idle"
        indicator = value["indicator"]?.stringValue
        preview = value["preview"]?.stringValue
        lastPrompt = value["lastPrompt"]?.stringValue
        pendingPermissions = Int(value["pendingPermissions"]?.numberValue ?? 0)
        lastSeq = Int(value["lastSeq"]?.numberValue ?? 0)
        turnCount = value["turnCount"]?.numberValue.map { Int($0) }
        lastTurnStatus = value["lastTurn"]?["status"]?.stringValue
        lastTurnID = value["lastTurn"]?["turnId"]?.stringValue
        lastTurnEndedAt = value["lastTurn"]?["endedAt"]?.numberValue.map { Date(timeIntervalSince1970: $0 / 1000) }
        lastTurnError = value["lastTurn"]?["errorText"]?.stringValue
        agentSessionID = value["agentSessionId"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 }
        watching = value["watching"]?.stringValue.map { !$0.isEmpty } ?? false
        updatedAt = value["updatedAt"]?.numberValue.map { Date(timeIntervalSince1970: $0 / 1000) }
        archived = value["tags"]?["archived"] != nil || value["archived"] == .bool(true)
        listed = !id.isEmpty && value["harness"]?.stringValue?.isEmpty == false && peer == nil && value["tags"]?["side"] == nil
            && !["spawnedBy", "startedBy"].contains { value[$0]?.stringValue?.isEmpty == false }
    }

    public var summaryStatus: AgentSessionSummary.Status {
        AgentSessionSummary.Status(rawValue: status) ?? .idle
    }
}
