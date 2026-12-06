// DEBUG and Demo builds only: mock content is never compiled into Production.
#if DEBUG
import CmuxMobileModel
import Foundation

/// Faults for the in-action states report (`CMUX_MOBILE_FAULTS`, ``MockFaults``): the mock Mac's
/// chat misbehaves the way a live one can, so the real chat screen draws its loading, failure and
/// unavailable states. With the variable unset nothing here changes the mock session.
///
/// - `chat.history=hang|starting|offline|catchup|catchup-error|seqs|none`: the history never comes;
///   the Mac is starting the chat; the Mac can't be reached; a catch-up that never ends over the
///   kept turns; a catch-up that failed (its one line); turns with their record seqs (Edit and
///   Resend of an earlier prompt); a chat with no turns.
/// - `chat.scene=output-cut|no-output|tool-failed|subagents-ended|subagents-running|whoelse-none`:
///   one more turn after the history.
/// - `chat.link=drop`: the Mac drops 1.5 s after the history; `chat.reset=N`: N s after the
///   history the Mac resets the chat (its store is rebuilt; the new one has no subagents).
/// - `chat.reply=short|hang|fail-rate-limit|retry-busy|retry-down|fail-pause|compact|compact-fail`:
///   what a sent prompt's turn does.
/// - `chat.send=unreachable|start-refused|start-waiting`: a sent prompt doesn't run.
/// - `chat.output=hang`, `chat.checkpoints=hang|fail|unavailable|empty`, `chat.restore=hang|fail`,
///   `chat.handoff=hang|fail|unavailable`, `chat.prepare=hang|fail`, `chat.handoff-start=hang|fail`,
///   `chat.details=hang`, `chat.permissions=hang`, `chat.status=hang`, `chat.replay=hang|empty`,
///   `chat.journal=empty`, `chat.picker=hang`: the parity reads.
extension MockAgentSession {
    /// A Mac's refusal with no sentence of its own (the screen says its own fallback).
    struct FaultRefused: Error {}

    /// `chat.reset` happened once: the rebuilt chat's history has no subagents.
    static var faultResetDone = false

    private static func hang() async throws -> Never {
        try await Task.sleep(for: .seconds(24 * 3600))
        throw CancellationError()
    }

    /// The read `key` fails, hangs or is unavailable as its mode says; returns the mode otherwise.
    @discardableResult
    func faultRead(_ key: String, unavailable: String) async throws -> String? {
        let mode = MockFaults.mode(key)
        switch mode {
        case "hang": try await Self.hang()
        case "fail": throw ConnectionInterrupted()
        case "refuse": throw FaultRefused()
        case "unavailable": throw AgentFeatureUnavailable(unavailable)
        default: return mode
        }
    }

    // MARK: Opening

    /// The history is held (never sent): true when the stream stays as it is.
    func faultHoldsHistory(_ continuation: AsyncStream<AgentSessionEvent>.Continuation) -> Bool {
        switch MockFaults.mode("chat.history") {
        case "hang", "starting": return true
        case "offline":
            continuation.yield(.status(.disconnected))
            return true
        default: return false
        }
    }

    public var loadsHistory: Bool {
        ["hang", "starting", "offline", "catchup"].contains(MockFaults.mode("chat.history") ?? "")
    }

    public var isStarting: Bool { MockFaults.mode("chat.history") == "starting" }

    public var isOffline: Bool { MockFaults.mode("chat.history") == "offline" || faultLinkDown }

    /// What happens after the history landed.
    func afterFaultHistory(_ continuation: AsyncStream<AgentSessionEvent>.Continuation) {
        if MockFaults.mode("chat.history") == "catchup-error" {
            // A reattach whose catch-up read failed says so once (AcpmuxHub's catch-up).
            continuation.yield(.clientError(UserFacingError.message(ConnectionInterrupted())))
        }
        if MockFaults.mode("chat.link") == "drop" {
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(1500))
                self.faultLinkDown = true
                continuation.yield(.status(.disconnected))
            }
        }
        if let seconds = MockFaults.mode("chat.reset").flatMap(Double.init), !Self.faultResetDone {
            let id = summary.id, macID = summary.macID
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(seconds))
                Self.faultResetDone = true
                AgentSessionDirectory.shared.invalidate(id: id, macID: macID)
            }
        }
    }

    /// One more turn after the history (`chat.scene`), and the history's record seqs.
    func replayFaultScene() {
        if MockFaults.mode("chat.history") == "seqs" {
            for (index, turn) in ["history-1", "history-agent-0", "history-agent-1", "history-agent-2", "history-2"].enumerated() {
                emit(.promptSeq(turnId: turn, seq: 100 + index * 10))
                emit(.turnSeq(turnId: turn, seq: 105 + index * 10))
            }
        }
        guard let scene = MockFaults.mode("chat.scene") else { return }
        // The chat the Mac reset (`chat.reset`) comes back without the scene's subagents.
        if Self.faultResetDone, scene.hasPrefix("subagents") { return }
        let start = Date().addingTimeInterval(-300)
        let turnID = "fault-\(scene)"
        func open(_ prompt: String) {
            emit(.userMessage(text: prompt, promptId: "p-\(turnID)", turnId: turnID, attachments: [], at: start))
            emit(.turnStarted(turnId: turnID, at: start))
        }
        func end(_ status: AgentTurn.Status = .completed, error: String? = nil) {
            emit(.turnResult(turnId: turnID, status: status, errorText: error, at: start.addingTimeInterval(40)))
        }
        func exec(_ id: String, _ command: String, output: String?, exit: Int?, status: ACPToolCall.Status) -> ACPToolCall {
            ACPToolCall(id: id, title: command, kind: .execute, status: status,
                        content: output.map { [.content(.text($0))] } ?? [],
                        rawInput: .object(["command": .string(command)]),
                        rawOutput: exit.map { .object(["exit_code": .number(Double($0))]) })
        }
        switch scene {
        case "output-cut":
            // A page's oversized output the Mac sent cut: the chat reads the rest as it opens.
            open("Run the link tests.")
            let lines = (1...20).map { "test link::case_\($0) ... ok" }.joined(separator: "\n")
            var call = exec("fx-cut", "cargo test -p cmux-mobile-link -- --nocapture", output: lines, exit: 0, status: .completed)
            call.outputCut = ACPToolOutputCut(bytes: 2_400_000, seq: 912)
            emit(.update(.toolCall(call)))
            emit(.update(.agentMessageChunk(text: "The full log is long; all tests pass.", messageId: "\(turnID)-m")))
            end()
        case "no-output":
            open("Touch the marker file.")
            emit(.update(.toolCall(exec("fx-touch", "touch .reconnect-marker", output: nil, exit: 0, status: .completed))))
            emit(.update(.agentMessageChunk(text: "Done.", messageId: "\(turnID)-m")))
            end()
        case "tool-failed":
            open("Run clippy and read the decoder.")
            emit(.update(.toolCall(ACPToolCall(id: "fx-read", title: "Read decode.rs", kind: .read, status: .failed,
                                               content: [.content(.text("No such file or directory (os error 2)"))],
                                               locations: [.init(path: "cmux-next-ios/rust/cmux-mobile-link/src/frame/decode.rs")]))))
            emit(.update(.toolCall(exec("fx-clippy", "cargo clippy -- -D warnings",
                                        output: "error: this `if` has identical blocks\n  --> src/frame/decode.rs:41:9\nerror: could not compile `frame` (lib) due to 1 previous error",
                                        exit: 1, status: .failed))))
            emit(.update(.agentMessageChunk(text: "Clippy found one error, and the decoder isn't where I expected.", messageId: "\(turnID)-m")))
            end()
        case "subagents-ended", "subagents-running":
            let ended = scene == "subagents-ended"
            open("Audit both dialers and the relay in parallel.")
            let agents: [(id: String, name: String, task: String, end: AgentSubagent.State)] = [
                ("fx-sa-webrtc", "ICE timeout check", "Check the WebRTC dialer's ICE timeout", .failed),
                ("fx-sa-wg", "Handshake check", "Check the WireGuard handshake", .cancelled),
                ("fx-sa-relay", "Relay RTT probe", "Measure the relay round trip", .disconnected),
            ]
            for (index, agent) in agents.enumerated() {
                let call = "fx-tu-\(index)"
                emit(.update(.toolCall(ACPToolCall(id: call, title: "Agent: \(agent.name)", kind: .other,
                                                   status: ended ? .completed : .inProgress))))
                emit(.subagent(AgentSubagentChange(id: agent.id, name: agent.name, task: agent.task, state: .running,
                                                   toolCallID: call, at: start.addingTimeInterval(Double(2 + index)))))
                emit(.subagentUpdate(subagentID: agent.id, .toolCall(ACPToolCall(
                    id: "\(agent.id)-r", title: "Read dial.rs", kind: .read, status: .completed,
                    locations: [.init(path: "cmux-next-ios/rust/cmux-mobile-link/src/dial.rs")]))))
                if ended {
                    emit(.subagent(AgentSubagentChange(id: agent.id, state: agent.end, at: start.addingTimeInterval(Double(20 + index)))))
                }
            }
            if ended {
                emit(.update(.agentMessageChunk(text: "None of the three checks finished: one failed, one was cancelled and the relay probe lost its machine.",
                                                messageId: "\(turnID)-m")))
                end()
            }
        case "whoelse-none":
            open("Change the frame header.")
            emit(.update(.toolCall(Self.whoElseNobody())))
            emit(.update(.agentMessageChunk(text: "Nobody else is on `frame.rs`; changing the header now.", messageId: "\(turnID)-m")))
            end()
        default:
            break
        }
    }

    /// acpmux's who-else answer with no other session on the files, and every machine answered.
    static func whoElseNobody() -> ACPToolCall {
        let files: JSONValue = .array([.string("cmux-next-ios/rust/cmux-mobile-link/src/frame.rs")])
        let answer: JSONValue = .object([
            "schema": .string(WhoElseCall.schema),
            "query": .object(["files": files, "fileCount": .number(1), "topic": .string("frame header")]),
            "sessions": .array([]),
            "more": .number(0),
            "unreached": .array([]),
            "lines": .array([]),
        ])
        return ACPToolCall(
            id: "fx-who", title: "mcp__acpmux__who_else", kind: .other, status: .completed,
            content: [.content(.text("No other session works on these files"))],
            rawInput: .object(["files": files, "topic": .string("frame header")]),
            rawOutput: .object(["content": .array([.object(["type": .string("text"), "text": .string("…")])]), "structuredContent": answer])
        )
    }

    // MARK: Sending

    /// A sent prompt that never runs (`chat.send`); true when handled.
    func faultRefusesPrompt(text: String, attachments: [AgentAttachment], promptID: String) -> Bool {
        switch MockFaults.mode("chat.send") {
        case "unreachable":
            // The link was down past its bound: the draft comes back (AcpmuxSessionSource's held prompts).
            emit(.promptNotSent(text: text, attachments: attachments, promptID: promptID,
                                reason: AgentChatStore.unreachableNotSentReason(macName: summary.macName, seconds: 10)))
            return true
        case "start-refused":
            // The Mac refused to start the chat (StartOnSendAgentSource's failed start).
            emit(.promptNotSent(text: text, attachments: attachments, promptID: promptID,
                                reason: AgentStartCopy.failed("claude isn't installed on this Mac.")))
            return true
        case "start-waiting":
            // The phone starts the chat while its Mac is offline: the message waits for it.
            let turnID = "fault-start-\(promptID.prefix(4))"
            emit(.userMessage(text: text, promptId: promptID, turnId: turnID, attachments: attachments, at: Date()))
            emit(.turnStarted(turnId: turnID, at: Date()))
            emit(.startState(turnId: turnID, label: AgentStartCopy.waiting(summary.macName)))
            return true
        default:
            return false
        }
    }

    /// The running turn's body under `chat.reply`: its ending status and error text.
    func faultTurn(turnID: String, text: String) -> (@MainActor () async throws -> (AgentTurn.Status, String?))? {
        guard let mode = MockFaults.mode("chat.reply") else { return nil }
        let read = ACPToolCall(id: "\(turnID)-read", title: "Read LinkDialer.swift", kind: .read, status: .completed,
                               content: [.content(.text(MockScript.readSnippet))], locations: [.init(path: MockScript.dialerPath)])
        switch mode {
        case "short":
            // A turn that answers in a line and ends.
            return { [weak self] in
                try await self?.pause(500)
                self?.emit(.update(.agentMessageChunk(text: "All 14 runners are online.", messageId: "\(turnID)-m")))
                return (.completed, nil)
            }
        case "hang":
            // The turn was sent; the agent's first token never comes.
            return { try await Self.hang() }
        case "fail-rate-limit":
            return { [weak self] in
                try await self?.pause(600)
                self?.emit(.update(.toolCall(read)))
                try await self?.pause(400)
                return (.failed, #"API Error: 429 {"type":"error","error":{"type":"rate_limit_error","message":"This request would exceed your account's rate limit. Please try again later."}}"#)
            }
        case "retry-busy":
            return { [weak self] in
                try await self?.pause(400)
                self?.emit(.retrying(attempt: 2, maxAttempts: 10, status: 529))
                try await Self.hang()
            }
        case "retry-down":
            return { [weak self] in
                try await self?.pause(400)
                self?.emit(.retrying(attempt: 3, maxAttempts: 14, status: nil, busy: false))
                try await Self.hang()
            }
        case "fail-pause":
            // Long enough to queue another message, then the model is overloaded and acpmux
            // holds the queue.
            return { [weak self] in
                self?.emit(.update(.toolCall(read)))
                try await self?.pause(9000)
                self?.faultQueueHeld = true
                self?.emit(.queuePaused(true, reason: nil))
                return (.failed, #"API Error: 529 {"type":"error","error":{"type":"overloaded_error","message":"Overloaded"}}"#)
            }
        case "compact":
            return { [weak self] in
                try await self?.pause(300)
                self?.emit(.notice(AgentNotice(id: "compaction-\(turnID)", kind: .compaction(.init(state: .running, trigger: "manual")), at: Date())))
                try await Self.hang()
            }
        case "compact-fail":
            return { [weak self] in
                try await self?.pause(300)
                self?.emit(.notice(AgentNotice(id: "compaction-\(turnID)", kind: .compaction(.init(state: .running, trigger: "manual")), at: Date())))
                try await self?.pause(1500)
                self?.emit(.notice(AgentNotice(id: "compaction-\(turnID)",
                                               kind: .compaction(.init(state: .failed, trigger: "manual", error: "Prompt is too long")), at: Date())))
                return (.completed, nil)
            }
        default:
            return nil
        }
    }

    // MARK: Reads

    public func fullToolOutput(_ cut: ACPToolOutputCut) async -> ACPToolCallUpdate? {
        if MockFaults.mode("chat.output") == "hang" { _ = try? await Self.hang() }
        return nil
    }

    public func sessionStatus() async throws -> AgentSessionStatus {
        try await faultRead("chat.status", unavailable: "Status is unavailable for this chat.")
        throw AgentFeatureUnavailable("Status is unavailable for this chat.")
    }

    public func sessionDetails() async throws -> AgentSessionDetails {
        try await faultRead("chat.details", unavailable: String(localized: "Session details are unavailable for this chat."))
        throw AgentFeatureUnavailable(String(localized: "Session details are unavailable for this chat."))
    }

    public func chatPermissions() async throws -> AgentChatPermissions {
        try await faultRead("chat.permissions", unavailable: String(localized: "Permissions are unavailable for this chat."))
        throw AgentFeatureUnavailable(String(localized: "Permissions are unavailable for this chat."))
    }

    public var eventJournal: AgentEventJournal? {
        MockFaults.mode("chat.journal") == "empty" ? Self.emptyJournal : nil
    }

    private static let emptyJournal = AgentEventJournal()

    public func replayRecording() async throws -> AgentReplayRecording {
        if try await faultRead("chat.replay", unavailable: String(localized: "This chat has no recorded history to replay.")) == "empty" {
            return AgentReplayRecording(steps: [], truncated: false)
        }
        throw AgentFeatureUnavailable(String(localized: "This chat has no recorded history to replay."))
    }
}
#endif
